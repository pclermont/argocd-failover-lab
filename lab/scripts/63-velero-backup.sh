#!/usr/bin/env bash
# v2 (Velero): backup of the ArgoCD control plane to replace v1's
# `argocd admin export` + age + mc pipeline (60-backup.sh).
# One Velero Backup CR does export + upload; MinIO holds the archive;
# retention via --ttl instead of the keep-12 loop.
#
#   63-velero-backup.sh                 # ad-hoc backup on kind-site1
#   63-velero-backup.sh CTX             # ad-hoc on another site
#   63-velero-backup.sh --cron CTX      # install the every-5-min schedule
source "$(dirname "$0")/lib.sh"

CTX="kind-site1"
MODE="once"
if [ "${1:-}" = "--cron" ]; then MODE="cron"; CTX="${2:-kind-site1}"; elif [ -n "${1:-}" ]; then CTX="$1"; fi

kubectl --context "$CTX" get ns >/dev/null || die "no access to context $CTX"

# Namespaces: the ArgoCD control plane (Applications, Projects, secrets).
# No volume data — same scope as v1's admin export (memory #148).
if [ "$MODE" = "cron" ]; then
  velero schedule create argocd-config --schedule="*/5 * * * *" \
    --include-namespaces argocd --ttl 168h --kubecontext "$CTX" 2>/dev/null \
    || log "schedule argocd-config already exists on $CTX"
  log "cron schedule active on $CTX (every 5 min, keep 7d)"
else
  NAME="argocd-config-$(date +%Y%m%d-%H%M%S)"
  velero backup create "$NAME" --include-namespaces argocd --ttl 168h \
    --kubecontext "$CTX" >/dev/null
  log "backup $NAME requested on $CTX"
  PH=""
  for i in $(seq 1 60); do
    PH=$(velero backup get "$NAME" --kubecontext "$CTX" -o json | jq -r '.items[0].status.phase // .status.phase' || true)
    [ "$PH" = Completed ] && break
    sleep 5
  done
  [ "$PH" = Completed ] || die "backup $NAME did not complete (phase=$PH)"
  velero backup get "$NAME" --kubecontext "$CTX"
  # Prove the object actually landed in MinIO (bucket velero-backups;
  # the minio container ships an mc alias `loc` on 127.0.0.1:9000)
  log "objects in MinIO velero-backups/backups/$NAME:"
  docker exec minio sh -c "mc ls -r loc/velero-backups/backups/$NAME 2>&1 | tail -3"
  log "backup_ok $NAME"
fi
