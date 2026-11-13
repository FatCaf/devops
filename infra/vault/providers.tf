provider "vault" {
  token_name            = "terraform-infra-vault"
  max_lease_ttl_seconds = 1200
}
