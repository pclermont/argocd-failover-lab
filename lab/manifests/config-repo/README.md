# argocd-config-site1 (lab)

Declarative Argo CD configuration for the lab site1 instance, mirroring the
structure of the real ifclab configuration repository:

- `clusters/`  - cluster secrets (secret-type: cluster), labels drive selection
- `projects/`  - AppProject definitions (tooling-dev, tooling-prod)
- `apps.yaml`  - root Application-of-Applications
- `rbac/`      - additional RBAC resources

This lab repo uses fake tokens and lab hostnames only.
