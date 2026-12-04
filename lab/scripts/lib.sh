#!/usr/bin/env bash
# Shared helpers. Source this.
set -euo pipefail
LAB="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
STATE="$LAB/state"
BIN="$LAB/bin"
EVIDENCE="$(cd "$LAB/.." && pwd)/evidence"
mkdir -p "$STATE" "$BIN" "$EVIDENCE"

pw() { # deterministic lab password from a label
  echo "Lab-$(echo -n "argocd-failover-2026-$1" | sha256sum | cut -c1-18)-x"
}

log() { echo "[lab] $(date +%H:%M:%S) $*"; }
die() { echo "[lab] ERROR: $*" >&2; exit 1; }

require_cmd() {
  local c
  for c in "$@"; do
    command -v "$c" >/dev/null || die "missing required command: $c"
  done
}

ensure_net() { # create docker network if missing
  docker network inspect "$1" >/dev/null 2>&1 || docker network create "$1" >/dev/null
}

wait_tcp() { # <host> <port> <name> [timeout_s]
  local host="$1" port="$2" name="$3" t="${4:-60}" i=0
  while ! (exec 3<>"/dev/tcp/$host/$port") 2>/dev/null; do
    i=$((i + 1))
    if [ "$i" -gt "$t" ]; then log "TIMEOUT waiting for $name ($host:$port)"; return 1; fi
    sleep 1
  done
  log "$name reachable at $host:$port"
}

# log_debug MSG -- per-attempt diagnostics, only with LAB_DEBUG=1
log_debug() {
  if [ "${LAB_DEBUG:-0}" = 1 ]; then
    echo "[lab debug] $(date -u +%H:%M:%S) $*" >> "${LOG_FILE:-/dev/null}" || true
  fi
}

# api_post URL JSON_BODY [BEARER_TOKEN] -> body on stdout, 0 on HTTP 2xx.
# Retries while a port-forward to argocd-server transiently answers non-JSON
# ("Not Found", "rpc error...") during endpoint propagation, or with 5xx.
# 401/403 tolerate up to 3 consecutive occurrences (a rollout can briefly
# route to a not-ready pod returning an empty 401), then stop immediately:
# never hammer a rejected login (per-pod lockout).
api_post() {
  local url="$1" body="$2" token="${3:-}" attempt out http auth_streak=0
  for attempt in $(seq 1 15); do
    if [ -n "$token" ]; then
      out=$(curl -sk -m 10 -w '\n%{http_code}' -X POST "$url" \
        -H "Authorization: Bearer $token" -H 'Content-Type: application/json' \
        -d "$body" 2>/dev/null) || out=""
    else
      out=$(curl -sk -m 10 -w '\n%{http_code}' -X POST "$url" \
        -H 'Content-Type: application/json' \
        -d "$body" 2>/dev/null) || out=""
    fi
    http="${out##*$'\n'}"
    out="${out%$'\n'*}"
    case "$http" in
      2??) printf '%s' "$out"; return 0 ;;
      401|403)
        auth_streak=$((auth_streak + 1))
        if [ "$auth_streak" -ge 3 ]; then printf '%s' "$out"; return 1; fi ;;
      *) auth_streak=0 ;;
    esac
    log_debug "api_post attempt $attempt $url http=${http:-conn-fail}"
    sleep 2
  done
  printf '%s' "$out"
  return 1
}

# save_secret KEY VALUE — append/replace KEY="VALUE" in $STATE/secrets.env (0600).
save_secret() {
  local key="$1" val="$2" f="$STATE/secrets.env"
  touch "$f" && chmod 600 "$f"
  if grep -q "^${key}=" "$f" 2>/dev/null; then
    local tmp; tmp=$(mktemp)
    sed "s|^${key}=.*|${key}=\"${val}\"|" "$f" > "$tmp" && mv "$tmp" "$f"
  else
    printf '%s="%s"\n' "$key" "$val" >> "$f"
  fi
}

get_secret() { # KEY -> value or empty
  grep -m1 "^$1=" "$STATE/secrets.env" 2>/dev/null | cut -d'"' -f2- | sed 's/"$//'
}

# hash_pw PLAINTEXT -> bcrypt hash (Argo CD accepts $2b$ via golang bcrypt).
hash_pw() {
  python3 -c 'import bcrypt,sys; print(bcrypt.hashpw(sys.argv[1].encode(), bcrypt.gensalt(rounds=10)).decode())' "$1"
}

# ensure_account_password ACCOUNT SITE — deterministic lab password; bcrypt
# hash + login enabled written straight to argocd-secret (idempotent across
# helm upgrades, since values set accounts.<a>.enabled=false to avoid
# double-managed clear passwords).
ensure_account_password() {
  local account="$1" site="$2" secret plain hash
  secret="accounts.${account}.password"
  plain=$(pw "${account}-${site}")
  hash=$(hash_pw "$plain")
  kubectl --context "kind-$site" -n argocd patch secret argocd-secret --type merge \
    -p "{\"data\":{\"${secret}\":\"$(printf '%s' "$hash" | base64 -w0)\"}}" >/dev/null
  kubectl --context "kind-$site" -n argocd patch cm argocd-cm --type merge \
    -p "{\"data\":{\"accounts.${account}.enabled\":\"true\"}}" >/dev/null
  save_secret "argocd-password-${account}-${site}" "$plain"
  log "Password set for $account@$site"
}
