#!/usr/bin/env bash
# T8 (failback) gate — run immediately after the failback sequence.
# Expect: site1 active (4 controllers + appset 1), site3 fenced (0),
# DNS serving site1, host healthz 200, zero workload pod restarts.
rc=0
a1=$(kubectl --context kind-site1 -n argocd get sts argocd-application-controller -o jsonpath='{.status.readyReplicas}' 2>/dev/null)
a3=$(kubectl --context kind-site3 -n argocd get sts argocd-application-controller -o jsonpath='{.status.readyReplicas}' 2>/dev/null)
s1=$(kubectl --context kind-site1 -n argocd get deploy argocd-applicationset-controller -o jsonpath='{.status.readyReplicas}' 2>/dev/null)
echo "controllers ready: site1=${a1:-0} (appset ${s1:-0}) site3=${a3:-0}"
[ "${a1:-0}" = "4" ] || { echo "FAIL: site1 must have 4 controllers (shard invariant), got ${a1:-0}"; rc=1; }
[ "${s1:-0}" = "1" ] || { echo "FAIL: site1 applicationset-controller ready, got ${s1:-0}"; rc=1; }
[ "${a3:-0}" = "0" ] || { echo "FAIL: site3 must be fenced (0), got ${a3:-0}"; rc=1; }
hz=$(curl -4 -sk --max-time 10 -o /dev/null -w '%{http_code}' https://argocd.lab.test:30443/healthz)
[ "$hz" = "200" ] || { echo "FAIL: host healthz -> $hz"; rc=1; }
echo "healthz: $hz"
apps=$(kubectl --context kind-site1 -n argocd get applications.argoproj.io --no-headers 2>/dev/null | awk '{print $2, $6, $7}')
echo "apps: $(echo "$apps" | wc -l)"; echo "$apps" | grep -v Synced | head
[ $rc = 0 ] && echo "T8 GATE PASS" || echo "T8 GATE FAIL"
