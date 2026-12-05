#!/usr/bin/env bash
# Restore the Terraform provider cache into .terraform/ on a fresh clone.
#
# Why this exists: the provider binaries (the argocd one is ~129 MB) exceed
# GitHub's 100 MB per-file push limit, so they are not tracked in Git. They
# travel as a Release asset instead. `.terraform.lock.hcl` (tracked) pins the
# versions and hashes, so `terraform init` after this fetch needs no registry.
#
# Usage: ./fetch-provider.sh   (run from anywhere; operates on its own dir)
set -euo pipefail
cd "$(dirname "$0")"

REPO="pclermont/argocd-failover-lab"
TAG="lab-deps"
ASSET="tf-provider-cache.zip"
TMP="$(mktemp)"
trap 'rm -f "$TMP"' EXIT

echo "Downloading $ASSET from release $TAG of $REPO ..."
if command -v gh >/dev/null 2>&1; then
  gh release download "$TAG" -R "$REPO" -p "$ASSET" -O "$TMP"
else
  curl -fsSL -o "$TMP" \
    "https://github.com/$REPO/releases/download/$TAG/$ASSET"
fi

unzip -o -q "$TMP"   # contains .terraform/providers/... relative paths
find .terraform/providers -type f -name 'terraform-provider-*' -exec chmod +x {} +

echo "Provider cache restored under $(pwd)/.terraform — 'terraform init' now works offline."
