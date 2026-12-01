#!/usr/bin/env bash
# Create kind clusters: site1, site3, target-s1, target-s3 (idempotent:
# existing clusters are skipped).
# API servers use default in-cluster port 6443; kind maps them to random host
# ports on 127.0.0.1 (contexts kind-<name> hold the real endpoints).
# Argo CD UI NodePort 30443 is published per site: site1 host 30443,
# site3 host 30444 (two containers cannot bind the same host port; recorded
# deviation from spec's identical per-site URLs).
#
# Fix recorded (2026-12-01): kind's default node tag raced image selection and
# nodes failed with "could not find a log line that matches ...Multi-User
# System..." when host fs.inotify.max_user_instances (128) was exhausted by
# other containers. Host sysctl raised to 8192 via
# /etc/sysctl.d/99-kind-inotify.conf; node image pinned below.
source "$(dirname "$0")/lib.sh"
NODE_IMAGE="${KIND_NODE_IMAGE:-kindest/node:v1.34.0}"

create() { # name [stdin-config]
  local name=$1
  if kind get clusters 2>/dev/null | grep -qx "$name"; then
    log "cluster $name already exists, skipping"
    return 0
  fi
  kind create cluster --name "$name" --image "$NODE_IMAGE" --wait 180s
}

create site1 <<'EOF'
kind: Cluster
apiVersion: kind.x-k8s.io/v1alpha4
nodes:
  - role: control-plane
    extraPortMappings:
      - containerPort: 30443
        hostPort: 30443
        protocol: TCP
EOF

create site3 <<'EOF'
kind: Cluster
apiVersion: kind.x-k8s.io/v1alpha4
nodes:
  - role: control-plane
    extraPortMappings:
      - containerPort: 30443
        hostPort: 30444
        protocol: TCP
EOF

create target-s1
create target-s3

# attach all clusters to the internal network for name-based access
for c in site1 site3 target-s1 target-s3; do
  ensure_net argolab-internal
  ip=$(docker inspect -f '{{range.NetworkSettings.Networks}}{{.IPAddress}}{{end}}' "$c-control-plane")
  docker network connect argolab-internal "$c-control-plane" 2>/dev/null || true
  log "$c: docker-internal $ip"
done
kubectl config get-contexts
