resource "vault_policy" "vso_argocd" {
  name   = "vso-argocd"
  policy = file("${path.module}/policies/vso-argocd.hcl")
}

resource "vault_kubernetes_auth_backend_role" "vso_argocd" {
  backend                          = vault_auth_backend.kubernetes.path
  role_name                        = "vso-argocd"
  bound_service_account_names      = ["argocd-vso"]
  bound_service_account_namespaces = ["argocd"]
  audience                         = "vault"
  token_policies                   = [vault_policy.vso_argocd.name]
  token_ttl                        = 600
}
