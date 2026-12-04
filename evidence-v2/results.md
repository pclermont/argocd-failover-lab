# v2 (Velero) — Test results

Same environment, scenarios, and gates as v1 (SCENARIOS.md); only the
backup/restore subsystem differs (Velero 1.18.2 + shared MinIO bucket).
v1 rows quoted from frozen results.md for side-by-side reading.

| Test | Result | Notes |
|---|---|---|
| T4-v2 warm failover | PASS | Scheduled backup (cron `*/5 * * * *`, schedule `argocd-config`) → fence site1 (controllers→0) → `velero restore` into site3 (Completed, 0 errors, 3 s; 129 items) → unfence site3 (1→4 shards, #114) → 11 apps, all Synced/Healthy except intentionally-broken `fb-marker2` → DNS cutover site3, healthz 200 (first poll). Timings: fence→restore-complete ≈35 s, unfence→reconciled ≈6 min 44 s (wall clock of poll loop; apps converged ~1 min, remainder = waiting on the never-syncing `fb-marker2`), DNS ≤5 s. RPO ≤5 min (schedule interval) vs v1 on-demand backup (RPO ≈0 but manual). |
| T8-v2 failback + DR carriage | PASS | DR-window content pushed to Git during passive phase and verified live on target-s3 (2/2 ready, rev `1abc3e4d`) — carriage proof before any failback action. Fence site3 → Velero backup on site3 (Completed, 0 errors, ~30 s, bucket objects verified #152) → DR adoption into site1 (backup CR auto-synced from object storage after velero restart, ~1 min) → restore site1 (Completed, 0 errors) → unfence site1 (→4) → 11 apps converge with only `fb-marker2` OutOfSync → DNS cutover site1, healthz 200 first poll. T8 gate PASS. Timings: fence→restore ≈9 min (dominated by one-time DR-adoption discovery + my CR-copy mistake, below), restore→stable-apps ≈12 min (includes shared-resource collision remediation, below), DNS ≤2 s. |

## v2-specific findings

- **DR adoption of a backup taken on the peer site**: the bucket is shared, but
  Backup CRs are namespaced per cluster. Copying a Completed Backup CR by hand
  does NOT work — site1's velero treats it as a *new request* and fails with
  `backup already exists in object storage`. Correct move: do nothing; velero
  syncs backups that exist in object storage but not as CRs at startup and every
  `--backup-sync-period` (default 1m). A `rollout restart deploy/velero` adopts
  it in <60 s, phase Completed, ready to restore. (v1 had no analogue — its
  import read the object store directly.)
- **Restore semantics**: velero skips existing resources by default (93 warnings
  on the T4 restore); a faithful DR that updates live objects needs
  `--existing-resource-policy=update`.
- **Shared-resource collision re-ignited**: `fb-marker` and its twin
  `fb-marker2` manage the same Deployments in `lab-demo`. After restore+unfence
  on site1 the twin *won* the ownership race (tracking-ids rewritten, apps
  flipped: `fb-marker` OutOfSync). Remediation = re-annotate the live
  Deployments' `argocd.argoproj.io/tracking-id` back to `fb-marker:...`; the
  clone is then blocked by shared-resource prevention and the system settles to
  the v1-equivalent terminal state (only `fb-marker2` OutOfSync). v1's import
  path never re-ran a reconcile against live objects, so this race was v2-only.
  Lesson: the deliberately-broken twin must be excluded (or the app-of-apps
  deduplicated) before any future restore-based failback.
- **TTL units**: velero `--ttl` is Go duration — `7d` invalid, use `168h`.
- **velero CLI JSON shape differs by subcommand** — table is stable, so scripted
  polls use `kubectl get backups/restores.velero.io -o json | jq` instead.
- Install gotchas (fixed in `scripts/62-velero-install.sh`): chart default
  plugin tag v1.19.1 doesn't exist → pin `velero-plugin-for-aws:v1.15.0`;
  snapshots disabled (`--no-default-snapshot-location`); BSL needs in-cluster
  MinIO URL `http://172.30.0.4:9000`, `region: minio`, `default=true`;
  credentials must go through chart `credentials.secretContents`
  (`/credentials/cloud`) or velero falls back to IMDS.
