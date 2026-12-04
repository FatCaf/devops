resource "vault_auth_backend" "userpass" {
  type        = "userpass"
  path        = "userpass"
  description = "Human operators, login MFA enforced"

  depends_on = [vault_audit.stdout]
}

resource "vault_identity_entity" "admin" {
  name = var.admin_username

  depends_on = [vault_audit.stdout]
}

resource "vault_identity_entity_alias" "admin" {
  name           = var.admin_username
  mount_accessor = vault_auth_backend.userpass.accessor
  canonical_id   = vault_identity_entity.admin.id
}

resource "vault_userpass_auth_backend_user" "admin" {
  mount               = vault_auth_backend.userpass.path
  username            = var.admin_username
  password_wo         = var.admin_password
  password_wo_version = 1
  token_policies      = [vault_policy.vault_admin.name]
  token_ttl           = 3600
  token_max_ttl       = 28800
}

resource "vault_identity_mfa_totp" "admin" {
  issuer                  = "devops-practice-vault"
  max_validation_attempts = 5

  depends_on = [vault_audit.stdout]
}

resource "vault_identity_mfa_login_enforcement" "userpass" {
  name                  = "userpass-totp"
  mfa_method_ids        = [vault_identity_mfa_totp.admin.method_id]
  auth_method_accessors = [vault_auth_backend.userpass.accessor]
}
