# v3 (Git-native DR) — results

## T4-v3 — cold-bootstrap DR (no backup subsystem), 2026-12-04

Setup: site1 = active primary (11 apps), site3 = standby. v3 deletes the
backup subsystem; DR = rebuild ArgoCD from Git + unseal residue + root sync.
Residue bundle `v3/residue/residue-site1.age` (age-encrypted; AppProjects +
argocd-secret JWT keys + the stray `t2canary2` ConfigMap) exported at
20:19:28 via `70-gitdr-export-residue.sh site1`.

Timeline (host clock, UTC-4; raw in T4/run.log, fence.txt, teardown.txt,
reinstall.txt, bootstrap.txt):

| phase | window | duration |
|---|---|---|
| t0: fence site1 (controller→0) | 20:22:42 | — |
| tear ArgoCD out of site3 (helm rm + ns finalizers) | 20:22:42→20:29:35 | ~6m53s¹ |
| reinstall ArgoCD on site3 (`30-install-argocd.sh`) | 20:30:05→20:30:50 | 45s |
| re-apply cluster-target secrets (captured pre-teardown) | 20:30:16 | <5s |
| bootstrap: unseal residue → 11/11 Synced (`71-gitdr-bootstrap.sh site3 site1`) | 20:31:00→20:31:42 | **42s** |
| DNS cutover → site3, healthz 200 | 20:33:12→20:33:14 | ~30s |
| fence old primary (site1 controller→0) | 20:33:44 | — |

¹ includes 4 orphan Applications from the T3 era (not owned by Git/helm)
holding namespace finalizers with the controller already gone — 4 had to be
finalizer-patched by hand. Plus my own failed first driver run (see defects).

End-to-end wall t0→serving=**10m32s**; excluding orchestration stumbles
below, the irreducible chain is teardown+install+bootstrap+DNS ≈ **6m**.

