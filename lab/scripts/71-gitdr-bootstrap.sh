#!/usr/bin/env bash
# v3 Git-native DR: cold-bootstrap a management site from Git.
# Assumes ArgoCD itself is already installed (helm via 50-terraform.sh).
# Decrypts the age residue bundle from the v3-gitdr branch, applies it,
# syncs the root app, and reports wall time (RTO-v3) and final state.
#
# Usage: 71-gitdr-bootstrap.sh <site1|site3> [residue-site]
#   residue-site defaults to <site>: which site's residue to restore FROM
#   (cross-site DR: 71-gitdr-bootstrap.sh site3 site1).
set -euo pipefail
LAB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=lib.sh
source "$LAB_DIR/scripts/lib.sh"
SITE="${1:?usage: $0 <site1|site3> [residue-site]}"
SRC="${2:-$SITE}"
CTX="kind-${SITE}"
kubectl config get-contexts -o name | grep -qx "$CTX" || die "missing context $CTX"

REPO_DIR="$(git -C "$LAB_DIR" rev-parse --show-toplevel)"
RESIDUE="$REPO_DIR/v3/residue/residue-${SRC}.age"
AGE_KEY="$LAB_DIR/state/v3-age.key"
[ -f "$RESIDUE" ] || die "missing $RESIDUE (run 70-gitdr-export-residue.sh $SRC)"
[ -f "$AGE_KEY" ] || die "missing $AGE_KEY"

T0=$(date +%s)
WORK="$(mktemp -d)"; trap 'rm -rf "$WORK"' EXIT
age -d -i "$AGE_KEY" -o "$WORK/residue.yaml" "$RESIDUE"
log "residue decrypted ($(wc -c < "$WORK/residue.yaml") bytes)"

# cluster-target-* secrets are script-built (50-terraform.sh), not residue;
# make sure they exist before applications reference them. Argo appends a hash
# to the name, so check by label, not exact name.
have=$(kubectl --context "$CTX" -n argocd get secret -l argocd.argoproj.io/secret-type=cluster --no-headers 2>/dev/null | wc -l)
[ "$have" -ge 2 ] || die "expected >=2 cluster secrets on $CTX, found $have — run 50-terraform.sh first"

# AppProject must exist before its Applications validate; the bundle list is
# alphabetical (applications before appprojects), so pass 1 creates projects
# and tolerates rejected apps, pass 2 completes. kubectl apply is idempotent.
kubectl --context "$CTX" -n argocd apply -f "$WORK/residue.yaml" 2>&1 | tail -3 || true
kubectl --context "$CTX" -n argocd apply -f "$WORK/residue.yaml" 2>&1 | tail -3
log "residue applied at $(( $(date +%s) - T0 ))s"

# root-projects is the app-of-apps entrypoint
kubectl --context "$CTX" -n argocd wait --timeout=120s \
  application/root-projects --for=condition=Healthy 2>/dev/null || true

# settle + report
N=0; READY=0
while [ $N -lt 40 ]; do
  TOTAL=$(kubectl --context "$CTX" -n argocd get application --no-headers 2>/dev/null | wc -l)
  READY=$(kubectl --context "$CTX" -n argocd get application -o json 2>/dev/null | \
    jq '[.items[] | select(.status.sync.status=="Synced")] | length' 2>/dev/null || echo 0)
  log "apps: ${READY}/${TOTAL} Synced (t=$(( $(date +%s) - T0 ))s)"
  [ "$TOTAL" -gt 0 ] && [ "$READY" -eq "$TOTAL" ] && break
  sleep 5
done
E1=$(date +%s)
log "RTO-v3 (bootstrap start -> all Synced): $((E1 - T0))s  [${READY}/${TOTAL}]"
kubectl --context "$CTX" -n argocd get application \
  -o custom-columns=NAME:.metadata.name,SYNC:.status.sync.status,HEALTH:.status.health.status --no-headers 2>/dev/null
