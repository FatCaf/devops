path "sys/mounts" {
  capabilities = ["read"]
}

path "sys/mounts/*" {
  capabilities = ["create", "read", "update", "delete", "list"]
}

path "sys/mounts/auth/userpass*" {
  capabilities = ["deny"]
}

path "sys/mounts/auth/jwt-github*" {
  capabilities = ["deny"]
}

path "sys/auth" {
  capabilities = ["read"]
}

path "sys/auth/*" {
  capabilities = ["create", "read", "update", "delete", "sudo"]
}

path "sys/auth/userpass*" {
  capabilities = ["deny"]
}

path "sys/auth/jwt-github*" {
  capabilities = ["deny"]
}

path "sys/policies/acl" {
  capabilities = ["list"]
}

path "sys/policies/acl/*" {
  capabilities = ["create", "read", "update", "delete", "list"]
}

path "sys/policies/acl/vault-admin" {
  capabilities = ["deny"]
}

path "sys/policies/acl/terraform-*" {
  capabilities = ["deny"]
}

path "sys/audit" {
  capabilities = ["read", "sudo"]
}

path "sys/audit-hash/*" {
  capabilities = ["update"]
}

path "database/*" {
  capabilities = ["create", "read", "update", "delete", "list"]
}

path "auth/kubernetes/*" {
  capabilities = ["create", "read", "update", "delete", "list"]
}

path "secret/data/ghcr/*" {
  capabilities = ["create", "update"]
}

path "secret/data/arc/*" {
  capabilities = ["create", "update"]
}

path "secret/data/ci/*" {
  capabilities = ["create", "update"]
}

path "secret/metadata/*" {
  capabilities = ["read", "list"]
}

path "auth/token/create" {
  capabilities = ["update"]
}

path "sys/leases/revoke" {
  capabilities = ["update"]
}

path "sys/leases/revoke-prefix/database/creds/*" {
  capabilities = ["update", "sudo"]
}
