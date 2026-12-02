#!/usr/bin/env bash
# Terraform layer: MinIO s3 backend, providers argoproj-labs/argocd + vault.
# apply = make tf-apply. Reuses the argocd-config token from bootstrap.
#
# Chain: token/crt files (40-bootstrap) -> Vault KV (vault_generic_secret)
#        -> argocd_cluster (reads KV) -> labels/shard patched post-apply
#        (the public provider cannot manage secret metadata; documented
#        adaptation for the private module's behavior).
source "$(dirname "$0")/lib.sh"
TF_DIR="$LAB/terraform"
VAULT_ADDR_LAB="http://127.0.0.1:8200"

# shellcheck disable=SC1090
source "$STATE/argocd-tokens.env"
[ -d "$STATE/tf-creds" ] || die "run bootstrap first: $STATE/tf-creds missing"

# The argocd provider talks to the Argo CD API over a supervised
# port-forward: a bare kubectl port-forward lingers as a zombie listener when
# the backing pods roll (observed mid-apply: terraform then waits forever on
# a dead socket). The supervisor keeps a live forward bound to 18080.
export KUBECONFIG="${KUBECONFIG:-$HOME/.kube/config}"
ensure_forward() {
  while true; do
    if ! pgrep -f "port-forward service/argocd-server.*18080" >/dev/null 2>&1; then
      kubectl --context kind-site1 -n argocd port-forward \
        service/argocd-server 18080:80 >/dev/null 2>&1 &
      sleep 3
    fi
    sleep 2
  done
}
ensure_forward &
FORWARD_PID=$!
cleanup() { kill "$FORWARD_PID" 2>/dev/null || true
            pkill -f "port-forward service/argocd-server.*18080" 2>/dev/null || true; }
trap cleanup EXIT INT TERM
for _ in $(seq 1 15); do
  ss -ltn 2>/dev/null | grep -q 18080 && break; sleep 1
done
ss -ltn 2>/dev/null | grep -q 18080 || die "port-forward 18080 not up"

export TF_VAR_kubeconfig_path="$STATE/kubeconfig"
# Provider v7 has an empty config schema — it reads these env vars instead.
export ARGOCD_SERVER="127.0.0.1:18080"
export ARGOCD_AUTH_TOKEN="${ARGOCD_CONFIG_TOKEN_SITE1:?re-run 31-bootstrap site1}"
export ARGOCD_INSECURE=true ARGOCD_GRPC_WEB=true
export TF_VAR_vault_address="$VAULT_ADDR_LAB"
export TF_VAR_vault_token="lab-root-token"   # lab dev-mode Vault, state file
export TF_VAR_cluster_credentials_dir="$STATE/tf-creds"

# Dev-mode Vault is in-memory: mounts and secrets vanish on every restart,
# and Terraform would then send empty bearer tokens to Argo CD.
bash "$(dirname "$0")/25-vault.sh" >/dev/null 2>&1 \
  || log "WARN: vault provisioning incomplete — check scripts/25-vault.sh"

label_cluster_secrets() { # module-equivalent: shard + lab/* labels on target-*
  for site in site1 site3; do
    for name in $(kubectl --context "kind-$site" -n argocd get secret \
        -l argocd.argoproj.io/secret-type=cluster \
        -o jsonpath='{.items[*].metadata.name}' 2>/dev/null); do
      tgt=${name#cluster-}
      case $tgt in target-*) ;; *) continue ;; esac
      site_tag=${tgt##*-}          # s1 | s3
      # With controller.replicas>1 the chart runs a 4-replica statefulset and
      # Argo CD shards by ordinal; shard names are the ordinals ("0".."3",
      # verified in controller logs). Pin each target to its own shard.
      shard=$([ "$site_tag" = s1 ] && echo 0 || echo 1)
      kubectl --context "kind-$site" -n argocd label secret "$name" --overwrite \
        "argocd.argoproj.io/shard=$shard" \
        lab/env=lab "lab/site=$site_tag" >/dev/null
    done
    log "cluster secret labels applied on $site"
  done
}

printf '[default]\naws_access_key_id = minioadmin\naws_secret_access_key = %s\n' \
  "$(cat "$STATE/minio-password")" > "$STATE/empty-aws-creds"
# MinIO creates buckets in its configured default region (eu-central-1);
# the backend region must match or S3 returns 301.
AWS_REGION=eu-central-1 \
AWS_ACCESS_KEY_ID=minioadmin \
AWS_SECRET_ACCESS_KEY="$(cat "$STATE/minio-password")" \
AWS_S3_ENDPOINT=http://127.0.0.1:19000 \
AWS_ENDPOINT_URL=http://127.0.0.1:19000 \
AWS_EC2_METADATA_DISABLED=true \
AWS_S3_USE_PATH_STYLE=true \
S3_SKIP_FORCE_DESTROY=true \
S3_USE_LOCKFILE=false \
  terraform -chdir="$TF_DIR" init -reconfigure -no-color \
    -backend-config="bucket=terraform-state" \
    -backend-config="key=site1/argocd/terraform.tfstate" \
    -backend-config="region=eu-central-1" \
    -backend-config="skip_credentials_validation=true" \
    -backend-config="skip_metadata_api_check=true" \
    -backend-config="skip_region_validation=true" \
    -backend-config="skip_requesting_account_id=true" \
    -backend-config="endpoint=http://127.0.0.1:19000" \
    -backend-config="use_path_style=true" \
    -backend-config="shared_credentials_file=$STATE/empty-aws-creds" 2>&1 | grep -aiE "successfully|error" | head -5

# Pre-create destination namespaces on the targets: the tf-managed project
# (like most production ArgoCD projects) denies cluster-scoped Namespace
# creates, so CreateNamespace-based sync would fail with
# "resource :Namespace is not permitted in project".
for TARGET_CTX in kind-target-s1 kind-target-s3; do
  kubectl --context "$TARGET_CTX" create ns tf-demo --dry-run=client -o yaml \
    | kubectl --context "$TARGET_CTX" apply -f - >/dev/null 2>&1 || true
done

case "${1:-plan}" in
  plan)
    terraform -chdir="$TF_DIR" plan -no-color -input=false
    ;;
  apply)
    terraform -chdir="$TF_DIR" apply -no-color -input=false -auto-approve
    label_cluster_secrets
    log "note: terraform plan will always show the cluster-secret label" \
        "attributes as an outside-apply drift (provider cannot manage them)"
    ;;
  label)
    label_cluster_secrets
    ;;
  *)
    die "usage: $0 [plan|apply|label]"
    ;;
esac
