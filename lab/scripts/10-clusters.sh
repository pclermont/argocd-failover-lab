#!/usr/bin/env bash
# Create kind clusters: site1, site3, target-s1, target-s3.
# API servers use default in-cluster port 6443; kind maps them to random host
# ports on 127.0.0.1 (contexts kind-<name> hold the real endpoints).
# Argo CD UI NodePort 30443 is published per site: site1 host 30443,
# site3 host 30444 (two containers cannot bind the same host port; recorded
# deviation from spec's identical per-site URLs).
source "$(dirname "$0")/lib.sh"

kind create cluster --name site1 --wait 120s <<'EOF'
kind: Cluster
apiVersion: kind.x-k8s.io/v1alpha4
nodes:
  - role: control-plane
    extraPortMappings:
      - containerPort: 30443
        hostPort: 30443
        protocol: TCP
EOF

kind create cluster --name site3 --wait 120s <<'EOF'
kind: Cluster
apiVersion: kind.x-k8s.io/v1alpha4
nodes:
  - role: control-plane
    extraPortMappings:
      - containerPort: 30443
        hostPort: 30444
        protocol: TCP
EOF

kind create cluster --name target-s1 --wait 120s
kind create cluster --name target-s3 --wait 120s

# attach all clusters to the internal network for name-based access
for c in site1 site3 target-s1 target-s3; do
  ensure_net
  ip=$(docker inspect -f '{{range.NetworkSettings.Networks}}{{.IPAddress}}{{end}}' "$c-control-plane")
  docker network connect argolab-internal "$c-control-plane" 2>/dev/null || true
  log "$c: docker-internal $ip"
done
kubectl config get-contexts
