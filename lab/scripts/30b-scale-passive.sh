#!/usr/bin/env bash
# Scale site3 Argo CD to passive (repo-server and appset-controller to 0, controller to 0, server to 1).
# The active site will run 4 controller replicas and 2 server replicas; the passive stays minimal.
set -euo pipefail
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib.sh"

SITE="${1:?usage: $0 <site>}"
CTX="kind-$SITE"

require_cmd kubectl

log "Scaling $SITE to passive mode (controller=0, repo-server=0, appset=0, server=1)"
kubectl --context "$CTX" -n argocd scale deploy argocd-application-controller --replicas=0 || {
  # maybe sts
  kubectl --context "$CTX" -n argocd scale sts argocd-application-controller --replicas=0
}
kubectl --context "$CTX" -n argocd scale deploy argocd-repo-server --replicas=0 || true
kubectl --context "$CTX" -n argocd scale deploy argocd-applicationset-controller --replicas=0 || true
kubectl --context "$CTX" -n argocd scale deploy argocd-server --replicas=1 || true

# Wait for rollouts to stabilize
kubectl --context "$CTX" -n argocd wait --for=condition=available deploy/argocd-server --timeout=120s || true

log "$SITE is now passive"
