#!/usr/bin/env bash
# Post-install bootstrap: local users, API tokens (via CLI), RBAC, OIDC (optional Dex),
# notifications, resource limits. Mirrors argocd-config expectations for the lab.
set -euo pipefail
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib.sh"

SITE="${1:?usage: $0 <site1|site3>}"
CTX="kind-$SITE"
DOM="argocd-$SITE.lab.dev"
PF_PORT=18080

# Port-forward for API operations
cleanup() { [[ -n "${PF_PID:-}" ]] && kill "${PF_PID}" 2>/dev/null || true; }
trap cleanup EXIT
kubectl --context "$CTX" -n argocd port-forward svc/argocd-server ${PF_PORT}:443 >/dev/null 2>&1 &
PF_PID=$!
sleep 3

log_debug() { echo "  $(date +%H:%M:%S) $*" >> "${STATE}/bootstrap-debug.log"; }
# The lab server serves TLS on 443 (insecure: false) with our own CA; skip verify to the port-forward.
api_post() {
  local path="$1" data="$2"
  local resp http_code body
  resp=$(curl -sk -m 10 -w '\n%{http_code}' -X POST "https://127.0.0.1:${PF_PORT}${path}" \
    -H 'Content-Type: application/json' -d "$data")
  http_code="${resp##*$'\n'}"
  body="${resp%$'\n'*}"
  if [[ ! "$http_code" =~ ^2 ]]; then
    log_debug "POST $path -> HTTP $http_code body=$(echo "$body" | head -c 500)"
    die "POST $path failed: HTTP $http_code $body"
  fi
  printf '%s' "$body"
}
api_get() {
  local path="$1"
  curl -sk -m 10 -X GET "https://127.0.0.1:${PF_PORT}${path}" -H 'Content-Type: application/json'
}

# Bootstrap account passwords. Values keep accounts.<a>.enabled unset and no
# clear passwords, so we write bcrypt hashes straight to argocd-secret and
# enable the accounts in argocd-cm here (post-install; helm upgrade will wipe
# these — 31 must re-run after every 30-install). admin is disabled in values
# entirely; robot accounts are the only logins.

ensure_account_password argocd-config "$SITE"
ensure_account_password argocd-enroller "$SITE"
ensure_account_password argocd-forge "$SITE"

# RBAC (policy.default role:readonly, org-admin mapping, account groups) is owned
# by lab-values.yaml configs.rbac — do not kubectl-patch it here, or helm upgrades
# hit field-manager conflicts.

# OIDC: no external IdP in the lab (no Dex connector); argocd-cm is owned by
# values, and RBAC binds the robot accounts directly to roles via `g` lines.
# Group-based logins are exercised through local accounts instead.

# Notifications (minimal stub: account notifications; we skip external providers)
kubectl --context "$CTX" -n argocd patch cm argocd-notifications-cm --type merge -p '{"data":{"service.email.lab":"disabled"}}' 2>/dev/null || true

