resource "vault_audit" "stdout" {
  type        = "file"
  path        = "file"
  description = "Every request and response, to stdout of vault-0"

  options = {
    file_path = "stdout"
  }
}
