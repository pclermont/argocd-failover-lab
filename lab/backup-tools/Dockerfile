# lab-backup-tools: Argo CD backup sidecar per reference doc 4.5
# (argocd admin export -> age encryption -> S3 upload).
# NOTE the doc omits which image this is: assembled here from
# quay.io/argoproj/argocd:v3.5.7 (provides /usr/local/bin/argocd, same
# version as the control plane) plus mc and age binaries fetched from their
# official GitHub releases (versions pinned in .build-versions).
ARG ARGOCD_IMAGE=quay.io/argoproj/argocd:v3.5.7
FROM ${ARGOCD_IMAGE}

COPY mc /usr/local/bin/mc
COPY age /usr/local/bin/age
COPY backup.sh /usr/local/bin/backup.sh
USER 0
RUN chmod 0755 /usr/local/bin/mc /usr/local/bin/age /usr/local/bin/backup.sh
USER 1000
ENTRYPOINT ["/usr/local/bin/backup.sh"]
