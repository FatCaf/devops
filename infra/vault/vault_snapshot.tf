resource "vault_policy" "vault_snapshot" {
  name   = "vault-snapshot"
  policy = file("${path.module}/policies/vault-snapshot.hcl")
}

resource "vault_kubernetes_auth_backend_role" "vault_snapshot" {
  backend                          = vault_auth_backend.kubernetes.path
  role_name                        = "vault-snapshot"
  bound_service_account_names      = ["vault-snapshot"]
  bound_service_account_namespaces = ["vault"]
  audience                         = "vault"
  token_policies                   = [vault_policy.vault_snapshot.name]
  token_ttl                        = 300
  token_max_ttl                    = 900
}
