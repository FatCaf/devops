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

path "database/*" {
  capabilities = ["create", "read", "update", "delete", "list"]
}

path "auth/kubernetes/*" {
  capabilities = ["create", "read", "update", "delete", "list"]
}

path "secret/data/ci/terraform-state" {
  capabilities = ["read"]
}

path "auth/token/create" {
  capabilities = ["update"]
}
