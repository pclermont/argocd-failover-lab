#!/usr/bin/env bash
# Lab CA + per-service TLS server certs. Idempotent (regenerates server certs).
# Fix vs spec §5.3: spec used argocd3.lab.dev; lab uses per-site names
# argocd-<site>.lab.dev so site1/site3 are distinguishable over HTTPS.
source "$(dirname "$0")/lib.sh"
D="$STATE/certs"
mkdir -p "$D"

if [ ! -f "$D/ca.key" ]; then
  log "creating lab CA"
  openssl req -x509 -newkey rsa:2048 -nodes -days 365 \
    -keyout "$D/ca.key" -out "$D/ca.crt" \
    -subj "/O=ArgoLab/CN=ArgoLab CA" 2>/dev/null
fi

mkcert() { # <name> <cn>
  local name="$1" cn="$2"
  openssl req -newkey rsa:2048 -nodes \
    -keyout "$D/$name.key" -out "$D/$name.csr" -subj "/O=ArgoLab/CN=$cn" 2>/dev/null
  printf "subjectAltName=DNS:%s,DNS:localhost,IP:127.0.0.1\n" "$cn" > "$D/$name.ext"
  openssl x509 -req -in "$D/$name.csr" -CA "$D/ca.crt" -CAkey "$D/ca.key" \
    -CAcreateserial -days 365 -extfile "$D/$name.ext" -out "$D/$name.crt" 2>/dev/null
  log "cert: $name -> $cn"
}

mkcert gitea   gitea.lab.dev
mkcert vault   vault.lab.dev
mkcert minio   minio.lab.dev
mkcert site1   argocd-site1.lab.dev
mkcert site3   argocd-site3.lab.dev
log "certs ready in $D"
