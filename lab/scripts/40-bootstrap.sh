#!/usr/bin/env bash
# Bootstrap Argo CD on site1: accounts, RBAC, API tokens, local secret, push config to git.
source "$(dirname "$0")/lib.sh"
CTX=kind-site1
TOKEN_FILE="$STATE/argocd-tokens.env"; chmod 600 "$TOKEN_FILE"
: > "$TOKEN_FILE"

log "waiting for argocd-server on site1..."
for i in $(seq 1 60); do
  kubectl --context $CTX -n argocd rollout status deploy/argocd-server --timeout=20s >/dev/null 2>&1 && break
  sleep 5
done
kubectl --context $CTX get deploy -n argocd

# RBAC: mirror the real group->role mapping; lab accounts get explicit bindings
kubectl --context $CTX -n argocd patch cm argocd-rbac-cm --type merge \
  -p '{"data":{"policy.csv":"g, INTACTLAB_PLATFORM-ARGOCD_NON-PROD_ADMIN, role:org-admin\ng, argocd-config, role:org-admin\ng, argocd-enroller, role:org-admin\ng, argocd-readonly, role:readonly\n"}}'

true

mint() { # <account> -> token
  local acct=$1 token
  token=$(kubectl --context $CTX -n argocd port-forward svc/argocd-server 18080:80 >/dev/null 2>&1 &
    PF=$!; sleep 2
    curl -sk -X POST "https://127.0.0.1:18080/api/v1/session/user/$acct/token" \
      -H "Authorization: Bearer $CONFIG_JWT" \
      -H 'Content-Type: application/json' \
      -d "{\"id\":\"lab-$acct\",\"capabilities\":[\"apiKey\"]}" | jq -r .token
    kill $PF 2>/dev/null; wait 2>/dev/null)
  [ -n "$token" ] && [ "$token" != null ] || { echo "FATAL: token mint failed for $acct"; exit 1; }
  echo "export ARGOCD_${acct^^}_TOKEN=$token" >> "$TOKEN_FILE"
  log "token minted for $acct"
}

# create accounts first via CLI (accounts API needs an authenticated session)
PF=$(kubectl --context $CTX -n argocd port-forward svc/argocd-server 18080:80 >/dev/null 2>&1 & echo $!)
sleep 3
CFG_PW=$(pw argocd-config)
CONFIG_JWT=$(curl -sk -X POST https://127.0.0.1:18080/api/v1/session -d '{"username":"argocd-config","password":"'"$CFG_PW"'"}' | jq -r .token)
if [ -z "$CONFIG_JWT" ] || [ "$CONFIG_JWT" = null ]; then
  # account missing: create it as local admin via API using the local secret
  ADMIN_SECRET=$(kubectl --context $CTX -n argocd get secret argocd-secret -o jsonpath='{.data.admin\.password}' | base64 -d)
  CONFIG_JWT=$(curl -sk -X POST https://127.0.0.1:18080/api/v1/session -d '{"username":"admin","password":"'"$ADMIN_SECRET"'"}' | jq -r .token)
  for a in argocd-config argocd-enroller argocd-readonly; do
    curl -sk -X POST https://127.0.0.1:18080/api/v1/accounts -H "Authorization: Bearer $CONFIG_JWT" \
      -H 'Content-Type: application/json' \
      -d "{\"name\":\"$a\",\"enabled\":true,\"capabilities\":[\"apiKey\",\"login\"],\"password\":\"$(pw $a)\"}" >/dev/null
  done
  CONFIG_JWT=$(curl -sk -X POST https://127.0.0.1:18080/api/v1/session -d '{"username":"argocd-config","password":"'"$(pw argocd-config)"'"}' | jq -r .token)
fi
[ -n "$CONFIG_JWT" ] && [ "$CONFIG_JWT" != null ] || { kill $PF; echo "FATAL: could not authenticate"; exit 1; }
echo "export ARGOCD_CONFIG_LOGIN_JWT=$CONFIG_JWT" >> "$TOKEN_FILE"

for a in argocd-enroller argocd-readonly; do
  token=$(curl -sk -X POST "https://127.0.0.1:18080/api/v1/session/user/$a/token" \
    -H "Authorization: Bearer $CONFIG_JWT" -H 'Content-Type: application/json' \
    -d "{\"id\":\"lab-$a\",\"capabilities\":[\"apiKey\"]}" | jq -r .token)
  [ "$token" != null ] && echo "export ARGOCD_${a^^}_TOKEN=$token" >> "$TOKEN_FILE" && log "token: $a"
done
kill $PF 2>/dev/null || true

# store the admin token in the local state (the real env keeps this in Vault)
ADMIN_TOKEN=$(kubectl --context $CTX -n argocd get secret argocd-secret -o jsonpath='{.data.admin\.password}' | base64 -d)
echo "export ARGOCD_LOCAL_ADMIN_PW=$ADMIN_TOKEN" >> "$TOKEN_FILE"

# push declarative config to gitea
log "pushing config to gitea..."
GITEA_PW=$(cat "$STATE/gitea-admin.password")
REPO_DIR="$LAB/manifests/config-repo"
if [ ! -d "$REPO_DIR/.git" ]; then
  git -C "$REPO_DIR" init -q -b master
  git -C "$REPO_DIR" config user.email lab@lab.local
  git -C "$REPO_DIR" config user.name lab
  git -C "$REPO_DIR" remote add origin "http://gitea-admin:$GITEA_PW@127.0.0.1:3000/platform/argocd-config-site1.git"
fi
git -C "$REPO_DIR" add -A
git -C "$REPO_DIR" commit -q -m "bootstrap lab config" || true
git -C "$REPO_DIR" push -q origin master 2>&1 | tail -1 || git -C "$REPO_DIR" push -q -u origin main 2>&1 | tail -1
log "bootstrap complete; tokens in $TOKEN_FILE"
