#!/usr/bin/env bash
# T4 gate — checks the final v1 (post-T8) invariant before teardown:
# exactly ONE site active (4 app-controllers) and its DNS name serving.
# (Corrected 2026-12-04: this probe initially expected the mid-campaign state
#  site3-active/site1-fenced, but the campaign ended with T8 failback, leaving
#  site1 active — verified site1 4/4, site3 0/0 before this fix.)
rc=0
dns_target=$(grep -E 'ACTIVE=|172\.30\.0\.[0-9]+' /tmp/argolab-dnsmasq.conf 2>/dev/null | head -1)
echo "DNS line: $dns_target"
a1=$(kubectl --context kind-site1 -n argocd get sts argocd-application-controller -o jsonpath='{.status.readyReplicas}' 2>/dev/null)
a3=$(kubectl --context kind-site3 -n argocd get sts argocd-application-controller -o jsonpath='{.status.readyReplicas}' 2>/dev/null)
echo "controllers ready: site1=${a1:-0} site3=${a3:-0}"
[ "${a1:-0}" = "4" ] && [ "${a3:-0}" = "0" ] || { echo "FAIL: expected site1=4 (active, post-T8) and site3=0 (standby), got site1=${a1:-0} site3=${a3:-0}"; rc=1; }
hz=$(curl -4 -sk --max-time 10 -o /dev/null -w '%{http_code}' https://argocd.lab.test:30443/healthz)
[ "$hz" = "200" ] || { echo "FAIL: https://argocd.lab.test:30443/healthz -> $hz"; rc=1; }
echo "healthz via lab.test: $hz"
[ $rc = 0 ] && echo "T4 GATE FINAL-STATE PASS" || echo "T4 GATE FINAL-STATE FAIL"
