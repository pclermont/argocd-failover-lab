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

# port-forward the site1 API for the duration of this script
kubectl --context kind-site1 -n argocd port-forward svc/argocd-server 18080:443 >/dev/null 2>&1 &
PF=$!; trap 'kill $PF 2>/dev/null || true' EXIT
sleep 2

export TF_VAR_argocd_server=127.0.0.1:18080
export TF_VAR_argocd_token="$ARGOCD_ARGOCD_CONFIG_SITE1_TOKEN"
export TF_VAR_vault_address="$VAULT_ADDR_LAB"
export TF_VAR_vault_token="lab-root-token"   # lab dev-mode Vault, state file
export TF_VAR_cluster_credentials_dir="$STATE/tf-creds"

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

AWS_REGION=us-east-1 \
AWS_ACCESS_KEY_ID=minioadmin \
AWS_SECRET_ACCESS_KEY="$(pw minio)" \
AWS_S3_ENDPOINT=http://127.0.0.1:19000 \
AWS_USE_SSL=false \
S3_SKIP_FORCE_DESTROY=true \
S3_USE_LOCKFILE=false \
  terraform -chdir="$TF_DIR" init -reconfigure -no-color \
    -backend-config="bucket=terraform-state" \
    -backend-config="key=site1/argocd/terraform.tfstate" \
    -backend-config="region=us-east-1" 2>&1 | grep -aiE "successfully|error" | head -5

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
