#!/usr/bin/env bash
# Shared helpers. Source this.
set -euo pipefail
LAB="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
STATE="$LAB/state"
BIN="$LAB/bin"
mkdir -p "$STATE" "$BIN"

pw() { # deterministic lab password from a label
  echo "Lab-$(echo -n "argocd-failover-2026-$1" | sha256sum | cut -c1-18)-x"
}

log() { echo "[lab] $(date +%H:%M:%S) $*"; }
die() { echo "[lab] ERROR: $*" >&2; exit 1; }

ensure_net() { # create docker network if missing
  docker network inspect "$1" >/dev/null 2>&1 || docker network create "$1" >/dev/null
}

wait_tcp() { # <host> <port> <name> [timeout_s]
  local host="$1" port="$2" name="$3" t="${4:-60}" i=0
  while ! (exec 3<>"/dev/tcp/$host/$port") 2>/dev/null; do
    i=$((i + 1))
    if [ "$i" -gt "$t" ]; then log "TIMEOUT waiting for $name ($host:$port)"; return 1; fi
    sleep 1
  done
  log "$name reachable at $host:$port"
}
