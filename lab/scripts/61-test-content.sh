#!/usr/bin/env bash
# Reference doc 4.4 test content. FIXES vs doc:
#  - doc uses nginx:latest / busybox from Docker Hub; Docker Hub is blocked
#    in this environment -> quay.io/prometheus/busybox:latest everywhere.
#  - doc's hook runs `kubectl exec curl` inside the hook Job pod; that pod
#    would be busybox (no kubectl) -> the hook Job itself wgets the endpoint.
#  - doc places the hook endpoint container on "192.168.254.x" (a network
#    that does not exist in this lab) -> lab-hook-echo joins argolab-internal
#    at 172.30.0.24:8080, reachable from kind pods via the docker bridge.
#  - repo name per the ApplicationSet repoURL is platform/lab-delivery.
#  - MAJOR (breaks doc T9 assumption): the applications.argoproj.io CRD of
#    Argo CD 3.5.7 has NO preserveResourcesOnDeletion field at all (CRD schema
#    checked: spec keys destination...syncPolicy; syncPolicy=
#    automated{allowEmpty,enabled,prune,selfHeal} managedNamespaceMetadata
#    retry syncOptions). The field exists ONLY on the ApplicationSet CRD at
#    spec.syncPolicy.preserveResourcesOnDeletion (set-level). Doc 4.4 wording
#    (spec.template.syncPolicy.automated.preserveResourcesOnDeletion) validates
#    on neither CRD. appset-labels uses the set-level field; the missing
#    Application-level field is a prod-relevant finding for T9/results.md.
source "$(dirname "$0")/lib.sh"
PW=$(cat "$STATE/gitea-admin.password")
API=http://localhost:3000/api/v1
REPO=platform/lab-delivery

log "hook-echo endpoint container ..."
if ! docker ps --format '{{.Names}}' | grep -q '^lab-hook-echo$'; then
  docker run -d --name lab-hook-echo --restart unless-stopped \
    --network argolab-internal --ip 172.30.0.24 \
    quay.io/prometheus/busybox:latest \
    sh -c 'exec httpd -v -f -p 80 -h /tmp/www 2>&1'
fi

# helper: create/update a file in the lab Gitea repo
put_file() {
  local path="$1" content="$2"
  local b64; b64=$(printf '%s' "$content" | base64 -w0)
  local sha=""
  sha=$(curl -s -u "gitea-admin:$PW" "$API/repos/$REPO/contents/$path" | jq -r '.sha // empty') || true
  if [ -n "$sha" ]; then
    curl -sf -H "Content-Type: application/json" -u "gitea-admin:$PW" -X PUT "$API/repos/$REPO/contents/$path" \
      -d "$(jq -n --arg c "$b64" --arg s "$sha" --arg m "upd $path" '{content:$c,sha:$s,message:$m}')" >/dev/null
  else
    curl -sf -H "Content-Type: application/json" -u "gitea-admin:$PW" -X POST "$API/repos/$REPO/contents/$path" \
      -d "$(jq -n --arg c "$b64" --arg m "add $path" '{content:$c,message:$m}')" >/dev/null
  fi
}

log "ensuring repo $REPO ..."
curl -sf -u "gitea-admin:$PW" "$API/repos/$REPO" >/dev/null || \
  curl -sf -H "Content-Type: application/json" -u "gitea-admin:$PW" -X POST "$API/orgs/platform/repos" \
    -d "$(jq -n --arg n lab-delivery '{name:$n,auto_init:true,default_branch:"master"}')" >/dev/null

log "pushing manifests ..."
put_file README.md "Test content for DEVSECOPS-12141 failover lab."
put_file namespaces/lab-demo.yaml "apiVersion: v1
kind: Namespace
metadata:
  name: lab-demo
  labels: {istio-injection: disabled}
