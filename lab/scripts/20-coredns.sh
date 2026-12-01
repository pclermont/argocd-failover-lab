#!/usr/bin/env bash
# Make lab hostnames resolvable INSIDE each kind cluster.
# Fix (vs. the lost original script): CoreDNS `hosts` plugin takes a FILE, not
# inline entries. The coredns ConfigMap is mounted whole at /etc/coredns, so we
# add a "node-hosts" key and point the Corefile at /etc/coredns/node-hosts.
source "$(dirname "$0")/lib.sh"
GW=$(docker network inspect argolab-internal --format '{{range .IPAM.Config}}{{.Gateway}}{{end}}')
[ -n "$GW" ] || { echo "FATAL: argolab-internal network missing"; exit 1; }

for c in site1 site3 target-s1 target-s3; do
  ctx="kind-$c"
  cf=$(kubectl --context "$ctx" -n kube-system get configmap coredns -o jsonpath='{.data.Corefile}')
  if echo "$cf" | grep -q '/etc/coredns/node-hosts'; then
    log "$c coredns already patched"; continue
  fi
  nh="${GW} gitea.lab.dev
${GW} vault.lab.dev
${GW} minio.lab.dev"
  new=$(printf '%s\n' "$cf" | python3 -c '
import sys
cf = sys.stdin.read()
lines = cf.splitlines(keepends=True)
out, done = [], False
for l in lines:
    s = l.strip()
    if s.startswith("hosts ") and not done:
        indent = l[:len(l)-len(l.lstrip())]
        out.append(f"{indent}hosts /etc/coredns/node-hosts\n")
        done = True
        continue
    out.append(l)
sys.stdout.write("".join(out))
')
  kubectl --context "$ctx" -n kube-system patch configmap coredns --type merge \
    -p "$(jq -n --arg cf "$new" --arg nh "$nh" '{data:{Corefile:$cf, "node-hosts":$nh}}')"
  kubectl --context "$ctx" -n kube-system rollout restart deploy/coredns >/dev/null
  log "$c coredns patched -> $GW"
done
sleep 8
kubectl --context kind-site1 -n kube-system logs -l k8s-app=kube-dns --tail=3 2>/dev/null | head -6 || true
kubectl --context kind-site1 run dnscheck --rm -i --restart=Never \
  --image=registry.k8s.io/e2e-test-images/busybox:1.37-2 --command -- \
  nslookup gitea.lab.dev 2>&1 | tail -4 || true
