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

resource "random_password" "rabbitmq_admin" {
  length  = 48
  upper   = false
  special = false
}

resource "random_password" "rabbitmq_erlang_cookie" {
  length  = 64
  upper   = false
  special = false
}

resource "random_password" "rabbitmq_app" {
  length  = 48
  upper   = false
  special = false
}

resource "vault_kv_secret_v2" "rabbitmq" {
  mount = vault_mount.kv.path
  name  = "rabbitmq"
  data_json = jsonencode({
    username      = var.rabbitmq_admin_user
    password      = random_password.rabbitmq_admin.result
    erlang_cookie = random_password.rabbitmq_erlang_cookie.result
  })
}

resource "vault_kv_secret_v2" "rabbitmq_app" {
  mount = vault_mount.kv.path
  name  = "rabbitmq-app"
  data_json = jsonencode({
    username = var.rabbitmq_app_user
    password = random_password.rabbitmq_app.result
  })
}
