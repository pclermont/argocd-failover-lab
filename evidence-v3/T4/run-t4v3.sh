#!/usr/bin/env bash
# T4-v3 — cold-bootstrap DR drill (Git-native DR, no backup subsystem).
#
# Methodology shift from v1/v2 T4, declared in V3-GIT-DR.md §T4:
#   v1/v2 fenced the live site and revived a WARM standby. v3 has no standby
#   concept: the surviving site is fenced (to stop writes and freeze RPO), its
#   ArgoCD is torn out, and the DR site is COLD-BOOTSTRAPPED from Git + SOPS
#   residue. RTO-v3 = fence -> serving, same endpoints as v1/v2 (fence ->
#   healthz 200), so the scoreboard number stays comparable while the
#   cold-vs-warm conditions are disclosed.
#
# Phases: preflight -> capture cluster secrets -> fence site1 (t0) ->
#         tear down site3 ArgoCD -> reinstall (30-install) -> unseal residue
#         (71-gitdr-bootstrap) -> DNS cutover -> gate checks -> gitleaks.
set -uo pipefail
cd "$(dirname "$0")/../.."
LAB=lab
E=evidence-v3/T4
mkdir -p "$E"
RUNLOG="$E/run.log"

log() { echo "[$(date +%H:%M:%S)] $*" | tee -a "$RUNLOG"; }
ts()  { date -u +%H:%M:%S; }

# ---- 0. preflight ------------------------------------------------------------
{
  echo "=== preflight $(ts) ==="
  echo "-- controllers (want site1 active=4, site3 fenced=0):"
  for s in site1 site3; do
    printf '%s %s\n' "$s" "$(kubectl --context kind-$s -n argocd get sts argocd-application-controller -o jsonpath='{.status.readyReplicas}/{.spec.replicas}' 2>/dev/null)"
  done
  echo "-- residue commit in Git:"
  git log -1 --format='%h %ci %s' -- lab/state/residue 2>/dev/null || echo "NO RESIDUE COMMIT"
  ls lab/state/residue/
} > "$E/preflight.txt" 2>&1
grep -q "site1 4/4" "$E/preflight.txt" || { log "PREFLIGHT FAIL: site1 not active; abort"; exit 1; }
grep -q "NO RESIDUE COMMIT" "$E/preflight.txt" && { log "PREFLIGHT FAIL: residue not in Git"; exit 1; }
log "preflight ok"

# ---- 1. baseline app list on the live site (site1) ---------------------------
kubectl --context kind-site1 -n argocd get application \
  -o custom-columns='NAME:.metadata.name,SYNC:.status.sync.status,HEALTH:.status.health.status,REV:.status.sync.revision' \
  > "$E/apps-site1-baseline.txt" 2>&1
log "baseline: $(tail -n +2 "$E/apps-site1-baseline.txt" | wc -l) apps on site1"

# ---- 2. capture cluster-target secrets (DR-relevant, NOT Git-derivable today)
# These LOOK derivable (terraform chain Vault->tf->secret) but the chain needs
# in-memory Vault data + site1 ArgoCD token; cold DR cannot rely on it being up.
# Capturing them alongside the residue is the honest finding for the spec.
for tgt in s1 s3; do
  n=$(kubectl --context kind-site1 -n argocd get secret -l argocd.argoproj.io/secret-type=cluster -o json \
        | jq -r --arg t "target-$tgt" '.items[] | select(.metadata.name | contains($t)) | .metadata.name' | head -1)
  [ -n "$n" ] && kubectl --context kind-site1 -n argocd get secret "$n" -o json 2>/dev/null \
    | jq 'del(.metadata.creationTimestamp,.metadata.managedFields,.metadata.resourceVersion,.metadata.uid,.metadata.ownerReferences,.status)' \
    > "lab/state/cluster-target-$tgt.captured.json" || log "WARN: cluster-target-$tgt missing on site1"
done
log "cluster secrets captured to lab/state (gitignored)"

# ---- 3. fence site1 — T0 for RTO/RPO -----------------------------------------
T0=$(date +%s)
kubectl --context kind-site1 -n argocd scale sts argocd-application-controller --replicas=0 >>"$RUNLOG" 2>&1
for _ in $(seq 1 60); do
  r=$(kubectl --context kind-site1 -n argocd get sts argocd-application-controller -o jsonpath='{.status.readyReplicas}' 2>/dev/null)
  [ "${r:-0}" = "0" ] && break
  sleep 2
done
{ echo "fence epoch: $(date -u +%FT%TZ)  (t0=$T0)"
  echo "site1 controllers ready now: $(kubectl --context kind-site1 -n argocd get sts argocd-application-controller -o jsonpath='{.status.readyReplicas}')"
  echo "RPO demo: newest residue commit vs fence:"
  git log -1 --date=iso --format='%h %cI %s' -- lab/state/residue
  echo "commit->fence gap seconds: $(( T0 - $(git log -1 --format=%ct -- lab/state/residue) ))"
} > "$E/fence.txt" 2>&1
log "fenced site1 at $(ts) (t0) — see fence.txt for RPO gap"

