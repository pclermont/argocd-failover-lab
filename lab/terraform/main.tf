# Lab replacement for the private tooling-argocd Terraform module.
# The real module applies cluster labels/replicas to cluster secrets and owns a
# cluster-label-driven ApplicationSet. Lab equivalent: the same concerns modeled
# directly with the public argoproj-labs/argocd provider. Cluster secret labels
# are applied declaratively by scripts/40-bootstrap.sh (kubectl patch).

terraform {
  required_version = ">= 1.5"

  required_providers {
    argocd = {
      source  = "argoproj-labs/argocd"
      version = "7.18.0"
    }
    # The design pins 5.13.5, which does not exist in the registry; the newest
    # 5.x is used instead (recorded assumption).
    vault = {
      source  = "hashicorp/vault"
      version = "~> 5.14"
    }
  }

  # backend "s3" is supplied via -backend-config flags (MinIO) in 50-terraform.sh
  backend "s3" {}
}

# argocd provider v7.2.17 has an EMPTY config schema — connection settings are
# sourced from env vars: ARGOCD_SERVER / ARGOCD_AUTH_TOKEN / ARGOCD_INSECURE /
# ARGOCD_GRPC_WEB, exported by scripts/50-terraform.sh (port-forward to site1).
provider "argocd" {}

provider "vault" {
  address               = var.vault_address
  token                 = var.vault_token
  skip_child_token      = true
  max_retries           = 2
}

# ---------------------------------------------------------------------------
# Cluster registration data lives in Vault KV, mirroring the private
# argocd-config layout: mount `ifc-lab-devops`, path
# `ops-tools/terraform/argocd-config/<env>/cluster-<name>`.
# The lab writes the values from files produced by scripts/40-bootstrap.sh
# (real service-account tokens + CA data read from the kind clusters), so the
# chain Vault -> Terraform -> ArgoCD cluster secret is the real one.
# ---------------------------------------------------------------------------
resource "vault_kv_secret_v2" "cluster" {
  for_each = var.clusters

  # vault_kv_secret_v2 is KV-v2-aware; vault_generic_secret in provider 5.x
  # double-prefixes data/ on writes (lands at mount/data/data/...).
  mount = var.vault_kv_mount
  name  = "${var.vault_config_prefix}/${each.key}"

  # The KV payload is the credential material; keep it out of state output.
  # (Terraform state itself is stored in the MinIO backend, same as prod.)
  # PEM/token are stored as plain strings here; consumers base64-encode where
  # required (ca_data takes the PEM string, the provider encodes it).
  data_json = jsonencode({
    name        = each.value.name
    server      = each.value.server
    shard       = coalesce(each.value.shard, "")
    labels      = jsonencode(each.value.labels)
    bearerToken = trimspace(file("${var.cluster_credentials_dir}/${each.value.name}--kube-system.jwt"))
    caCert      = file("${var.cluster_credentials_dir}/${each.value.name}.crt")
  })
}

# Cluster secrets are created from the Vault payload. The public provider has no
# label support, so scripts/50-terraform.sh labels the secrets after apply
# (documented lab adaptation of the private module's behavior).
# Lab adaptation for argocd provider v7: argocd_cluster has a flat schema
# (name/server/shard at top level, config.tls_client_config) instead of the
# Kubernetes-metadata shape the private prod module used. Secret labels are
# applied after apply by scripts/50-terraform.sh.
resource "argocd_cluster" "cluster" {
  for_each = var.clusters

  name   = "cluster-${each.value.name}"
  server = each.value.server
  shard  = each.value.shard

  config {
    bearer_token = jsondecode(vault_kv_secret_v2.cluster[each.key].data_json)["bearerToken"]

    tls_client_config {
      ca_data     = jsondecode(vault_kv_secret_v2.cluster[each.key].data_json)["caCert"]
      server_name = "${each.value.name}-control-plane"
    }
  }

  # Keep ArgoCD pointed at the lab namespace scope.
  # Prod registers clusters with a namespace allowlist; lab mirrors the
  # construct (rule #52) and adds the lab test namespace. Without lab-demo
  # here, Argo CD 3.5 reports: namespace "lab-demo" ... is not managed.
  namespaces = ["demo", "tf-demo", "lab-demo"]

  lifecycle {
    # ArgoCD stamps labels (shard, lab/*) back onto the cluster secret.
    ignore_changes = [metadata]
  }
}

