#!/usr/bin/env bash
# Install Argo CD v3.5.7 (chart argo-cd 10.11.7) on site1 and site3.
# Optional args: site1 | site3 | both (default both)
source "$(dirname "$0")/lib.sh"
TARGET="${1:-both}"

# Fresh-host prerequisite: the `argo` chart repo must be registered (it existed
# on the original host and a clone has none). Kept tolerant so an offline rerun
# still works from helm's chart cache.
helm repo add argo https://argoproj.github.io/argo-helm >/dev/null 2>&1 || true
helm repo update argo >/dev/null 2>&1 || true

install_site() {
  local site="$1" ctx="kind-$1"
  local domain="argocd-$site.lab.dev"
  log "Installing Argo CD on $site ($domain)"
  sed "s|\${DOMAIN}|$domain|g" "$LAB/helm/lab-values.yaml" > "$STATE/lab-values-$site.yaml"

  # FIX (2026-12-01): lab-ca apply ran BEFORE helm created the namespace,
  # so the pipeline failed under pipefail. Create the ns first.
  kubectl --context "$ctx" create namespace argocd --dry-run=client -o yaml \
    | kubectl --context "$ctx" apply -f - >/dev/null

  # CA trust for the cluster (Gitea/MinIO/Vault certs) — recorded deviation:
  # the lab uses a private CA, real deployments use corporate trust.
  kubectl --context "$ctx" create secret tls lab-ca \
    --cert="$STATE/certs/ca.crt" --key="$STATE/certs/ca.key" \
    -n argocd --dry-run=client -o yaml | kubectl --context "$ctx" apply -f - >/dev/null

  helm --kube-context "$ctx" upgrade --install argocd argo/argo-cd \
    --version 10.11.7 -n argocd --create-namespace \
    -f "$STATE/lab-values-$site.yaml" \
    --set "controller.metrics.enabled=false" \
    --set "server.metrics.enabled=false" \
    --force-conflicts --wait --timeout 10m 2>&1 | tail -2

  # TLS for the API server via ingress... kind has no ingress controller;
  # instead we expose argocd-server NodePort 30443 is plain HTTP; TLS is
  # terminated by the container. We keep server TLS enabled inside and use
  # port-forward + CLI for API tests; browsers accept the self-signed CA.
  kubectl --context "$ctx" -n argocd patch svc argocd-server -p \
    '{"spec":{"ports":[{"name":"http","port":80,"targetPort":8080,"nodePort":30443,"protocol":"TCP"}],"type":"NodePort"}}' 2>/dev/null || true
}

case "$TARGET" in
  site1|site3) install_site "$TARGET" ;;
  both) install_site site1; install_site site3 ;;
  *) die "usage: $0 [site1|site3|both]" ;;
esac

for s in site1 site3; do
  log "$s pods:"
  kubectl --context "kind-$s" -n argocd get pods -o wide | tail -n +1 | awk '{print "  " $1, $3}'
done
