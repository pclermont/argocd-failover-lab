#!/usr/bin/env bash
# Provision the lab Vault to match what argocd-config's Terraform and the
# enroller flow expect (rebuilt from the reference doc; no Intact access):
#   - KV v2 mount at var.vault_kv_mount (default ifc-lab-devops)
#   - userpass auth for the lab roles
#   - policies: read/write scoped to the lab prefixes
# Idempotent; safe to re-run (dev-mode Vault loses its mounts on restart,
# which is exactly when you need to re-run this).
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "${SCRIPT_DIR}/lib.sh"

require_cmd curl jq

export VAULT_ADDR="http://127.0.0.1:${VAULT_HOST_PORT:-8200}"
export VAULT_TOKEN="${VAULT_ROOT_TOKEN:-lab-root-token}"

log "Vault at ${VAULT_ADDR} (root token from state, never printed)"
for _ in $(seq 1 30); do
  curl -fsS "${VAULT_ADDR}/v1/sys/health" >/dev/null 2>&1 && break
  sleep 2
done
curl -fsS "${VAULT_ADDR}/v1/sys/seal-status" | jq -e '.sealed == false' >/dev/null
log "Vault is reachable and unsealed"

KV_MOUNT="ifc-lab-devops"
PREFIX="ops-tools"

# KV v2 mount (idempotent)
if ! curl -s "${VAULT_ADDR}/v1/sys/mounts" -H "X-Vault-Token: ${VAULT_TOKEN}" | jq -e ".data[\"${KV_MOUNT}/\"]" >/dev/null; then
  curl -sfS "${VAULT_ADDR}/v1/sys/mounts/${KV_MOUNT}" \
    -H "X-Vault-Token: ${VAULT_TOKEN}" \
    -d "{\"type\":\"kv\",\"options\":{\"version\":\"2\"}}"
  log "Enabled KV v2 at ${KV_MOUNT}/"
else
  log "KV v2 already mounted at ${KV_MOUNT}/"
fi

# userpass auth (idempotent)
if ! curl -s "${VAULT_ADDR}/v1/sys/auth" -H "X-Vault-Token: ${VAULT_TOKEN}" | jq -e '.data["userpass/"]' >/dev/null; then
  curl -sfS "${VAULT_ADDR}/v1/sys/auth/userpass" \
    -H "X-Vault-Token: ${VAULT_TOKEN}" \
    -d '{"type":"userpass"}'
  log "Enabled userpass auth"
fi

# Policies: config writer (argocd-config's Terraform), enroller (its own subtree).
write_policy() {
  local name="$1" rules="$2"
  curl -sfS "${VAULT_ADDR}/v1/sys/policies/acl/${name}" \
    -H "X-Vault-Token: ${VAULT_TOKEN}" \
    -d "$(jq -nc --arg r "${rules}" '{policy:$r}')"
  log "Policy ${name} applied"
}
write_policy lab-argocd-config "$(cat <<EOF
path "${KV_MOUNT}/metadata/${PREFIX}/terraform/argocd-config/#" { capabilities = ["create","read","update","delete","list"] }
path "${KV_MOUNT}/data/${PREFIX}/terraform/argocd-config/#"   { capabilities = ["create","read","update","delete"] }
path "${KV_MOUNT}/delete/${PREFIX}/terraform/argocd-config/#" { capabilities = ["delete"] }
EOF
)"
write_policy lab-enroller "$(cat <<EOF
path "${KV_MOUNT}/metadata/${PREFIX}/argocd/lab/enroller/#" { capabilities = ["create","read","update","delete","list"] }
path "${KV_MOUNT}/data/${PREFIX}/argocd/lab/enroller/#"     { capabilities = ["create","read","update","delete"] }
path "${KV_MOUNT}/delete/${PREFIX}/argocd/lab/enroller/#"   { capabilities = ["delete"] }
EOF
)"

# Users: one per role. Passwords are the lab's deterministic pw() values.
upsert_user() {
  local name="$1" policies="$2"
  local p; p="$(pw "$name")"
  if curl -sf "${VAULT_ADDR}/v1/auth/userpass/users/${name}" -H "X-Vault-Token: ${VAULT_TOKEN}" >/dev/null; then
    curl -sfS "${VAULT_ADDR}/v1/auth/userpass/users/${name}" \
      -H "X-Vault-Token: ${VAULT_TOKEN}" \
      -d "$(jq -nc --arg p "${p}" --arg pol "${policies}" '{password:$p, policies:($pol|split(","))}')" >/dev/null
  else
    curl -sfS "${VAULT_ADDR}/v1/auth/userpass/users/${name}" \
      -H "X-Vault-Token: ${VAULT_TOKEN}" \
      -d "$(jq -nc --arg p "${p}" --arg pol "${policies}" '{password:$p, policies:($pol|split(","))}')" >/dev/null
  fi
  log "Vault user ${name} -> policies ${policies}"
}
upsert_user argocd-config  lab-argocd-config
upsert_user argocd-enroller lab-enroller

log "Vault provisioned. Mounts now:"
curl -s "${VAULT_ADDR}/v1/sys/mounts" -H "X-Vault-Token: ${VAULT_TOKEN}" | jq -r '.data | keys[]' | grep -v '^cubbyhole\|^identity\|^system\|^token' || true
