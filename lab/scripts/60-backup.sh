#!/usr/bin/env bash
# Reference doc 4.5: periodic `argocd admin export` backups on Site 1,
# age-encrypted, uploaded to MinIO bucket argocd-backups, 12 kept.
# Key handling (doc: "guardar chave com cuidado"): private key lives in
# lab/state/backup-age.key (mode 600) AND in Vault kv2 secret/data/laboratorio/
# backup-age; only the PUBLIC key goes into the cluster ConfigMap.
# FIXES vs doc: none of the doc's commands here are shell-ready, so the
# working flow is implemented end to end (see backup-tools/backup.sh).
source "$(dirname "$0")/lib.sh"

log "age keypair ..."
if [ ! -f "$STATE/backup-age.key" ]; then
  age-keygen -o "$STATE/backup-age.key" 2>/dev/null
  chmod 600 "$STATE/backup-age.key"
fi
AGE_PUB=$(age-keygen -y "$STATE/backup-age.key")
log "age public key: $AGE_PUB"

log "storing private key in Vault secret/data/laboratorio/backup-age ..."
curl -sf -X POST http://127.0.0.1:8200/v1/secret/data/laboratorio/backup-age \
  -H "X-Vault-Token: lab-root-token" \
  -d "$(jq -n --arg k "$(cat "$STATE/backup-age.key")" '{data:{age_private_key:$k}}')" >/dev/null

log "building lab-backup-tools image ..."
IMG=lab-backup-tools:v1
docker build -q -t "$IMG" "$LAB/backup-tools"
kind load docker-image "$IMG" --name site1

GW=$(docker network inspect argolab-internal -f '{{(index .IPAM.Config 0).Gateway}}' | cut -d/ -f1)
MINIO_PW=$(cat "$STATE/minio-password")

log "applying backup RBAC + CronJob on kind-site1 (S3 endpoint http://$GW:9000) ..."
kubectl --context kind-site1 apply -f - <<EOF
apiVersion: v1
kind: ServiceAccount
metadata: {name: backup, namespace: argocd}
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRole
metadata: {name: argocd-backup-export}
rules:
  - apiGroups: ["*"]
    resources: ["*"]
    verbs: [get, list]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRoleBinding
metadata: {name: argocd-backup-export}
roleRef: {apiGroup: rbac.authorization.k8s.io, kind: ClusterRole, name: argocd-backup-export}
subjects: [{kind: ServiceAccount, name: backup, namespace: argocd}]
---
apiVersion: v1
kind: ConfigMap
metadata: {name: backup-config, namespace: argocd}
data:
  AGE_PUBLIC_KEY: "$AGE_PUB"
  S3_ENDPOINT: "http://minio:9000"
  S3_BUCKET: "argocd-backups"
---
apiVersion: v1
kind: Secret
metadata: {name: backup-s3-creds, namespace: argocd}
stringData:
  S3_ACCESS_KEY: "minioadmin"
  S3_SECRET_KEY: "$MINIO_PW"
---
apiVersion: batch/v1
kind: CronJob
metadata: {name: argocd-backup, namespace: argocd}
spec:
  schedule: "*/5 * * * *"
  concurrencyPolicy: Forbid
  successfulJobsHistoryLimit: 2
  failedJobsHistoryLimit: 2
  jobTemplate:
    spec:
      activeDeadlineSeconds: 300
      template:
        metadata: {labels: {app: argocd-backup}}
        spec:
          serviceAccountName: backup
          restartPolicy: Never
          containers:
            - name: backup
              image: $IMG
              imagePullPolicy: IfNotPresent
              envFrom:
                - configMapRef: {name: backup-config}
                - secretRef: {name: backup-s3-creds}
              resources:
                requests: {cpu: 50m, memory: 128Mi}
                limits: {cpu: 500m, memory: 512Mi}
EOF

log "running one backup immediately to verify ..."
kubectl --context kind-site1 -n argocd delete job backup-now --ignore-not-found
kubectl --context kind-site1 -n argocd create job backup-now --from=cronjob/argocd-backup
for i in $(seq 1 36); do
  sleep 5
  LOGS=$(kubectl --context kind-site1 -n argocd logs job/backup-now 2>/dev/null || true)
  echo "$LOGS" | grep -q backup_ok && { echo "$LOGS" | tail -3; log "first backup OK"; break; }
  echo "$LOGS" | grep -q backup_failed && { echo "$LOGS"; die "backup job failed"; }
  [ "$i" = 36 ] && die "backup job did not finish; logs: $(echo "$LOGS" | tail -5)"
done

log "objects in bucket:"
docker exec minio sh -c "
  mc alias set local http://127.0.0.1:9000 minioadmin '$MINIO_PW' >/dev/null &&
  mc ls local/argocd-backups" | tail -3
