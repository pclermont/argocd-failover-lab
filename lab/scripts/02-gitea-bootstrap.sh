#!/usr/bin/env bash
# Create gitea admin, orgs, repos, demo chart content. Idempotent.
source "$(dirname "$0")/lib.sh"
GITEA_PW=$(pw gitea-admin)
GITEA=http://127.0.0.1:3000

# Deviation recorded: the stock image starts in Gitea "install page" mode
# (INSTALL_LOCK=false) and its API is not mounted until configured. Finalize
# the config in-place: lock the install, allow basic auth over HTTP (lab-
# internal HTTP, documented deviation), default branch master to match spec.
changed=0
if ! docker exec gitea grep -q '^INSTALL_LOCK = true' /data/gitea/conf/app.ini 2>/dev/null; then
  docker exec gitea sed -i \
    -e 's|^INSTALL_LOCK = false|INSTALL_LOCK = true|' \
    -e 's|^ROOT_URL = .*|ROOT_URL = http://127.0.0.1:3000/|' \
    /data/gitea/conf/app.ini
  changed=1
fi
if ! docker exec gitea grep -q '^BASIC_AUTH_REQUIRE_TLS' /data/gitea/conf/app.ini 2>/dev/null; then
  docker exec gitea sed -i '/^DISABLE_REGISTRATION = true/a BASIC_AUTH_REQUIRE_TLS = false' \
    /data/gitea/conf/app.ini
  changed=1
fi
if ! docker exec gitea grep -q '^DEFAULT_BRANCH' /data/gitea/conf/app.ini 2>/dev/null; then
  docker exec gitea sh -c \
    'printf "\n[git]\nDEFAULT_BRANCH = master\n" >> /data/gitea/conf/app.ini'
  changed=1
fi
if [ "$changed" = 1 ]; then
  docker restart gitea >/dev/null && log "gitea config finalized + restarted"
fi

log "waiting for gitea API (cold start can take ~40s)..."
ok=0
for i in $(seq 1 90); do
  code=$(curl -s -o /dev/null -w '%{http_code}' "$GITEA/api/v1/user" 2>/dev/null || true)
  # any HTTP status other than 000/404 means the API router is mounted
  if [ "$code" != 000 ] && [ "$code" != 404 ]; then ok=1; break; fi
  sleep 2
done
[ "$ok" = 1 ] || { echo "FATAL: gitea API not reachable"; exit 1; }

docker exec -u git -e GITEA_CONFIG=/data/gitea/conf/app.ini gitea \
  gitea admin user create --username gitea-admin \
  --password "$GITEA_PW" --email admin@gitea.lab.dev --admin >/dev/null 2>&1 \
  && log "admin created" || log "admin already exists (or create failed; verify below)"
curl -fsS -u "gitea-admin:$GITEA_PW" "$GITEA/api/v1/user" >/dev/null \
  || { echo "FATAL: gitea admin auth failed"; exit 1; }
log "gitea admin auth OK"
echo "$GITEA_PW" > "$STATE/gitea-admin.password"; chmod 600 "$STATE/gitea-admin.password"

curl -sS -u "gitea-admin:$GITEA_PW" "$GITEA/api/v1/user" | jq -er .username | grep -q gitea-admin \
  || { echo "FATAL: gitea admin login failed"; exit 1; }

for org in platform teams; do
  code=$(curl -sS -o /dev/null -w '%{http_code}' -u "gitea-admin:$GITEA_PW" -X POST "$GITEA/api/v1/orgs" \
    -H 'Content-Type: application/json' -d "{\"username\":\"$org\"}")
  log "org $org: $code (201 created / 422 exists)"
done

mkrepo() { # <org> <repo>
  code=$(curl -sS -o /dev/null -w '%{http_code}' -u "gitea-admin:$GITEA_PW" -X POST "$GITEA/api/v1/orgs/$1/repos" \
    -H 'Content-Type: application/json' -d "{\"name\":\"$2\",\"auto_init\":true,\"default_branch\":\"master\"}")
  log "repo $1/$2: $code (201 created / 409 exists)"
}
# repo names must match config-repo/apps.yaml + terraform references
mkrepo platform argocd-config-site1
mkrepo platform demo-charts

# push helm charts into platform/demo-charts (master; layout charts/<name>)
TMP=$(mktemp -d)
mkdir -p "$TMP/demo-charts"
rsync -a --exclude '.git' "$LAB/manifests/charts/" "$TMP/demo-charts/"
(
  cd "$TMP/demo-charts"
  git init -q -b master
  git remote add origin "http://gitea-admin:$GITEA_PW@127.0.0.1:3000/platform/demo-charts.git"
  git config user.email lab@lab.local; git config user.name lab
  git add -A
  git commit -qm "lab demo charts" || true
  git push -q -f origin master && log "demo-charts pushed"
)
rm -rf "$TMP"
log "gitea bootstrap done"
