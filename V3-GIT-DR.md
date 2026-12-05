# v3 — Git-native DR (no backup subsystem)

Experiment 3 of the architecture comparison. Branch `v3-gitdr` of the live
tree. v1 (export+age+MinIO, tag `v1`) and v2 (Velero, branch `v2-velero`)
both answer *how do we copy ArgoCD config to the standby*. v3 asks the
question a reviewer will ask: **if everything is in Git, why is there a
backup pipeline at all?**

Hypothesis: a site can be rebuilt to serving from Git + a small sealed
residue bundle, with RPO = the last Git commit (seconds), at the cost of
cold-start latency and an irreducible residue that must be enumerated —
producing that residue list is itself the deliverable.

## Method (single-variable discipline)

Same clusters, same targets, same gates, same metrics as v1/v2. Swapped
variable: backup/restore subsystem → **none**. Periodic backups are deleted
from the design; DR is `reinstall + unseal + sync`.

Grounding inventory (site1, verified 2026-12-04):

| State | Source | v3 treatment |
|---|---|---|
| 11 Applications (app-hook, app-manual, fb-marker×2, labset-*, podinfo, tf-podinfo) | 100% Git-sourced | nothing to back up |
| ArgoCD install (helm argo-cd-10.11.7, v3.5.7) | terraform + `40-bootstrap.sh` values in Git | nothing to back up |
| `cluster-target-s{1,3}-control-plane-*` secrets | `50-terraform.sh` (script-built from kind kubeconfigs) | **re-derivable** — regenerate |
| `lab-ca` | `01-certs.sh` | re-derivable |
| `argocd-redis`, helm release secrets | chart-generated | regenerate |
| `argocd-secret` (JWT `server.secretkey`, admin hash) | auto-generated at first boot | **RESIDUE** — seal or accept regen |
| `t2canary2` cm | imperative test leftover | **drift demo** — deliberately lost |
| `backup-s3-creds`, `backup-config` | v1 backup tooling | removed in v3 |
| Gitea + DB, dnsmasq, Vault | lab scripts + MinIO `gitea-backup` | **DR root** — see circularity |

Two findings already: (1) every Application is Git-sourced and cluster
secrets are script-built, so the residue is *tiny* — the hypothesis looks
good; (2) `t2canary2` proves imperative drift already exists and Git-native
DR silently discards it — v3 must demonstrate this loss, not hide it.

## Work items

1. **Fix twin defect first** (memory #166): `fb-marker2` gets its own
   Deployment manifests. Both T8s were polluted by this; v3 must not be.
2. **Residue bundle**: `lab/secrets/residue/` in Git, SOPS+age encrypted
   (age key already in `lab/state/`, sops is a host binary — no image,
   registry-allow-list safe). Contents: `argocd-secret` values. Everything
   else must be proven *regenerated*, not restored, or it's not a clean test.
3. **`70-gitdr-export-residue.sh`** — extract residue from a live site,
   sops-encrypt, commit to `platform/argocd-config-site1`.
4. **`71-gitdr-bootstrap.sh`** — cold rebuild of a site from Git: terraform
   apply → helm argocd → apply unsealed residue → root app → wait healthz +
   apps Synced. Reuses 30/31/40/50; no MinIO fetch, no decryption pipeline,
   no `--existing-resource-policy`.
5. Run T4-v3, T8-v3 (below), plus the drift-loss demo; results →
   `evidence-v3/`, `results.md`, `COMPARISON.md`.

## Scenario restatement (honest scoring)

- **T4-v3 — cold bootstrap failover.** Fence site1 → **tear site3's ArgoCD
  out entirely** (`helm uninstall` + delete ns; site3 is the fenced standby,
  so this is safe and is exactly the disaster) → `71-gitdr-bootstrap.sh` on
  site3 → gate: apps reconcile on site3, DNS cutover, healthz 200.
  **RTO-v3 = full bootstrap wall time** (cold-standby guarantee; v1/v2 were
  warm — state this in the table, don't hide it).
- **DR-window carriage.** Same as T8: commit marker to Git during DR →
  bootstrap must deliver it. **RPO = Git HEAD at fence**, measured by commit
  timestamp vs fence timestamp (expect seconds, vs ≤5 min for v1/v2).
- **Drift-loss demo (new, v3-only).** Imperatively mutate a ConfigMap in
  site1 (no Git change), fence, bootstrap site3, show the mutation absent.
  This quantifies the failure mode v1/v2 don't have.
- **T3 split-brain.** Invariant reused: bootstrap site3 while site1 is
  still active and unfenced → confirm dual-management collision on targets
  (expected: both fight for tracking-id ownership — documents that
  Git-native DR makes split-brain *easier* to cause, since there is no
  restore step that feels "dangerous").
- **T8-v3 failback.** Symmetric: fence site3, tear site1's ArgoCD,
  bootstrap site1, gate.

## Dependencies declared as preconditions (the circularity)

Git is the DR root, so **Gitea must survive**: `gitea-backup` → MinIO stays,
and its restore is a documented prerequisite, not part of v3's measurement.
Age private key (`state/backup-age.key` lineage) must be held off-Git.
MinIO otherwise drops out of ArgoCD's recovery path.

## Risks

- Tearing down site3's ArgoCD destroys the v2 warm standby; if v3 is
  abandoned mid-run, restore it via v2 scripts before anything else.
- SOPS must be installed on host (check docker.io/pip availability; age
  binary already present from v1).
- Keep velero installed but unused (it's v2's variable; uninstalling it
  would change two variables).
- IPv6/`-4`, fence checks (memory #156), gate scripts — same hygiene as v2.

## Success criteria

1. site3 rebuilt from zero reaches the same gate as v1/v2 (one active site +
   DNS serving, apps Synced except intentional-broken).
2. Residue bundle ≤ a handful of values (record the exact list).
3. RPO evidence: DR-window commit present after bootstrap with commit→fence
   gap in seconds.
4. Drift-loss demo captured (the honest cost).
5. Wall-time breakdown: terraform+helm vs unseal vs reconcile, vs v1/v2 rows.
