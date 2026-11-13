resource "vault_policy" "vault_admin" {
  name   = "vault-admin"
  policy = file("${path.module}/policies/vault-admin.hcl")

  depends_on = [vault_audit.stdout]
}
