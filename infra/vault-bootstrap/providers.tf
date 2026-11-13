provider "vault" {
  token_name            = "terraform-vault-bootstrap"
  max_lease_ttl_seconds = 1200
}
