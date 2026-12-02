#!/usr/bin/env bash
# Bootstrap Argo CD on site1 and site3: accounts, RBAC, API tokens, cluster
# registration (labels+shards, mirroring the private tooling-argocd module),
# and push the declarative config to Gitea.
#
# FIXES recorded vs earlier draft:
#  - admin.enabled=false (like prod) means the old admin-login fallback path
#    could never work; passwords are created directly in argocd-secret.
#  - the loop never minted the argocd-config token Terraform needs and wrote
#    shell-invalid names (ARGOCD_ARGOCD-CONFIG_TOKEN); names are now sanitized.
#  - bootstrap previously only handled site1; site3 must be bootstrapped too
#    (failover tests require identical accounts/clusters on both).
#  - target-cluster registration is owned by terraform/ (Vault KV -> provider),
#    mirroring the real chain (private module wrote the same KV); this script
#    only emits the per-cluster credential files Terraform reads. The public
#    provider has no labels support on argocd_cluster, so 50-terraform.sh
#    applies labels/shard to the secrets post-apply with kubectl (adaptation).
source "$(dirname "$0")/lib.sh"

# FIX (2026-12-01): API tokens are minted by 31-bootstrap-argocd.sh (CLI flow;
# v3.5.7 has no working REST token endpoint). This script must not truncate
# the shared token file.
TOKEN_FILE="$STATE/argocd-tokens.env"
TF_CREDS="$STATE/tf-creds"
mkdir -p "$TF_CREDS"; chmod 700 "$TF_CREDS"

# --- helpers ---------------------------------------------------------------
bcrypt_hash() { # python3 stdlib bcrypt (same algorithm Argo CD validates)
python3 - "$1" <<'PY'
import bcrypt,sys
print(bcrypt.hashpw(sys.argv[1].encode(), bcrypt.gensalt(rounds=10)).decode())
PY
}
need_bcrypt() {
python3 -c 'import bcrypt' 2>/dev/null || { log "installing python bcrypt..."; pip3 install --user --break-system-packages bcrypt >/dev/null 2>&1 || pip3 install --user bcrypt >/dev/null 2>&1 || { echo 'pip3 install bcrypt failed; see results.md prerequisites' >&2; exit 1; }; }
}
# Set (or reset) a local-account password. v3.5.7 stores it as a plain bcrypt
# hash under the secret key "accounts.<name>.password" (+ ".updatedAt"),
# verified against session.go/settings.go. Dots in secret keys need no
# escaping in kubectl patches (tested with kubectl 1.37.3).
# FIX (2026-12-01a): hashed the account name instead of the password.
# FIX (2026-12-01b): the key was built as "<name>.password", missing the
# "accounts." prefix, so the server never found a hash under the key it reads
# and every local-account login failed with "Invalid username or password".
ensure_account_password() { # <ctx> <account> <password>
  local h key
  h=$(bcrypt_hash "$3")
  key="accounts.${2}.password"
  kubectl --context "$1" -n argocd patch secret argocd-secret --type merge \
    -p "{\"stringData\":{\"${key}\":\"${h}\",\"${key}.updatedAt\":\"$(date -u +%Y-%m-%dT%H:%M:%SZ)\"}}" >/dev/null
}
emit_tf_credentials() { # <cluster-name> -- write decoded token/cert for Terraform
  local name=$1 src ca crt key
  src=$(kubectl config view --raw -o json | jq -r --arg c "kind-$name" '.clusters[]|select(.name==$c)|.cluster')
  ca=$(jq -r '.["certificate-authority-data"] // empty' <<<"$src")
  # kind stores client creds in the user entry referenced by the context
  crt=$(kubectl config view --raw -o json | jq -r --arg c "kind-$name" '[.contexts[]|select(.context.cluster==$c)][0].context.user as $u | .users[]|select(.name==$u)|.user["client-certificate-data"] // empty')
  key=$(kubectl config view --raw -o json | jq -r --arg c "kind-$name" '[.contexts[]|select(.context.cluster==$c)][0].context.user as $u | .users[]|select(.name==$u)|.user["client-key-data"] // empty')
  if [ -z "$crt" ]; then
    log "cluster $name: no embedded client cert in kubeconfig; cannot emit credentials"
    return 1
  fi
  # Vault holds the real (decoded) values; the provider base64-encodes them
  # into the cluster secret when creating it.
  printf '%s' "$ca" | base64 -d > "$TF_CREDS/$name.crt"
  printf '%s\n%s\n' "$crt" "$key" > "$TF_CREDS/$name.token"
  chmod 600 "$TF_CREDS/$name."*
  log "emitted Terraform credentials for $name (token+ca) in $TF_CREDS"
}

# --- per-site bootstrap ------------------------------------------------------
for site in site1 site3; do
  CTX="kind-$site"; NP=$([ "$site" = site1 ] && echo 30443 || echo 30444)
  log "bootstrapping $site..."
  kubectl --context "$CTX" -n argocd rollout status deploy/argocd-server --timeout=180s >/dev/null

  # RBAC lives in helm/lab-values.yaml (memory #9: helm owns these resources);
  # FIX (2026-12-01): removed the inline patch cm argocd-rbac-cm here — it
  # replaced policy.csv wholesale and dropped the "accounts, update" grant,
  # breaking cross-account token minting.

  need_bcrypt
  for a in argocd-config argocd-enroller argocd-readonly; do
    ensure_account_password "$CTX" "$a" "$(pw "$a-$site")"
  done
  # let the server pick up the secret change
  kubectl --context "$CTX" -n argocd rollout restart deploy/argocd-server >/dev/null
  kubectl --context "$CTX" -n argocd rollout status deploy/argocd-server --timeout=180s >/dev/null

  # FIX (2026-12-01): removed the REST token-mint block here — v3.5.7 returns
  # 404 on every token path (see 31-bootstrap-argocd.sh, which mints via CLI).

  # target-* clusters are registered by terraform/ (Vault KV -> argocd_cluster),
  # so only emit the credential files it reads; both sites get both targets
  # because failover drills need the peer region available on each site.
  emit_tf_credentials target-s1
  emit_tf_credentials target-s3
done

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
