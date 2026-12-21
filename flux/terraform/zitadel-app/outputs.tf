output "issuer" {
  description = "OIDC issuer URL."
  value       = "https://${var.zitadel_domain}"
}

output "project_id" {
  description = "Zitadel project id (audience for project-scoped tokens)."
  value       = zitadel_project.this.id
}

output "client_id" {
  description = "OIDC client id."
  value       = zitadel_application_oidc.this.client_id
  sensitive   = true
}

output "client_secret" {
  description = "OIDC client secret."
  value       = zitadel_application_oidc.this.client_secret
  sensitive   = true
}