resource "argocd_project" "tf_managed" {
  metadata {
    name      = "tf-managed"
    namespace = var.argocd_namespace
  }

  spec {
    description = "Project managed by Terraform (lab)"
    source_repos = [
      "http://gitea.lab.dev:3000/platform/demo-charts.git",
    ]
    destination {
      name      = "cluster-target-s1"
      namespace = "tf-demo"
    }
    # destinations for the cluster-label ApplicationSet below
    destination {
      server    = "https://target-s1-control-plane:6443"
      namespace = "demo"
    }
    destination {
      server    = "https://target-s3-control-plane:6443"
      namespace = "demo"
    }
    role {
      name        = "reader"
      description = "read-only role created by terraform"
      policies = [
        "p, proj:tf-managed:reader, applications, get, tf-managed/*, allow",
      ]
    }
    sync_window {
      # Schema parity with the production module's window plumbing. A 24h
      # allow-window never blocks; a real window test is a separate exercise.
      kind      = "allow"
      schedule  = "0 0 * * *"
      duration  = "24h"
      # the Argo API rejects a window with no scope ("requires one of
      # application, cluster or namespace"); provider field is `applications`
      applications = ["*"]
    }
  }
}

# Cluster-label-driven ApplicationSet, mirroring the production pattern of the
# private tooling-argocd module: every cluster secret labelled lab/env=lab gets
# a copy of the demo app. Cluster secret labels are applied by 40-bootstrap.sh.
resource "argocd_application_set" "lab_demo" {
  metadata {
    name      = "lab-demo-apps"
    namespace = var.argocd_namespace
  }

  spec {
    generator {
      clusters {
        selector {
          match_labels = {
            "lab/env"                        = "lab"
            "argocd.argoproj.io/secret-type" = "cluster"
          }
        }
      }
    }

    template {
      metadata {
        # {{name}} is the cluster secret name -> cluster-target-s1-podinfo, etc.
        name = "{{name}}-podinfo"
      }

      spec {
        source {
          repo_url        = "http://gitea.lab.dev:3000/platform/demo-charts.git"
          # FIX: the lab demo-charts repo holds chart DIRECTORIES with no
          # index.yaml, so the source must be path-based; `chart =` would
          # require a packaged Helm repo (the apps 404'ed on index.yaml).
          path            = "podinfo"
          target_revision = "master"
        }

        destination {
          server    = "{{server}}"
          namespace = "demo"
        }

        project = argocd_project.tf_managed.metadata[0].name

        sync_policy {
          automated {
            prune       = true
            self_heal   = false
            allow_empty = false
          }
        }
      }
    }
  }

  depends_on = [argocd_project.tf_managed]
}

resource "argocd_application" "tf_managed_app" {
  metadata {
    name      = "tf-podinfo"
    namespace = var.argocd_namespace
    labels = {
      managed-by = "terraform"
    }
  }

  spec {
    project = argocd_project.tf_managed.metadata[0].name

    source {
      repo_url        = "http://gitea.lab.dev:3000/platform/demo-charts.git"
      target_revision = "master"
      path            = "podinfo"
      helm {
        values = yamlencode({ replicaCount = 1 })
      }
    }

    destination {
      name      = "cluster-target-s1"
      namespace = "tf-demo"
    }

    sync_policy {
      automated {
        prune       = true
        self_heal   = true
        allow_empty = false
      }
      # No CreateNamespace: the tf-managed project denies cluster-scoped
      # Namespace creates; 50-terraform.sh pre-creates tf-demo on targets.
    }
  }
}
