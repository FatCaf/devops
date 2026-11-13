output "totp_method_id" {
  value = vault_identity_mfa_totp.admin.method_id
}

output "admin_entity_id" {
  value = vault_identity_entity.admin.id
}
