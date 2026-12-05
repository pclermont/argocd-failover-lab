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

## State at end of run

site3 = active (4-replica controller, DNS 172.30.0.6, healthz 200);
site1 = ArgoCD present but controller fenced (0 replicas). Rebuilt to
pre-cutover orientation: scale site1 controller→4, DNS→site1, delete
site3 ArgoCD if re-running the v2 warm-standby scenarios.
