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

provider "argocd" {
  server_addr = var.argocd_server
  auth_token  = var.argocd_token
  plain_text  = true
}

provider "vault" {
  address               = var.vault_address
  token                 = var.vault_token
  skip_child_token      = true
  tls_skip_verify       = true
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
resource "vault_generic_secret" "cluster" {
  for_each = var.clusters

  # KV v2 requires the data/ prefix in the API path.
  path = "${var.vault_kv_mount}/data/${var.vault_config_prefix}/${each.key}"

  # The KV payload is the credential material; keep it out of state output.
  # (Terraform state itself is stored in the MinIO backend, same as prod.)
  # PEM/token are stored as plain strings here; consumers base64-encode where
  # required (ca_data takes the PEM string, the provider encodes it).
  write_data = {
    name        = each.value.name
    server      = each.value.server
    shard       = coalesce(each.value.shard, "")
    labels      = jsonencode(each.value.labels)
    bearerToken = file("${var.cluster_credentials_dir}/${each.value.name}.token")
    caCert      = file("${var.cluster_credentials_dir}/${each.value.name}.crt")
  }
}

# Cluster secrets are created from the Vault payload. The public provider has no
# label support, so scripts/50-terraform.sh labels the secrets after apply
# (documented lab adaptation of the private module's behavior).
resource "argocd_cluster" "cluster" {
  for_each = var.clusters

  metadata {
    name      = "cluster-${each.value.name}"
    namespace = var.argocd_namespace
  }

  server = each.value.server
  shard  = each.value.shard

  config {
    bearer_token = vault_generic_secret.cluster[each.key].data["bearerToken"]

    tls_server_config {
      ca_data     = vault_generic_secret.cluster[each.key].data["caCert"]
      server_name = "${each.value.name}-control-plane"
    }
  }

  # Keep ArgoCD pointed at the lab namespace scope.
  namespaces = ["demo", "tf-demo"]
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
      name      = "target-s1"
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
      kind     = "allow"
      schedule = "0 7 * * *"
      duration = "12h"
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
          chart           = "podinfo"
          target_revision = "master"
        }

        destination {
          server    = "{{server}}"
          namespace = "demo"
        }

        project = argocd_project.tf_managed.metadata[0].name
      }
    }

    sync_policy {
      automated {
        prune       = true
        self_heal   = false
        allow_empty = false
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
      path            = "charts/podinfo"
      helm {
        values = yamlencode({ replicaCount = 1 })
      }
    }

    destination {
      name      = "target-s1"
      namespace = "tf-demo"
    }

    sync_policy {
      automated {
        prune       = true
        self_heal   = true
        allow_empty = false
      }
      sync_option = ["CreateNamespace=true"]
    }
  }
}
