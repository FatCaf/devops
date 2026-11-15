resource "vault_policy" "vso_messaging" {
  name   = "vso-messaging"
  policy = file("${path.module}/policies/vso-messaging.hcl")
}

resource "vault_kubernetes_auth_backend_role" "vso_messaging" {
  backend                          = vault_auth_backend.kubernetes.path
  role_name                        = "vso-messaging"
  bound_service_account_names      = ["rabbitmq-vso"]
  bound_service_account_namespaces = ["messaging"]
  token_ttl                        = 3600
  token_policies                   = [vault_policy.vso_messaging.name]
  audience                         = "vault"
}
