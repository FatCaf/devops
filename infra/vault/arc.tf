resource "vault_policy" "vso_arc" {
  name   = "vso-arc"
  policy = file("${path.module}/policies/vso-arc.hcl")
}

resource "vault_kubernetes_auth_backend_role" "vso_arc" {
  # backend = vault_auth_backend.kubernetes.path (once declared in 3.5)
  backend                          = "kubernetes"
  role_name                        = "vso-arc"
  bound_service_account_names      = ["arc-vso"]
  bound_service_account_namespaces = ["arc-runners"]
  audience                         = "vault"
  token_policies                   = [vault_policy.vso_arc.name]
  token_ttl                        = 600
}
