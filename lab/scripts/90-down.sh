#!/usr/bin/env bash
# Full teardown. Removes lab resources by explicit name only.
source "$(dirname "$0")/lib.sh"
for c in site1 site3 target-s1 target-s3; do
  kind get clusters 2>/dev/null | grep -qx "$c" && kind delete cluster --name "$c"
done
docker rm -f vault gitea minio 2>/dev/null || true
docker volume rm gitea-data 2>/dev/null || true
echo "lab resources removed (miniodata volume kept; delete manually if wanted)"
