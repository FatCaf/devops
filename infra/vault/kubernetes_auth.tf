resource "vault_auth_backend" "kubernetes" {
  type = "kubernetes"
}

resource "vault_kubernetes_auth_backend_config" "this" {
  backend         = vault_auth_backend.kubernetes.path
  kubernetes_host = "https://kubernetes.default.svc:443"
}

resource "vault_kubernetes_auth_backend_role" "tasks_api" {
  backend                          = vault_auth_backend.kubernetes.path
  role_name                        = "tasks-api"
  bound_service_account_names      = ["tasks-api"]
  bound_service_account_namespaces = ["application"]
  audience                         = "vault"
  token_policies                   = [vault_policy.tasks_api.name]
  token_ttl                        = 3600
  token_max_ttl                    = 86400
}

resource "vault_kubernetes_auth_backend_role" "tasks_migrator" {
  backend                          = vault_auth_backend.kubernetes.path
  role_name                        = "tasks-migrator"
  bound_service_account_names      = ["tasks-api-migrate"]
  bound_service_account_namespaces = ["application"]
  audience                         = "vault"
  token_policies                   = [vault_policy.tasks_migrator.name]
  token_ttl                        = 600
  token_max_ttl                    = 1800
}

resource "vault_kubernetes_auth_backend_role" "vso_application" {
  backend                          = vault_auth_backend.kubernetes.path
  role_name                        = "vso-application"
  bound_service_account_names      = ["tasks-api-vso"]
  bound_service_account_namespaces = ["application"]
  audience                         = "vault"
  token_policies                   = [vault_policy.vso_application.name]
  token_ttl                        = 600
}
