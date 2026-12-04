#!/usr/bin/env bash
# v2 (Velero): restore of the ArgoCD control plane — replaces v1's
# fetch.sh + decrypt + argocd apply flow (61-restore.sh).
# The destination only needs the Velero plugin + BSL (62-velero-install.sh);
# one command pulls the archive from MinIO and recreates everything.
#
#   64-velero-restore.sh CTX                 # latest backup -> CTX
#   64-velero-restore.sh CTX BACKUP_NAME     # specific backup
source "$(dirname "$0")/lib.sh"

CTX="${1:?usage: 64-velero-restore.sh CTX [BACKUP]}"
BACKUP="${2:-}"
kubectl --context "$CTX" get ns >/dev/null || die "no access to context $CTX"

if [ -z "$BACKUP" ]; then
  BACKUP=$(velero backup get --kubecontext "$CTX" 2>/dev/null \
    | awk '$2=="Completed"{print $1}' | sort | tail -1)
  [ -n "$BACKUP" ] || die "no Completed backups visible to $CTX"
fi
log "restoring backup $BACKUP into $CTX ..."

RNAME="restore-$(date +%H%M%S)"
velero restore create "$RNAME" --from-backup "$BACKUP" \
  --kubecontext "$CTX" >/dev/null
PH=""
for i in $(seq 1 120); do
  PH=$(velero restore get "$RNAME" --kubecontext "$CTX" -o json | jq -r '.items[0].status.phase // .status.phase' || true)
  [ "$PH" = Completed ] && break
  sleep 5
done
[ "$PH" = Completed ] || die "restore $RNAME did not complete (phase=$PH)"
velero restore get "$RNAME" --kubecontext "$CTX"
# Warnings are expected (already-existing resources); Errors are not.
ERR=$(velero restore get "$RNAME" --kubecontext "$CTX" -o json | jq -r '(.items[0].status.validationErrors // .status.validationErrors // []) | join("; ")' || true)
log "restore $RNAME finished: phase=$PH validationErrors=${ERR:-none}"
