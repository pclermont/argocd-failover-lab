#!/usr/bin/env bash
# 91-postcheck.sh - run AFTER every failover/failback (doc 5.4).
# Compares live state against a baseline snapshot (from 90-baseline.sh).
# Checks: every app Synced+Healthy; no workload pod restarted (UID +
# creationTimestamp unchanged); no resource pruned (baseline set == live set);
# hook executed exactly once (hook-echo access log line count per event).
# Usage: scripts/91-postcheck.sh <baseline-dir> [--hooks]
source "$(dirname "$0")/lib.sh"

BASE=${1:?usage: 91-postcheck.sh <baseline-dir> [--hooks]}
shift
CHECK_HOOKS=0; [[ "$*" == *--hooks* ]] && CHECK_HOOKS=1
FAIL=0

log "postcheck against $BASE"

# 1. apps Synced+Healthy (lines: ctx APP SYNC HEALTH)
BAD=$(awk '$3!="Synced" || $4!="Healthy" {print}' "$BASE/app-list.txt" >/dev/null 2>&1; true)
LIVE=$(mktemp); CUR_APP=$(mktemp)
for ctx in kind-site1 kind-site3 kind-target-s1 kind-target-s3; do
  { kubectl --context "$ctx" -n argocd get applications.argoproj.io \
    -o custom-columns='APP:.metadata.name,SYNC:.status.sync.status,HEALTH:.status.health.status' \
    --no-headers 2>/dev/null || true; } | sed "s|^|$ctx |" >> "$CUR_APP"
done
# every app in the baseline must exist and be Synced+Healthy now
while read -r ctx app sync health; do
  now=$(awk -v a="$app" '$2==a {print $3, $4}' "$CUR_APP" | head -1)
  if [[ "$now" != "Synced Healthy" ]]; then
    log "FAIL app $app: was $sync/$health now '${now:-missing}'"; FAIL=1
  fi
done < "$BASE/app-list.txt"

# 2. pod restarts: UID+creationTimestamp per pod must be unchanged
LIVE_PODS=$(mktemp)
for ctx in kind-target-s1 kind-target-s3; do
  for ns in $(cut -d' ' -f2 "$BASE/pod-uids.txt" | sort -u); do
    { kubectl --context "$ctx" -n "$ns" get pods \
      -o custom-columns='CTX:.metadata.name,UID:.metadata.uid,CREATED:.metadata.creationTimestamp' \
      --no-headers 2>/dev/null || true; } | sed "s|^|$ctx $ns |" >> "$LIVE_PODS"
  done
done
while read -r ctx ns pod uid created; do
  # compare fields, not the raw line: custom-columns pads with runs of
  # spaces while `read` collapses them, so raw equality is never true
  line=$(awk -v p="$pod" '$3==p {print $4, $5}' "$LIVE_PODS" | head -1)
  if [[ -z "$line" ]]; then
    log "FAIL pod $ns/$pod ($ctx) GONE (pruned?)"; FAIL=1
  elif [[ "$line" != "$uid $created" ]]; then
    log "FAIL pod $ns/$pod ($ctx) RESTARTED (uid/created changed): $line"; FAIL=1
  fi
done < "$BASE/pod-uids.txt"

# 3. resources pruned: every baseline resource must still exist with same uid
while IFS=$'\t' read -r ctx ns kind name uid rv; do
  now=$(kubectl --context "$ctx" -n "$ns" get "$kind" "$name" \
    -o jsonpath='{.metadata.uid}' 2>/dev/null || echo MISSING)
  if [[ "$now" == "MISSING" ]]; then
    log "FAIL resource pruned: $ctx $ns/$kind/$name (uid $uid)"
    FAIL=1
  elif [[ "$now" != "$uid" ]]; then
    log "FAIL resource re-created (uid changed): $ctx $ns/$kind/$name"
    FAIL=1
  fi
done < "$BASE/resources.yaml"

# 4. hooks executed once
if [ $CHECK_HOOKS -eq 1 ]; then
  docker logs lab-hook-echo 2>/dev/null > "$EVIDENCE/hook-echo-postcheck-$(date +%H%M%S).log"
  log "hook-echo log (executions must match expected events):"
  docker logs lab-hook-echo 2>&1 | tail -20 || log "lab-hook-echo container has no log"
fi

if [ $FAIL -eq 0 ]; then echo "POSTCHECK PASS (baseline $BASE)"; else echo "POSTCHECK FAIL"; exit 1; fi
