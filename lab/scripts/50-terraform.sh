#!/usr/bin/env bash
# Terraform layer: MinIO s3 backend, provider argoproj-labs/argocd.
# apply = make tf-apply. Reuses the argocd-config token from bootstrap.
source "$(dirname "$0")/lib.sh"
CTX=kind-site1
TF_DIR="$LAB/terraform"

# shellcheck disable=SC1090
source "$STATE/argocd-tokens.env"
export TF_VAR_argocd_server=127.0.0.1:18080
export TF_VAR_argocd_token="$ARGOCD_ARGOCD_CONFIG_TOKEN"

AWS_REGION=us-east-1 \
AWS_ACCESS_KEY_ID=minioadmin \
AWS_SECRET_ACCESS_KEY="$(cat "$STATE/minio-password")" \
AWS_S3_ENDPOINT=127.0.0.1:19000 \
AWS_USE_SSL=false \
S3_SKIP_FORCE_DESTROY=true \
S3_USE_LOCKFILE=false \
  terraform -chdir="$TF_DIR" init -reconfigure \
    -backend-config="bucket=terraform-state" \
    -backend-config="key=site1/argocd/terraform.tfstate" \
    -backend-config="region=us-east-1" 2>&1 | grep -aE "successfully|error|Error" | head -3

if [ "${1:-plan}" = apply ]; then
  terraform -chdir="$TF_DIR" apply -auto-approve
else
  terraform -chdir="$TF_DIR" plan
fi
