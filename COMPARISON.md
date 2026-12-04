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
`https://argocd.lab.test/healthz` 200.

| Metric | v1 (warm standby + backup replication) | v2 (TBD) |
|---|---|---|
| Warm failover RTO (T4) | **44 s** | |
| Failback (T8): export+fence+import | ≈30 s | |
| Failback: unfence → all apps healthy | ≈2 min | |
| Failback: DNS serving (after host resolver fix) | ≈90 s | |
| RPO (config drift lost on hard failure) | ≤ backup interval (5 min) | |
| DR-window changes carried back on failback | Yes (T8: `fb-marker`, incl. broken app faithfully) | |
| Pod restarts across failover/failback | 0 (postcheck PASS) | |
| Split-brain safety (old site frozen) | Yes — controllers→0; T3 PASS | |
| Manual steps in failover | 6+ (export, fetch, decrypt, clean, apply, unfence, DNS) | |
| Known gaps | Cluster-target secret ownership not cut over (T4 caveat — site3 syncs through site1-created secrets); shard invariant (4 replicas) is a silent-failure trap | |

## Test coverage delta

v1 ran T1 (backup), T2 (import), T3 (split-brain), T4 (warm failover),
T8 (failback). Not run in v1: T5–T7, T9–T13, S1–S9 (campaign plan, note #2).
Fix the comparison subset before starting v2 so both are judged on identical
scenarios, baselines (§5.1) and postchecks (§5.4).
