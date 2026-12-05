#!/usr/bin/env bash
# 00-preflight.sh — host readiness for a FRESH clone of this lab.
# Checks are the accumulation of real failures found while rebuilding the lab;
# each prints the fix. WARN items still let the run proceed (they self-heal or
# affect only optional scenarios). `make preflight` runs this before `make up`.
source "$(dirname "$0")/lib.sh"

FAIL=0 WARN=0
ok()   { printf '  ok    %s\n' "$1"; }
warn() { printf '  WARN  %s — %s\n' "$1" "$2"; WARN=$((WARN+1)); }
bad()  { printf '  FAIL  %s — %s\n' "$1" "$2"; FAIL=$((FAIL+1)); }

need_cmd() {
  command -v "$1" >/dev/null 2>&1 && ok "$1 $( $1 --version 2>/dev/null | head -1 | awk '{print $NF}' )" \
    || bad "$1 missing" "$2"
}
have_cmd() { command -v "$1" >/dev/null 2>&1; }

log "tooling"
need_cmd docker "install Docker Engine"
need_cmd kind   "install kind — the lab is verified on v0.30.0 (evidence-v3/results.md rebuild notes)"
need_cmd kubectl "install kubectl"
need_cmd helm   "install helm"
need_cmd terraform "install Terraform (or pass TF=; provider cache must be primed for air-gapped hosts)"
need_cmd age    "install age (residue encryption: scripts 70/71, vault unseal in 50)"
need_cmd git    "install git"
need_cmd curl   "install curl"
need_cmd jq     "install jq"

# kind prints "kind version 0.30.0" — no leading v
if kind --version 2>&1 | grep -Eq 'version[[:space:]]+v?0\.30'; then
  ok "kind pinned version v0.30.x"
else
  warn "kind version differs from v0.30.0 used in all evidence runs" "node images may behave differently"
fi

log "docker daemon"
if docker info >/dev/null 2>&1; then ok "daemon reachable"; else bad "docker daemon unreachable" "start it / add user to docker group"; fi

log "root access"
# 55-labdns runs dnsmasq+systemctl on the host; 50-terraform adds container
# netns routes via `sudo ip`. Passwordless sudo keeps the run unattended.
if sudo -n true 2>/dev/null; then ok "sudo -n works"; else warn "no passwordless sudo" "DNS/route steps will prompt for a password"; fi

log "kernel limits"
# fs.inotify.max_user_instances defaults to 128 on some distros and silently
# kills kind on this lab's record (rebuild notes) — raise before creating clusters.
inst=$(sysctl -n fs.inotify.max_user_instances 2>/dev/null || echo 0)
watches=$(sysctl -n fs.inotify.max_user_watches 2>/dev/null || echo 0)
[ "$inst" -ge 4096 ] 2>/dev/null && ok "fs.inotify.max_user_instances=$inst" \
  || warn "fs.inotify.max_user_instances=$inst" "sudo sysctl -w fs.inotify.max_user_instances=8192 (persist in /etc/sysctl.d/)"
[ "$watches" -ge 262144 ] 2>/dev/null && ok "fs.inotify.max_user_watches=$watches" \
  || warn "fs.inotify.max_user_watches=$watches" "sudo sysctl -w fs.inotify.max_user_watches=524288"

log "python"
# 40-bootstrap imports bcrypt (vault k8s auth backend); it self-installs via
# pip3 when missing, so this is only a warning.
if python3 -c 'import bcrypt' >/dev/null 2>&1; then ok "python3 bcrypt"; else warn "python3 bcrypt missing" "40-bootstrap pip3-installs it at runtime (needs python3-pip)"; fi

log "secrets for unattended runs (optional)"
if [ -f "$HOME/vault.age" ] || [ -n "${VAULT_AGE_KEY:-}" ]; then
  ok "age key present for 50-terraform vault-unseal"
else
  warn "no ~/vault.age or \$VAULT_AGE_KEY" "50-terraform's plan-time vault-unseal fails until provided (see 00-hosts-check.sh output)"
fi

if [ "$FAIL" -gt 0 ]; then
  echo "preflight: $FAIL failure(s), $WARN warning(s) — fix FAILs before 'make up'" >&2
  exit 1
fi
log "preflight passed ($WARN warning(s))"