# API tokens: ArgoCD 3.5 exposes no working REST path for account tokens
# (POST /api/v1/accounts/{name}/token returns 404), so mint via the CLI over
# grpc-web using a JWT obtained from /api/v1/session.
# Note: rapid failed logins trip Argo CD's login rate limiter — retry loops need
# backoff, not fast polling.
export ARGOCD_SERVER="127.0.0.1:${PF_PORT}" ARGOCD_INSECURE=true ARGOCD_GRPC_WEB=true
JWT_CACHE=""
mint_token() {
  local account="$1" jwt token
  if [[ -z "$JWT_CACHE" ]]; then
    # Password hashes land in argocd-secret asynchronously; retry login briefly.
    for _ in $(seq 1 12); do
      JWT_CACHE=$(curl -sk -m 10 -X POST "https://127.0.0.1:${PF_PORT}/api/v1/session" \
        -H 'Content-Type: application/json' \
        -d "{\"username\":\"argocd-config\",\"password\":\"$(pw argocd-config-$SITE)\"}" | jq -r .token) || true
      [[ -n "$JWT_CACHE" && "$JWT_CACHE" != "null" ]] && break
      sleep 5
    done
    [[ -n "$JWT_CACHE" && "$JWT_CACHE" != "null" ]] || die "login as argocd-config@$SITE failed"
  fi
  local resp
  # Idempotency: drop any token entry with our id from the account's token list
  # in argocd-secret before minting (entries are stored as a JSON array).
  local cur toks
  cur=$(kubectl --context "$CTX" -n argocd get secret argocd-secret \
    -o jsonpath="{.data.accounts\.${account}\.tokens}" | base64 -d 2>/dev/null || true)
  if [[ -n "$cur" ]]; then
    toks=$(printf '%s' "$cur" | jq -c '[.[] | select(.id != "lab-'$SITE'")]' 2>/dev/null || true)
    [[ -n "$toks" ]] && kubectl --context "$CTX" -n argocd patch secret argocd-secret \
      --type merge -p "{\"data\":{\"accounts.${account}.tokens\":\"$(printf '%s' "$toks" | base64 -w0)\"}}" >/dev/null && sleep 2
  fi
  resp=$(ARGOCD_AUTH_TOKEN="$JWT_CACHE" argocd --server "127.0.0.1:${PF_PORT}" \
    --insecure --grpc-web account generate-token --account "$account" \
    --id "lab-${SITE}" </dev/null 2>&1 | tr -d '\r\n')
  token=$(printf '%s' "$resp" | grep -o 'eyJ[A-Za-z0-9._=-]*' | head -1)
  if [[ ! "$token" == eyJ* ]]; then
    log_debug "mint_token($account) response: ${resp:0:500}"
    die "token mint failed for $account@$SITE: ${resp:0:200}"
  fi
  printf '%s' "$token"
}
# 50-terraform.sh sources state/argocd-tokens.env for ARGOCD_*_TOKEN vars.
# Merge semantics: replace only this site's entries, keep the other site's.
TOKENS_ENV="$STATE/argocd-tokens.env"
touch "$TOKENS_ENV"; chmod 600 "$TOKENS_ENV"
_tmp=$(mktemp); grep -vE "ARGOCD_(CONFIG|ENROLLER|FORGE)_TOKEN_${SITE^^}=" "$TOKENS_ENV" > "$_tmp" || true; mv "$_tmp" "$TOKENS_ENV"
for ACCOUNT in argocd-config argocd-enroller argocd-forge; do
  TOKEN=$(mint_token "$ACCOUNT")
  VAR="ARGOCD_$(printf '%s' "${ACCOUNT#argocd-}" | tr 'a-z' 'A-Z')_TOKEN_${SITE^^}"
  printf '%s="%s"\n' "$VAR" "$TOKEN" >> "$TOKENS_ENV"
  log "Token minted: $ACCOUNT@$SITE -> $VAR"
done

# Resource limits and polling jitter (120s reconcile, repo-server limits)
# (applied in values; this confirms runtime setting exists)
if ! kubectl --context "$CTX" -n argocd get cm argocd-cmd-params-cm -o jsonpath='{.data.timeout\.reconciliation}' | grep -q 120; then
  die "timeout.reconciliation not applied"
fi

# Core app-of-apps project
kubectl --context "$CTX" -n argocd apply -f - <<'EOF'
apiVersion: argoproj.io/v1alpha1
kind: AppProject
metadata:
  name: lab
  namespace: argocd
spec:
  description: ArgoCD failover lab
  sourceRepos:
  - https://git.lab.dev
  - https://git.lab
  - '*'
  destinations:
  - namespace: '*'
    server: https://kubernetes.default.svc
  - namespace: '*'
    server: '*'
  clusterResourceWhitelist:
  - group: '*'
    kind: '*'
  namespaceResourceWhitelist:
  - group: '*'
    kind: '*'
EOF

log "Bootstrap complete: $SITE"