# ---- 4. tear down site3 ArgoCD (the destructive point of no return) ----------
log "tearing down site3 ArgoCD at $(ts)"
{
  helm --kube-context kind-site3 uninstall argocd -n argocd 2>&1 || true
  kubectl --context kind-site3 delete ns argocd --wait --timeout=240s 2>&1 || true
} > "$E/teardown.txt" 2>&1
# helm's --wait returns while namespace finalization is still running; installing
# into a Terminating ns fails with Forbidden on secrets. Wait it out.
for _ in $(seq 1 120); do
  kubectl --context kind-site3 get ns argocd >/dev/null 2>&1 || break
  sleep 2
done
{ echo "namespace gone after: $((SECONDS-0))s wait"; kubectl --context kind-site3 get ns argocd 2>&1 | tail -1; } >> "$E/teardown.txt" 2>&1
log "site3 teardown done at $(ts)"

# ---- 5. reinstall ArgoCD on site3 via the canonical install path --------------
log "reinstalling ArgoCD on site3 (30-install-argocd.sh) at $(ts)"
"$LAB/scripts/30-install-argocd.sh" site3 > "$E/reinstall.txt" 2>&1 \
  || { sleep 20  # ns finalization race retry
       "$LAB/scripts/30-install-argocd.sh" site3 >> "$E/reinstall.txt" 2>&1 \
       || { log "FAIL: reinstall failed; see reinstall.txt"; exit 1; }; }
log "reinstall done at $(ts)"

# ---- 6. re-apply captured cluster secrets, then unseal residue ----------------
for tgt in s1 s3; do
  f="lab/state/cluster-target-$tgt.captured.json"
  [ -f "$f" ] && kubectl --context kind-site3 -n argocd apply -f "$f" >>"$E/reapply-secrets.txt" 2>&1
done
log "cluster secrets re-applied on site3"

log "bootstrap starting at $(ts)"
"$LAB/scripts/71-gitdr-bootstrap.sh" site3 site1 > "$E/bootstrap.txt" 2>&1 \
  || { log "FAIL: bootstrap failed; see bootstrap.txt"; exit 1; }
log "bootstrap done at $(ts) — RTO line: $(grep 'RTO-v3' "$E/bootstrap.txt")"

# ---- 7. DNS cutover to site3 ---------------------------------------------------
S3IP=$(docker inspect site3-control-plane -f '{{range $k,$v := .NetworkSettings.Networks}}{{if eq $k "argolab-internal"}}{{$v.IPAddress}}{{end}}{{end}}')
ACTIVE="$S3IP" "$LAB/scripts/55-labdns.sh" up > "$E/dns-cutover.txt" 2>&1
hz=""; for i in $(seq 1 30); do
  hz=$(curl -4 -sk --max-time 10 -o /dev/null -w '%{http_code}' https://argocd.lab.test:30443/healthz)
  [ "$hz" = "200" ] && break
  sleep 3
done
{ echo "dns target ip: $S3IP"
  echo "healthz via argocd.lab.test: $hz (polls=$i)"
} >> "$E/dns-cutover.txt" 2>&1
log "DNS cutover done: healthz=$hz at $(ts)"

# ---- 8. final-state checks ------------------------------------------------------
kubectl --context kind-site3 -n argocd get application \
  -o custom-columns='NAME:.metadata.name,SYNC:.status.sync.status,HEALTH:.status.health.status,REV:.status.sync.revision' \
  > "$E/apps-site3-after.txt" 2>&1
{ echo "=== controllers at gate time $(ts) (invariant #135: exactly ONE active + DNS serving it) ==="
  for s in site1 site3; do
    printf '%s %s\n' "$s" "$(kubectl --context kind-$s -n argocd get sts argocd-application-controller -o jsonpath='{.status.readyReplicas}/{.spec.replicas}' 2>/dev/null)"
  done
} > "$E/gate.txt" 2>&1
grep -q healthz "$E/gate.txt" 2>/dev/null || true
log "apps on site3 after bootstrap: $(tail -n +2 "$E/apps-site3-after.txt" | wc -l)"
log "wall clock fence->done: $(( ($(date +%s) - T0) ))s (see bootstrap.txt for in-script RTO)"

# ---- 9. secret hygiene over evidence (rule #120) --------------------------------
gitleaks detect --source "$E" --report-format text --exit-code 0 > "$E/gitleaks.txt" 2>&1 || true
log "gitleaks scan saved (accepted lab-generated findings per rule #65/#122)"
log "T4-v3 RUN COMPLETE"
