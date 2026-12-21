# A Zitadel project for one application: its roles and an OIDC web client
# (authorization code + refresh token, client secret via HTTP Basic). Applied by
# the platform's tofu-controller from the `Terraform` object kro creates in the auth
# namespace for each ZitadelClient (flux/auth/client-api.yaml); outputs land in
# that object's writeOutputsToSecret. It lives under flux/ because `dctl local
# cluster push` publishes only that tree; the kustomize roots never reference it.
#
# The runner talks to Zitadel in-cluster (plain h2c on the zitadel Service), not
# through the public ingress, and names the instance with the same headers the
# chart's login UI sends: Zitadel resolves the instance from them, so the
# internal hostname never has to be an instance domain. A PAT, not a JWT key, for
# the same reason: a JWT profile's audience would be derived from the internal
# address and rejected.
terraform {
  required_version = ">= 1.6"
  required_providers {
    zitadel = {
      source  = "zitadel/zitadel"
      version = "3.8.8"
    }
  }
}

provider "zitadel" {
  domain   = var.zitadel_api_host
  port     = var.zitadel_api_port
  insecure = true
  # The setup job writes the PAT with a trailing newline, invalid in a header.
  access_token = trimspace(var.pat)
  transport_headers = {
    "x-zitadel-instance-host" = var.zitadel_domain
    "x-zitadel-public-host"   = var.zitadel_domain
  }
}

data "zitadel_orgs" "this" {
  name        = var.org
  name_method = "TEXT_QUERY_METHOD_EQUALS"
}

locals {
  # Exactly one org must match: zero means a wrong name, several an ambiguous one.
  org_id = one(data.zitadel_orgs.this.ids)
  # Redirects may only go to this cluster's apps: https on the base domain Zitadel
  # itself is served under (auth.<base_domain>), or a subdomain of it. The URIs come
  # from tenants, so this is what stops a client sending codes elsewhere.
  base_domain   = trimprefix(var.zitadel_domain, "auth.")
  redirect_re   = "^https://([a-z0-9]([a-z0-9-]*[a-z0-9])?\\.)*${replace(local.base_domain, ".", "\\.")}(:[0-9]+)?(/[^#]*)?$"
  all_redirects = concat(var.redirect_uris, var.post_logout_redirect_uris)
  bad_redirects = [for u in local.all_redirects : u if !can(regex(local.redirect_re, u))]
}

resource "zitadel_project" "this" {
  org_id                 = local.org_id
  name                   = var.name
  project_role_assertion = length(var.roles) > 0
}

resource "zitadel_project_role" "this" {
  for_each     = var.roles
  org_id       = local.org_id
  project_id   = zitadel_project.this.id
  role_key     = each.key
  display_name = each.value
}

resource "zitadel_application_oidc" "this" {
  org_id                    = local.org_id
  project_id                = zitadel_project.this.id
  name                      = var.name
  redirect_uris             = var.redirect_uris
  post_logout_redirect_uris = var.post_logout_redirect_uris
  response_types            = ["OIDC_RESPONSE_TYPE_CODE"]
  grant_types               = ["OIDC_GRANT_TYPE_AUTHORIZATION_CODE", "OIDC_GRANT_TYPE_REFRESH_TOKEN"]
  app_type                  = "OIDC_APP_TYPE_WEB"
  auth_method_type          = "OIDC_AUTH_METHOD_TYPE_BASIC"
  access_token_type         = "OIDC_TOKEN_TYPE_JWT"
  id_token_role_assertion   = length(var.roles) > 0

  lifecycle {
    precondition {
      condition     = length(local.bad_redirects) == 0
      error_message = "Redirect URIs must be https on ${local.base_domain} or a subdomain of it; not allowed: ${join(", ", local.bad_redirects)}."
    }
  }
}
