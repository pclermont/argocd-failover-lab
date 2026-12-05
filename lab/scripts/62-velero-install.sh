#!/usr/bin/env bash
# v2 backup subsystem: Velero server on both ArgoCD sites (site1, site3).
# Backup storage = the SAME MinIO as v1 (bucket velero-backups), so the
# comparison isolates exactly one change: admin-export+age vs Velero.
# No node-agent: v1 backups never contained volume data (ArgoCD Redis state
# is regenerable), so v2 stays equivalent.
source "$(dirname "$0")/lib.sh"

VVELERO=${VVELERO:-v1.18.2}
VPLUGIN=${VPLUGIN:-v1.15.0}   # chart 12.2.5 default (v1.19.1) does not exist upstream
CHART_VER=${CHART_VER:-12.2.5}
GW=$(docker network inspect argolab-internal -f '{{(index .IPAM.Config 0).Gateway}}' | cut -d/ -f1)
# MinIO is a container on argolab-internal; from inside a kind cluster only
# its docker-network IP is routable (the `minio` name does not resolve there).
MINIO_IP=$(docker inspect minio -f '{{range $k, $v := .NetworkSettings.Networks}}{{if eq $k "argolab-internal"}}{{$v.IPAddress}}{{end}}{{end}}')
MINIO_PW=$(cat "$STATE/minio-password")

log "creating MinIO bucket velero-backups ..."
docker exec minio sh -c "
  mc alias set local http://127.0.0.1:9000 minioadmin '$MINIO_PW' >/dev/null &&
  mc mb -p local/velero-backups" 2>&1 | tail -1

for CTX in kind-site1 kind-site3; do
  log "installing velero $VVELERO on $CTX ..."
  kubectl --context "$CTX" create ns velero --dry-run=client -o yaml | kubectl --context "$CTX" apply -f - >/dev/null
  kubectl --context "$CTX" -n velero delete secret cloud-credentials --ignore-not-found >/dev/null
  # pre-load image: kind nodes have no reliable Docker Hub route at pull time
  docker pull -q "docker.io/velero/velero:$VVELERO" >/dev/null || true
  NAME=$(echo "$CTX" | sed 's/^kind-//')
  for img in "docker.io/velero/velero:$VVELERO" "docker.io/velero/velero-plugin-for-aws:$VPLUGIN"; do
    docker pull -q "$img" >/dev/null 2>&1 && kind load docker-image "$img" --name "$NAME" >/dev/null 2>&1 || true
  done
  # Fresh-host prerequisite: register the velero chart repo (see 30-install-argocd.sh).
  helm repo add velero https://vmware-tanzu.github.io/helm-charts >/dev/null 2>&1 || true
  helm repo update velero >/dev/null 2>&1 || true
  helm --kube-context "$CTX" upgrade --install velero velero/velero \
    --version "$CHART_VER" -n velero \
    --set configuration.backupStorageLocation[0].name=minio \
    --set configuration.backupStorageLocation[0].provider=aws \
    --set configuration.backupStorageLocation[0].bucket=velero-backups \
    --set configuration.backupStorageLocation[0].bucketPrefix="$NAME/" \
    --set configuration.backupStorageLocation[0].config.s3Url="http://$MINIO_IP:9000" \
    --set-json "credentials.secretContents={\"cloud\":\"[default]\\naws_access_key_id = minioadmin\\naws_secret_access_key = $MINIO_PW\"}" \
    --set configuration.backupStorageLocation[0].default=true \
    --set configuration.backupStorageLocation[0].config.region=minio \
    --set configuration.backupStorageLocation[0].config.s3ForcePathStyle=true \
    --set snapshotsEnabled=false \
    --set deployNodeAgent=false \
    --set nodeAgent.privileged=false \
    --set initContainers[0].name=velero-plugin-for-aws \
    --set initContainers[0].image=docker.io/velero/velero-plugin-for-aws:$VPLUGIN \
    --set initContainers[0].volumeMounts[0].mountPath=/target \
    --set initContainers[0].volumeMounts[0].name=plugins \
    --set resources.requests.cpu=50m \
    --set resources.requests.memory=128Mi \
    --wait --timeout 8m 2>&1 | tail -2 || die "velero helm install failed on $CTX"
done

log "BSL status:"
for CTX in kind-site1 kind-site3; do
  printf '%s: ' "$CTX"
  kubectl --context "$CTX" -n velero get bsl -o jsonpath='{.items[0].status.phase}{"  "}{"\n"}'
done
