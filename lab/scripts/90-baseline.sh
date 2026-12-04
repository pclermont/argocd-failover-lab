#!/usr/bin/env bash
# 90-baseline.sh - snapshot taken BEFORE every test (doc 5.1).
#   app-list.txt           : all applications with sync/health
#   pod-uids.txt           : all workload pods (excluding Argo CD's own)
#                            with UID and creationTimestamp
#   resources.yaml         : all managed resources with uid and resourceVersion
# Usage: scripts/90-baseline.sh <evidence-name> [namespace ...]
# The snapshot dir is echoed on the last line for use in postcheck.
source "$(dirname "$0")/lib.sh"

NAME=${1:?usage: 90-baseline.sh <evidence-name>}
shift
NS_LIST=("$@")
[ ${#NS_LIST[@]} -eq 0 ] && NS_LIST=(lab-demo)

CTX_SRC=${CTX_SRC:-kind-site1}
OUT=$EVIDENCE/baseline-$NAME-$(date +%H%M%S)
mkdir -p "$OUT"

log "baseline into $OUT (context $CTX_SRC) ..."
for ctx in "$CTX_SRC" kind-target-s1 kind-target-s3; do
  kubectl --context "$ctx" -n argocd get applications.argoproj.io \
    -o custom-columns='APP:.metadata.name,SYNC:.status.sync.status,HEALTH:.status.health.status,VERSION:.status.sync.revision' \
    --no-headers 2>/dev/null | sed "s|^|$ctx |" >> "$OUT/app-list.txt" || true
done
: > "$OUT/pod-uids.txt"
for ctx in kind-target-s1 kind-target-s3; do
  for ns in "${NS_LIST[@]}"; do
    kubectl --context "$ctx" -n "$ns" get pods \
      -o custom-columns='CTX:.metadata.name,UID:.metadata.uid,CREATED:.metadata.creationTimestamp' \
      --no-headers 2>/dev/null | sed "s|^|$ctx $ns |" >> "$OUT/pod-uids.txt" || true
  done
done
: > "$OUT/resources.yaml"
for ns in "${NS_LIST[@]}"; do
  for ctx in kind-target-s1 kind-target-s3; do
    kubectl --context "$ctx" -n "$ns" get deploy,sts,ds,cm,secret,job,ingress,svc \
      -o json 2>/dev/null \
    | jq -r '.items[] | [.metadata.namespace, .kind, .metadata.name, .metadata.uid, .metadata.resourceVersion] | @tsv' \
      | sed "s|^|$ctx\t|" >> "$OUT/resources.yaml" || true
  done
done
# Argo CD app definitions themselves (for restore comparisons)
kubectl --context "$CTX_SRC" -n argocd get applications.argoproj.io,appprojects.argoproj.io,applicationsets.argoproj.io -o yaml > "$OUT/argocd-defs.yaml"
wc -l "$OUT/app-list.txt" "$OUT/pod-uids.txt" "$OUT/resources.yaml" | tail -1
echo "$OUT"
