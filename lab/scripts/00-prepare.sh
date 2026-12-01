#!/usr/bin/env bash
# Infra preparation: docker networks, gitea/vault/minio containers, certs,
# gitea orgs/repos, MinIO buckets, Vault kv-v2 seed. Idempotent.
source "$(dirname "$0")/lib.sh"
mkdir -p "$STATE/certs" "$STATE/backup"

# `kind` may not exist yet (kind creates it with the first cluster); creating it
# up-front is fine — kind reuses an existing network with that name.
ensure_net argolab-internal
ensure_net kind
docker volume create gitea-data >/dev/null

for c in gitea vault minio; do
  log "ensuring container $c ..."
  docker compose -f "$LAB/docker/$c-compose.yml" up -d
done

wait_tcp 127.0.0.1 3000 gitea 120
wait_tcp 127.0.0.1 19000 minio 60   # host port 19000: 9000 taken by mlflow-minio
wait_tcp 127.0.0.1 8200 vault 60

# MinIO root password lives in state (compose uses the same default).
echo minioadmin > "$STATE/minio-password"

bash "$LAB/scripts/01-certs.sh"
bash "$LAB/scripts/02-gitea-bootstrap.sh"

log "ensuring MinIO buckets ..."
MINIO_PW=$(cat "$STATE/minio-password")
docker exec minio sh -c "
  mc alias set local http://127.0.0.1:9000 minioadmin '$MINIO_PW' >/dev/null &&
  mc mb -p local/argocd-backups >/dev/null 2>&1;
  mc mb -p local/terraform-state >/dev/null 2>&1;
  mc ls local" | sed 's/^/[minio] /'

log "seeding Vault (kv-v2) ..."
curl -sf -o /dev/null http://127.0.0.1:8200/v1/sys/seal-status
curl -s -o /dev/null -X POST http://127.0.0.1:8200/v1/sys/mounts/secret \
  -H 'X-Vault-Token: lab-root-token' \
  -d '{"type":"kv","options":{"version":"2"}}' || true
curl -s -o /dev/null -X POST http://127.0.0.1:8200/v1/secret/data/lab/git-creds \
  -H 'X-Vault-Token: lab-root-token' \
  -d '{"data":{"username":"gitea-admin","password":"PLACEHOLDER-rotated-in-lab"}}'
log "infra ready"
