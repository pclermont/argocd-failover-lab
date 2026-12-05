# Architecture comparison — v1 vs v2

v1 is isolated and frozen; this file is the shared scoreboard for comparing
architectures on the same lab scenarios.

## Where the trees live

| | v1 (frozen) | v2 (current work) |
|---|---|---|
| Directory | `~/argocd-failover-lab-v1` (git worktree, detached at tag `v1`) | `~/argocd-failover-lab` (branch `main`) |
| Git anchor | tag `v1`, commit `8f0470e` | new commits / tag `v2` when done |
| Results | `~/argocd-failover-lab-v1/results.md` | `results.md` |
| Evidence | `~/argocd-failover-lab-v1/evidence/` (T1–T4, T8, baselines) | `evidence/` |

Never commit inside the v1 worktree — it is a read-only reference. To see what
v1 was at any point: `git show v1:<path>` from the main repo.
`state/` (secrets, tfstate) was never committed and exists only in the live tree.

## v3 (complete — T4 + T8 + T3)

Third architecture: **Git-native DR** — no backup subsystem at all; rebuild
a site from Git + a sealed residue bundle. Spec in `V3-GIT-DR.md`, branch
`v3-gitdr`. T4-v3 ran 2026-12-04 (`evidence-v3/`): cold bootstrap of a
torn-out site3 — 11/11 Synced in 42 s after reinstall, cutover OK. T8-v3
ran the same day: failback to site1 with DR-window carriage tested both
ways — 5 min 37 s fence→cutover, carriage of Git-committed state proven,
cluster-only drift lost by design. T3-v3 ran the same day: split-brain
demonstrated live — site3 unfence reached dual control in **1 s**, both
sites reconciling the same targets with **zero peer awareness or warning**,
a live revert-race captured, and re-fence froze it again intact (PASS).
Git-native adds no split-brain protection; the fence remains the only
defence. T4-v3 measures cold
bootstrap (standby is torn down, not warmed) — declared up front (#173).

## v1 architecture (what is being compared against)

Two independent Argo CD control planes (`site1` active, `site3` warm standby
with controllers fenced to 0), each managing its own workload cluster
(`target-s1` / `target-s3`). Configuration is **replicated, not shared**: a
5-minute CronJob exports `argocd admin export` + config ConfigMaps, age-encrypts
them, and uploads to MinIO. Failover = manual sequence: backup → fence old site
(controllers→0) → decrypt & strip transport fields → `kubectl apply` into the
standby → unfence standby controllers (**exactly 4 replicas**, shard invariant)
→ DNS cutover (host dnsmasq `ACTIVE=<ip> scripts/55-labdns.sh up`).

## Scenario scoreboard

Same scenarios on both architectures; v1 numbers from `evidence/` (see
`results.md` per-test notes). RTO = fence started → new active serving at
`https://argocd.lab.test/healthz` 200. **v3 note:** cold-bootstrap
measurement — the standby is torn out and rebuilt, so its RTO is cold-start
wall time, declared up front (#173); v1/v2 remain warm-standby numbers.

| Metric | v1 (warm standby + backup replication) | v2 (Velero + shared MinIO bucket) | v3 (Git-native, no backup subsystem) |
|---|---|---|---|
| Warm failover RTO (T4) | **44 s** | **≈2 min corrected / 11½ min wall** — fence→restore-complete ≈35 s (restore itself **3 s**), unfence→apps-converged ≈1 min; wall clock inflated only by polling through the intentionally-broken twin `fb-marker2` (v1's T4 didn't have it broken yet) | **10m32s wall / ≈6 min irreducible** (cold rebuild: teardown 6m53s incl. orphan-finalizer fight + helm install 45s + bootstrap-to-11/11-Synced **42s** + DNS 30s) |
| Failback (T8): fence+backup+DR-copy+restore | ≈30 s | **≈1½ min steady-state** (backup 30 s + restore ≈1 min); first run cost ≈10 min learning the DR-adoption step (velero syncs peer-site backups from object storage at startup — copy the CR by hand and it fails) | **≈2 s** (residue unseal+apply; v3 has no backup, copy, or restore step — v1/v2 paid for machinery that doesn't exist here) |
| Failback: unfence → all apps healthy | ≈2 min | ≈12 min (≈1 min + twin shared-resource-collision remediation; velero restore+unfence re-ran a reconcile and the broken `fb-marker2` twin seized ownership of the shared Deployments) | controller Ready in **48 s**; last app Synced +5 min 51 s (our 5-min poll granularity — mechanism was healthy before the confirm) |
| Failback: DNS serving | ≈90 s | **≤2 s** (dnsmasq switchover unchanged; v1's 90 s was resolver-cache luck, not the mechanism) | 16 s (same mechanism; first poll) |
| RPO (config drift lost on hard failure) | ≤ backup interval (5 min) | ≤ schedule interval (5 min, `*/5` velero cron; coverage incl. cluster-scoped RBAC + secrets) | **seconds** (Git commit IS the backup) — but cluster-only imperative state is lost unless captured in the residue bundle, which re-introduces a backup pipeline (drift demo: `t2canary2`) |
| DR-window changes carried back on failback | Yes (T8: `fb-marker`, incl. broken app faithfully) | Yes (T8-v2: content verified live on target during passive phase, then restored into site1 verbatim — restore content byte-equivalent, twin faithfully OutOfSync) | **Split:** Git-committed changes carried (verified live on target during the window, re-synced onto site1 after unfence); cluster-only drift **lost with no trace** (`t8v3-driftlost` NotFound) — correct for v3, but only detectable by a reconcile report. v1/v2 carried whatever the backup captured |
| Pod restarts across failover/failback | 0 (postcheck PASS) | **0** — verified: all target-s1/target-s3 pods restartCount=0, `lab-echo` running since Dec 2 through both cutovers | **0** — re-verified after T8: all 19 target-s1/s3 pods restartCount=0, `lab-echo` untouched since Dec 2 through the v3 campaign's three cutovers (`T8/pod-restarts.txt`) |
| Split-brain safety (old site frozen) | Yes — controllers→0; T3 PASS | Same mechanism (fence = controllers→0; velero orthogonal) | Same mechanism (fence = controllers→0); v3 adds no protection — T3-v3 **tested**: unfence→dual control in 1 s, live revert-race, zero peer awareness either side |
| Manual steps in failover | 6+ (export, fetch, decrypt, clean, apply, unfence, DNS) | **4** (fence, `velero restore` — no fetch/decrypt/strip/apply, unfence, DNS) + DR-adoption wait when restoring a peer-site backup | **4** (fence old, `71-gitdr-bootstrap.sh <target> <bundle-site>` [install+residue+apps], unfence-if-sharded, DNS) — bootstrap reuses the canonical install path (#182) |
| Known gaps | Cluster-target secret ownership not cut over (T4 caveat); shard invariant (4 replicas) silent-failure trap | DR adoption latency for peer-site backups (≤1 min sync or velero restart); restore skips existing resources unless `--existing-resource-policy=update`; shared-resource twin collision re-ignites on restore+unfence (scenario must dedupe `fb-marker`/`fb-marker2`); same shard trap (v2 T4 unfenced to 1 and hit #114 again) | Residue bundle = unavoidable mini-backup; self-hosted Gitea is the DR root (circular — its own `gitea-backup` sits outside v3); teardown of a controller-less namespace strands non-Git-owned apps on finalizers; first-run script defects in `evidence-v3/results.md` |

## Test coverage delta

v1 ran T1 (backup), T2 (import), T3 (split-brain), T4 (warm failover),
T8 (failback). Not run in v1: T5–T7, T9–T13, S1–S9 (campaign plan, note #2).
Fix the comparison subset before starting v2 so both are judged on identical
scenarios, baselines (§5.1) and postchecks (§5.4).
