variable "name" {
  description = "Project and OIDC application name (<namespace>/<name> of the ZitadelClient)."
  type        = string
}

variable "org" {
  description = "Name of the Zitadel org that owns the project (the first org, auth_org, by default)."
  type        = string
  default     = "dantofa"
}

variable "redirect_uris" {
  description = "OIDC redirect URIs: https on the base domain (zitadel_domain without auth.) or a subdomain of it."
  type        = list(string)
}

variable "post_logout_redirect_uris" {
  description = "OIDC post-logout redirect URIs."
  type        = list(string)
  default     = []
}

variable "roles" {
  description = "Project roles as role key => display name. Roles are asserted in tokens when any are set."
  type        = map(string)
  default     = {}
}

variable "zitadel_domain" {
  description = "Zitadel's ExternalDomain (auth.<base_domain>): names the instance on every API call."
  type        = string
}

variable "zitadel_api_host" {
  description = "In-cluster address of the zitadel Service."
  type        = string
  default     = "zitadel.auth.svc.cluster.local"
}

variable "zitadel_api_port" {
  description = "Port of the zitadel Service (plain h2c)."
  type        = string
  default     = "8080"
}

variable "pat" {
  description = "Personal access token of an IAM_OWNER machine user (the iam-admin-pat Secret's `pat` key)."
  type        = string
  sensitive   = true
}
