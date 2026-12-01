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
  }

  # backend "s3" is supplied via -backend-config flags (MinIO) in 50-terraform.sh
  backend "s3" {}
}

provider "argocd" {
  server_addr = var.argocd_server
  auth_token  = var.argocd_token
  plain_text  = true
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
