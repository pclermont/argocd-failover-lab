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
