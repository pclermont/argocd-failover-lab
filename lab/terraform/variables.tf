variable "argocd_server" {
  description = "host:port of the Argo CD API (via kubectl port-forward in the lab)"
  type        = string
}

variable "argocd_token" {
  description = "API token (supplied via TF_VAR_argocd_token; never stored in files)"
  type        = string
  sensitive   = true
}

variable "argocd_namespace" {
  description = "Namespace of the Argo CD control plane"
  type        = string
  default     = "argocd"
}

variable "vault_address" {
  description = "Vault address (lab: http://172.30.0.1:8200)"
  type        = string
}

variable "vault_token" {
  description = "Vault token with read/write on the lab KV mount"
  type        = string
  sensitive   = true
}

variable "vault_kv_mount" {
  description = "KV mount holding the lab argocd-config data (mirrors prod's ifc-intactfc-devops)"
  type        = string
  default     = "ifc-lab-devops"
}

variable "vault_config_prefix" {
  description = "Path prefix inside the KV mount, mirrors the argocd-config layout"
  type        = string
  default     = "ops-tools/terraform/argocd-config/lab"
}

variable "cluster_credentials_dir" {
  description = "Directory with <name>.token and <name>.crt written by scripts/40-bootstrap.sh (VM-only material)"
  type        = string
}

variable "clusters" {
  description = "Clusters Terraform registers in ArgoCD, keyed by short name"
  type = map(object({
    name   = string
    server = string
    shard  = optional(string)
    labels = optional(map(string), {})
  }))
  default = {
    target-s1 = {
      name   = "target-s1"
      server = "https://target-s1-control-plane:6443"
      shard  = "shard-0"
      labels = { "lab/env" = "lab", "lab/site" = "site1", "lab/role" = "app" }
    }
    target-s3 = {
      name   = "target-s3"
      server = "https://target-s3-control-plane:6443"
      shard  = "shard-1"
      labels = { "lab/env" = "lab", "lab/site" = "site3", "lab/role" = "app" }
    }
  }
}
