resource "vault_policy" "vso_cache" {
  name   = "vso-cache"
  policy = file("${path.module}/policies/vso-cache.hcl")
}

resource "vault_kubernetes_auth_backend_role" "vso_cache" {
  backend                          = vault_auth_backend.kubernetes.path
  role_name                        = "vso-cache"
  bound_service_account_names      = ["redis-vso"]
  bound_service_account_namespaces = ["cache"]
  token_ttl                        = 3600
  token_policies                   = [vault_policy.vso_cache.name]
  audience                         = "vault"
}
