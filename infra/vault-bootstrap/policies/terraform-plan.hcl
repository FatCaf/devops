path "sys/mounts" {
  capabilities = ["read"]
}

path "sys/mounts/*" {
  capabilities = ["read"]
}

path "sys/auth" {
  capabilities = ["read"]
}

path "sys/auth/*" {
  capabilities = ["read", "sudo"]
}

path "sys/policies/acl" {
  capabilities = ["list"]
}

path "sys/policies/acl/*" {
  capabilities = ["read"]
}

path "database/config/*" {
  capabilities = ["read"]
}

path "database/roles/*" {
  capabilities = ["read"]
}

path "auth/kubernetes/config" {
  capabilities = ["read"]
}

path "auth/kubernetes/role/*" {
  capabilities = ["read"]
}

path "secret/data/ci/terraform-state-ro" {
  capabilities = ["read"]
}

path "auth/token/create" {
  capabilities = ["update"]
}
