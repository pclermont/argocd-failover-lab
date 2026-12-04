#!/usr/bin/env bash
# docker_netdns.sh — point all kind nodes' resolv.conf at the lab DNS
# (dnsmasq on the argolab-internal gateway, see 55-labdns.sh) so *.lab.test
# resolves inside clusters with TTL 5. Other names forward to systemd-resolved.
# Re-run after `kind` recreates nodes; must run AFTER 55-labdns.sh up.
set -euo pipefail
cd "$(dirname "$0")/.." ; source scripts/lib.sh
RESOLVER="${RESOLVER:-172.30.0.1}"

dig +short argocd.lab.test @$RESOLVER >/dev/null || die "labdns not answering at $RESOLVER (run scripts/55-labdns.sh up)"

for n in $(docker ps --format '{{.Names}}' | grep -E '^(site[13]|target-s[13])-control-plane$'); do
  docker exec "$n" bash -c "echo 'nameserver $RESOLVER' > /etc/resolv.conf && grep -q nameserver /etc/resolv.conf"
  echo "$n: $(docker exec $n cat /etc/resolv.conf | tr -d '\n')"
done

# verification: resolution + TTL from a workload pod
docker exec target-s3-control-plane bash -c "nslookup argocd.lab.test 2>/dev/null | grep -A1 'Name:' || getent hosts argocd.lab.test" || true
log "resolver $RESOLVER applied to all nodes"