"
put_file apps/lab-base.yaml "apiVersion: apps/v1
kind: Deployment
metadata:
  name: lab-echo
  namespace: lab-demo
  labels: {app: lab-echo, lab-app: \"true\"}
spec:
  replicas: 3
  selector: {matchLabels: {app: lab-echo}}
  template:
    metadata: {labels: {app: lab-echo, lab-app: \"true\"}}
    spec:
      containers:
        - name: busy
          image: quay.io/prometheus/busybox:latest
          command: [\"httpd\", \"-v\", \"-f\", \"-p\", \"80\", \"-h\", \"/tmp/www\"]
---
apiVersion: v1
kind: Service
metadata: {name: lab-echo, namespace: lab-demo, labels: {app: lab-echo}}
spec:
  selector: {app: lab-echo}
  ports: [{port: 80, targetPort: 80}]
"
put_file apps-manual/lab-manual.yaml "apiVersion: apps/v1
kind: Deployment
metadata:
  name: lab-manual
  namespace: lab-demo
  labels: {app: lab-manual}
spec:
  replicas: 2
  selector: {matchLabels: {app: lab-manual}}
  template:
    metadata: {labels: {app: lab-manual}}
    spec:
      containers:
        - name: busy
          image: quay.io/prometheus/busybox:latest
          command: [\"sh\", \"-c\", \"while true; do sleep 3600; done\"]
"
put_file apps-unsafe/lab-unsafe.yaml "apiVersion: apps/v1
kind: Deployment
metadata:
  name: lab-unsafe
  namespace: lab-demo
  labels: {app: lab-unsafe}
spec:
  replicas: 2
  selector: {matchLabels: {app: lab-unsafe}}
  template:
    metadata: {labels: {app: lab-unsafe}}
    spec:
      containers:
        - name: busy
          image: quay.io/prometheus/busybox:latest
          command: [\"sh\", \"-c\", \"while true; do sleep 3600; done\"]
"
put_file apps-hook/lab-hook.yaml "apiVersion: batch/v1
kind: Job
metadata:
  name: lab-hook-postsync
  namespace: lab-demo
  labels: {app: lab-hook}
  annotations:
    argocd.argoproj.io/hook: PostSync
spec:
  backoffLimit: 2
  ttlSecondsAfterFinished: 3600
  template:
    spec:
      restartPolicy: Never
      containers:
        - name: ping
          image: quay.io/prometheus/busybox:latest
          command: [\"sh\", \"-c\", \"wget -qO- --timeout=10 http://lab-echo.lab-demo.svc/postsync && echo hooked\"]
"

log "labelling cluster secrets lab=true for the cluster generator (fix: lab
label lives in Vault cluster_labels for prod; in the lab the Secret metadata is
under ignore_changes, so we label directly and it survives Terraform) ..."
kubectl --context kind-site1 -n argocd label secret \
  -l argocd.argoproj.io/secret-type=cluster lab=true --overwrite

log "pre-creating namespaces on targets (project denies Namespace creates; demo owns the podinfo demo apps, lab-demo the lab workloads) ..."
for ctx in kind-target-s1 kind-target-s3; do
  for n in lab-demo demo; do
  kubectl --context "$ctx" apply -f - <<EOF
apiVersion: v1
kind: Namespace
metadata:
  name: ${n}
  labels: {istio-injection: disabled}
EOF
  done
done

log "test Applications + ApplicationSets on kind-site1 ..."
kubectl --context kind-site1 apply -f - <<EOF
apiVersion: argoproj.io/v1alpha1
kind: ApplicationSet
metadata: {name: appset-labels, namespace: argocd}
spec:
  goTemplate: true
  goTemplateOptions: ["missingkey=error"]
  syncPolicy:
    preserveResourcesOnDeletion: true
  generators:
    - clusters: {selector: {matchLabels: {lab: "true"}}}
  template:
    metadata: {name: 'labset-labels-{{.name}}'}
    spec:
      project: default
      source:
        repoURL: http://gitea.lab.dev:3000/platform/lab-delivery.git
        targetRevision: master
        path: apps
      destination: {server: '{{.server}}', namespace: lab-demo}
      syncPolicy:
        automated: {prune: true, selfHeal: true}
        syncOptions: [CreateNamespace=true]
---
apiVersion: argoproj.io/v1alpha1
kind: ApplicationSet
metadata: {name: appset-unsafe, namespace: argocd}
spec:
  goTemplate: true
  goTemplateOptions: ["missingkey=error"]
  generators:
    - clusters: {selector: {matchLabels: {lab: "true"}}}
  template:
    metadata: {name: 'labset-unsafe-{{.name}}'}
    spec:
      project: default
      source:
        repoURL: http://gitea.lab.dev:3000/platform/lab-delivery.git
        targetRevision: master
        path: apps-unsafe
      destination: {server: '{{.server}}', namespace: lab-demo}
      syncPolicy:
        automated: {prune: true, selfHeal: true}
        syncOptions: [CreateNamespace=true]
---
apiVersion: argoproj.io/v1alpha1
kind: Application
metadata: {name: app-manual, namespace: argocd}
spec:
  project: default
  source:
    repoURL: http://gitea.lab.dev:3000/platform/lab-delivery.git
    targetRevision: master
    path: apps-manual
  destination: {name: cluster-target-s1, namespace: lab-demo}
  syncPolicy:
    automated: {prune: true, selfHeal: true}
---
apiVersion: argoproj.io/v1alpha1
kind: Application
metadata: {name: app-hook, namespace: argocd}
spec:
  project: default
  source:
    repoURL: http://gitea.lab.dev:3000/platform/lab-delivery.git
    targetRevision: master
    path: apps-hook
  destination: {name: cluster-target-s1, namespace: lab-demo}
  syncPolicy:
    automated: {prune: true, selfHeal: true}
EOF

log "waiting for apps ..."
for i in $(seq 1 30); do
  sleep 10
  NS=$(kubectl --context kind-site1 -n argocd get apps,appset -o name 2>/dev/null | wc -l)
  RUN=$(kubectl --context kind-target-s1 -n lab-demo get pods --no-headers 2>/dev/null | grep -c Running || true)
  log "appdefs=$NS target-s1-running=$RUN"
  [ "$RUN" -ge 3 ] && break
done
kubectl --context kind-site1 -n argocd get applications -o wide | grep -E 'NAME|labset|lab|tf-' || true
