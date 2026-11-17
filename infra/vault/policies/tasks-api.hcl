path "database/creds/tasks-api" {
  capabilities = ["read"]
}

path "secret/data/redis" {
  capabilities = ["read"]
}

path "secret/data/rabbitmq-app" {
  capabilities = ["read"]
}
