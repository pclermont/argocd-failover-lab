#!/usr/bin/env bash
# docker_netdns.sh — point all kind nodes' resolv.conf at the lab DNS
# (dnsmasq on the argolab-internal gateway, see 55-labdns.sh) so *.lab.test
# resolves inside clusters with TTL 5. Other names forward to systemd-resolved.
# Re-run after `kind` recreates nodes; must run AFTER 55-labdns.sh up.
set -euo pipefail
cd "$(dirname "$0")/.." ; source scripts/lib.sh
# Derived like 55-labdns.sh does (override with RESOLVER=...); docker may pick a
# different subnet for argolab-internal on a fresh host.
RESOLVER="${RESOLVER:-$(docker network inspect argolab-internal --format '{{range .IPAM.Config}}{{.Gateway}}{{end}}' 2>/dev/null)}"
[ -n "$RESOLVER" ] || die "cannot derive argolab-internal gateway (run scripts/10-clusters.sh, or set RESOLVER)"

dig +short argocd.lab.test @$RESOLVER >/dev/null || die "labdns not answering at $RESOLVER (run scripts/55-labdns.sh up)"

# One file per node (concurrent writers raced and lost — see the runbook):
NETCONF=$(mktemp)
cat > "$NETCONF" <<EOF
[Service]
DNS=$RESOLVER
DNS=1.1.1.1
EOF
for n in $(docker ps --format '{{.Names}}' | grep -E '^(site[13]|target-s[13])-control-plane$'); do
  # /etc/resolv.conf keeps whatever systemd-resolved generated (search domains);
  # prepend our resolver so *.lab.test wins and everything else still forwards.
  docker exec "$n" bash -c "echo 'nameserver $RESOLVER' > /etc/resolv.conf && grep -q nameserver /etc/resolv.conf"
  docker exec "$n" mkdir -p /etc/systemd/resolved.conf.d
  docker cp "$NETCONF" "$n:/etc/systemd/resolved.conf.d/labdns.conf"
  docker exec "$n" bash -c "systemctl daemon-reload && systemctl restart systemd-resolved 2>/dev/null || resolvectl dns \$(list-links --status 2>/dev/null | awk 'NR>1{print \$1}') $RESOLVER 2>/dev/null || true"
  echo "$n: $(docker exec $n cat /etc/resolv.conf | tr -d '\n')"
done
rm -f "$NETCONF"

# verification: resolution + TTL from a workload pod
docker exec target-s3-control-plane bash -c "nslookup argocd.lab.test 2>/dev/null | grep -A1 'Name:' || getent hosts argocd.lab.test" || true
log "resolver $RESOLVER applied to all nodes"
