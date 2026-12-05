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

resource "random_password" "redis" {
  length  = 48
  upper   = false
  special = false
}

resource "vault_kv_secret_v2" "redis" {
  mount = vault_mount.kv.path
  name  = "redis"
  data_json = jsonencode({
    password = random_password.redis.result
  })
}