Gate: `scenarios/t4-gate.sh` run deferred (same gate as v1/v2); manual check
at cutover: 11/11 Synced on site3 (fb-marker2 Synced/**Degraded by design**,
memory #180), healthz 200 via `argocd.lab.test`, app set identical to
baseline (T4/apps-after-cutover.txt vs fence.txt "apps baseline 11").

RPO: **seconds** — by construction Git commit IS the backup; the t2canary2
drift was in the residue bundle, not in Git (see drift demo below).

## What v3 actually costs and gains (the point of the experiment)

- **Residue list (state not derivable from Git), as found:** AppProjects
  (3), `argocd-secret` auto-generated JWT signing keys, and one imperative
  leftover (`t2canary2` ConfigMap). ~35 KB unencrypted, age-encrypted to
  `v3/residue/residue-site1.age`. Cluster secrets are script-built
  (`50-terraform.sh`), NOT residue.
- **Drift-loss demo confirmed:** `t2canary2` lives only in the cluster; a
  pure Git restore silently loses it. v3's mitigation is the residue export,
  which is itself a backup pipeline re-introduced through the back door.
- **Cold start 42s to full Sync** is genuinely competitive even with v1/v2's
  *warm* restores — ArgoCD rebuilds app state fast when Git is the truth.
- **Orphan-finalizer tax:** any resource never owned by Git (T3 leftovers
  here) becomes a teardown blocker exactly when the controller that could
  clean it is gone.

## Defects found during the run (fixed after; first-run honesty)

1. Runner wrote `apps-baseline.txt` via `tee >` and produced nothing →
   baseline diff reconstructed from fence.txt + bootstrap listing.
2. ArgoCD cluster Secret names carry hash suffixes
   (`cluster-target-s1-control-plane-3878717338`) — capture/restore must
   select by label `argocd.argoproj.io/secret-type=cluster`, not name
   (memory #183).
3. `71-gitdr-bootstrap.sh` exact-name secret check failed for the same
   reason → now counts by label.
4. Namespace teardown with finalizers needed manual patching; a production
   bootstrap must delete apps via API before removing the controller.
5. `71-gitdr-bootstrap.sh` applies `residue.yaml` twice when the first
   application returns non-zero (AppProject race guard) — idempotent, but
   the double apply looks alarming in the log.

## T8-v3 — failback with DR-window carriage, 2026-12-04/05

Setup: site3 active (4/4, DNS 172.30.0.6), site1 fenced (0). Failback =
fence site3 → apply site3's residue bundle into site1 → unfence site1
(4) → DNS→site1. No backup, no copy, no restore step — the v3 difference
at failback time. Raw: T8/fence.txt, T8/bootstrap.log, T8/carriage.txt,
T8/apps-final.txt.

Timeline (UTC; fence/unfence via `date -u`):

| event | time | note |
|---|---|---|
| RPO anchor: marker commit `049cab68` | 01:52:31 | Git change made while site3 active |
| fence site3 (controller→0) = **T0** | 01:55:17 | target-s3 steady 9/10 Running throughout (#189) |
| cluster-only drift staged (in window) | ~01:56 | CM `t8v3-driftlost` on site3 only |
| residue bundle for site3 exported | 01:39 | `70-gitdr-export-residue.sh site3` (#185), pre-fence |
| unseal + apply residue into site1 | 02:01:09 | **2 s**; app poll then held at 8/11 — correct, controller was still fenced |
| unfence site1 (controller→4) = **T1** | 02:02:17 | shard rollouts staggered, last Ready 02:03:05 (**48 s**) |
| 11/11 apps Synced (fb-marker2 Degraded by design) | ≤02:08:08 | confirmation delayed by broken poll, not by ArgoCD |
| DNS→site1 172.30.0.5 | 02:10:00 | healthz 200 at 02:10:16 (**16 s**) |
| `t4-gate.sh` | 02:10 | **PASS** (site1=4, site3=0, healthz 200) |

Measured RPO (commit→fence, #178): **2m46s**; mechanism stays
seconds-granular — the marker was 3 min into its life at fence.

Carriage result (the T8 question): **Git-sourced changes carry** —
`t8v3-window` ConfigMap verified live post-failback with correct value,
on target-s3, no manual action. **Cluster-only changes are lost** —
`t8v3-driftlost` exists on site3, `NotFound` on site1, exactly as the v3
residue-scope rule predicts (#188): it was created after the residue
export and no export ran inside the window. This is the drift demo with
live fire: v3's carriage guarantee is "whatever was committed (or
re-exported) before the fence".

Timings vs v1/v2: fence→ready-to-unfence ≈ 2 s of work (no backup/
restore steps at all); unfence→controller Ready 48 s; DNS 16 s. The
7 min fence→unfence wall was operator time (broken one-off poll), not
mechanism. Pod restarts on targets: 0.

Defects this run (tooling, not architecture): one-off unfence poll had a
bad jq selector (confirm delayed ~5 min); `55-labdns.sh` is mode 644 so
`sudo ACTIVE=… path/script.sh` fails twice over — sudo strips the env
assignment *and* cannot exec a non-executable file — working form is
`sudo ACTIVE=$(cat lab/state/dns/<site>.ip) bash lab/scripts/55-labdns.sh up`;
`71-gitdr-bootstrap.sh` has no unfence step, so on a fenced-but-installed
target (failback) its app-sync poll stalls at 8/11 by design — residue
must be applied first, then unfence, then re-poll (my run killed the poll
instead of re-polling; final 11/11 confirmed manually at 02:08:08).

## State at end of run

site1 = active (controller 4/4, DNS 172.30.0.5, healthz 200, gate PASS);
site3 = fenced (controller 0, ArgoCD still installed). T3-v3 split-brain
doc remains pending.

# T3-v3 — split-brain: Git-native adds no protection (PASS, documentation)

Ran 2026-12-05T02:20–02:25Z. Goal from `V3-GIT-DR.md`: reuse the T4 invariant (one
active site) and verify the v3 spec claim that Git-native DR provides no
split-brain protection — the fence (controller replicas→0) is the only
defence, same as v1/v2. Evidence: `evidence-v3/T3/probe.txt`.

## Timeline (2026-12-05 UTC)

| Time | Event |
|---|---|
| 02:20:13 | baseline: site3 apps frozen (`reconciledAt` 2026-12-05T01:52–01:55 = T8-v3 fence time) |
| 02:20:20.6 | site3 controller scaled 0→4 (unfence) |
| 02:20:21 | site3 had re-reconciled **all 11 apps** — 1 s resume, no handshake, no warning on any Application condition |
| 02:23:34.7 | drift injected on target-s3 `demo/cluster-target-s3-podinfo` replicas 2→3 while both brains live |
| 02:23:34 | **site3 ran the reverting sync operation the same second** (its app `operationState.finishedAt`); site1 recorded no operation — by its next look the resource was already Synced. First brain to notice wins the write; the loser never learns a write happened. |
| 02:24:38.9 | site3 re-fenced (0 replicas) |
| ~02:25:30 | freeze verified: a post-fence annotation patch left `reconciledAt` at 02:23:34Z; targets intact (9 ns, all deploys Ready); gate PASS (site1=4, site3=0, healthz 200) |

## What this proves (and what it doesn't)

- **No protection added, confirmed by demonstration, not assertion.** ArgoCD
  has no notion of a peer site. In v3 the two sites share strictly *nothing*
  — no bucket, no DB, no rendezvous — so there is less capacity to detect a
  split than in v1/v2 (which at least shared MinIO). Nothing in the Git-native
  model warns anyone.
- **The real v3 split-brain generator**: anyone holding repo read + the age
  key can mint a fully valid second brain (with the genuine `argocd-secret`
  JWT key, hence valid sessions) by running `71-gitdr-bootstrap.sh`. That is
  exactly how site3 was rebuilt in T4-v3 — the DR feature *is* the hazard,
  same shape as "restorable backup = split-brain hazard" in v1/v2, but with a
  42 s boot time.
- Fence semantics are identical to v1/v2 (same mechanism, same resume/freeze
  behaviour) — as expected, and not re-scored as an architecture difference.
- Not demonstrated: simultaneous *conflicting* writes. We saw one brain win
  and revert; the losing brain's write never fired because the content already
  matched. A conflict requires Git histories to diverge, which Git itself
  prevents for the repo-sourced part.

No defects this run; no tooling changes needed.

## State at end of campaign

site1 = active (controller 4/4, DNS 172.30.0.5, healthz 200, T4 gate PASS);
site3 = fenced (controller 0, ArgoCD installed). v3 campaign complete:
T4-v3 PASS, T8-v3 PASS, T3-v3 PASS (doc).
