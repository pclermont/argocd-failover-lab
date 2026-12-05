#!/usr/bin/env bash
# v3 Git-native DR: export the non-Git-derivable residue of a management site,
# encrypt with age, commit it to the v3-gitdr branch. The commit IS the backup;
# RPO = commit->fence gap. See V3-GIT-DR.md. Deviation from spec: plain `age`
# is used instead of sops (sops binaries are not downloadable in this env).
#
# Usage: 70-gitdr-export-residue.sh <site1|site3>
set -euo pipefail
LAB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=lib.sh
source "$LAB_DIR/scripts/lib.sh"
SITE="${1:?usage: $0 <site1|site3>}"
CTX="kind-${SITE}"
# Fresh-host guard: the context may exist in kubeconfig while its cluster is
# gone (rebuilt machine); fail here, not mid-export.
docker inspect "${SITE}-control-plane" >/dev/null 2>&1 \
  || die "cluster container ${SITE}-control-plane not running - bring the lab up first"
kubectl config get-contexts -o name | grep -qx "$CTX" || die "missing context $CTX"

STATE_DIR="$LAB_DIR/state"
AGE_KEY="$STATE_DIR/v3-age.key"
AGE_PUB="$STATE_DIR/v3-age.pub"
REPO_DIR="$(git -C "$LAB_DIR" rev-parse --show-toplevel)"
V3_DIR="$REPO_DIR/v3/residue"
BRANCH="v3-gitdr"

# age keypair (private key is lab state, never committed — memory #134)
if [ ! -f "$AGE_KEY" ]; then
  age-keygen -o "$AGE_KEY" 2>/dev/null
  age-keygen -y "$AGE_KEY" > "$AGE_PUB"
  chmod 600 "$AGE_KEY"
  log "generated age keypair -> $(basename "$AGE_PUB"): $(cat "$AGE_PUB")"
fi
RECIPIENT="$(cat "$AGE_PUB")"

WORK="$(mktemp -d)"; trap 'rm -rf "$WORK"' EXIT
strip_meta() {
  kubectl --context "$CTX" -n argocd get "$1" -o json | \
    jq 'del(.metadata.uid, .metadata.resourceVersion, .metadata.creationTimestamp,
            .metadata.managedFields, .metadata.ownerReferences, .metadata.generation,
            .metadata.annotations."kubectl.kubernetes.io/last-applied-configuration")'
}

BUNDLE="$WORK/residue.yaml"; : > "$BUNDLE"
for obj in secret/argocd-secret configmap/argocd-cm configmap/argocd-rbac-cm; do
  if kubectl --context "$CTX" -n argocd get "$obj" >/dev/null 2>&1; then
    strip_meta "$obj" >> "$BUNDLE"; echo "---" >> "$BUNDLE"
    log "residue: $obj"
  fi
done
# Application + AppProject baseline: the Git source of these is partial (the
# lab created several imperatively). Captured as residue so bootstrap is
# complete; a finding of this experiment is exactly which ones are non-Git.
kubectl --context "$CTX" -n argocd get application,appprojects -o json | \
  jq 'del(.items[].status, .items[].metadata.uid, .items[].metadata.resourceVersion,
        .items[].metadata.creationTimestamp, .items[].metadata.managedFields,
        .items[].metadata.ownerReferences, .items[].metadata.generation)' \
  > "$WORK/apps.json"
log "residue: $(jq '.items | length' "$WORK/apps.json") Application/AppProject objects"
jq '{apiVersion:"v1",kind:"List",metadata:{},items:[.items[]]}' "$WORK/apps.json" >> "$BUNDLE"
echo "" >> "$BUNDLE"

OUT="$V3_DIR/residue-${SITE}.age"
mkdir -p "$V3_DIR"
age -r "$RECIPIENT" -o "$OUT" "$BUNDLE"
cp "$AGE_PUB" "$V3_DIR/age.pub"
wc -c "$OUT" | awk '{print "encrypted residue bytes: " $1}'

cd "$REPO_DIR"
git ls-files --error-unmatch "$V3_DIR/age.pub" >/dev/null 2>&1 || git add "$V3_DIR/.gitkeep" 2>/dev/null || true
git add "$OUT" "$V3_DIR/age.pub"
git -c user.name="v3-gitdr" commit -m "v3 residue export: ${SITE} @ $(date -u +%Y-%m-%dT%H:%M:%SZ)" >/dev/null
COMMIT_SHA="$(git rev-parse HEAD)"
EPOCH="$(date +%s)"
log "committed $COMMIT_SHA (epoch $EPOCH) — this commit is the v3 backup"
if git remote get-url origin >/dev/null 2>&1; then
  git push origin "HEAD:$(git branch --show-current)" \
    || die "push failed — commit $COMMIT_SHA is local only"
else
  log "no git remote configured — Git-as-backup here is the local repo (lab has no origin); documented limitation"
fi
log "RPO helper: record this epoch; RPO = fence_epoch - $EPOCH"
