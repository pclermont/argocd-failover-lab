#!/usr/bin/env bash
# 45-target-rbac.sh - RBAC on the TARGET clusters for the Terraform-minted
# controller credentials. The cluster secrets Terraform writes carry the
# argocd/argocd-application-controller bearer token; its ClusterRoleBinding
# (created at target provisioning) points at ClusterRole
# argocd-application-controller, which must exist on each target or every
# cache sync fails with "clusterrole not found".
set -euo pipefail
cd "$(dirname "$0")/.."
source scripts/lib.sh

for t in target-s1 target-s3; do
  log "applying argocd-application-controller ClusterRole on $t"
  kubectl --context "kind-$t" apply -f - <<'EOF'
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRole
metadata:
  name: argocd-application-controller
rules:
  - apiGroups: ["*"]
    resources: ["*"]
    verbs: ["*"]
  - nonResourceURLs: ["*"]
    verbs: ["*"]
EOF
  # Ensure the binding exists even on a freshly recreated target.
  kubectl --context "kind-$t" create clusterrolebinding argocd-application-controller \
    --clusterrole=argocd-application-controller \
    --serviceaccount=argocd:argocd-application-controller \
    --dry-run=client -o yaml | kubectl --context "kind-$t" apply -f -
done
log "target RBAC ready"
