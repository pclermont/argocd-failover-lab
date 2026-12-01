#!/usr/bin/env bash
# Verifies host DNS entries for lab names. Never edits /etc/hosts silently.
set -u
missing=0
for h in gitea.lab.dev vault.lab.dev minio.lab.dev \
         argocd-site1.lab.dev argocd-site3.lab.dev; do
  ip=$(getent hosts "$h" | awk '{print $1; exit}')
  if [ -z "$ip" ]; then
    echo "MISSING $h"; missing=1
  else
    echo "ok $h -> $ip"
  fi
done
if [ "$missing" = 1 ]; then
  cat >&2 <<'EOF'
Add to /etc/hosts (needs sudo):
  127.0.0.1  gitea.lab.dev vault.lab.dev minio.lab.dev argocd-site1.lab.dev argocd-site3.lab.dev
EOF
  exit 1
fi
