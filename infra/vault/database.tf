resource "vault_mount" "database" {
  path = "database"
  type = "database"

  lifecycle {
    prevent_destroy = true
  }
}

resource "vault_database_secret_backend_connection" "tasks_db" {
  backend           = vault_mount.database.path
  name              = "tasks-db"
  allowed_roles     = ["tasks-api", "tasks-migrator"]
  verify_connection = true

  postgresql {
    connection_url          = "postgresql://{{username}}:{{password}}@pg-rw.database.svc.cluster.local:5432/tasks_db?sslmode=require"
    username                = "vault"
    password_wo             = var.pg_vault_password
    password_wo_version     = 1
    password_authentication = "scram-sha-256"
  }
}

resource "vault_generic_endpoint" "tasks_db_rotate_root" {
  path           = "${vault_mount.database.path}/rotate-root/${vault_database_secret_backend_connection.tasks_db.name}"
  data_json      = jsonencode({})
  disable_read   = true
  disable_delete = true

  lifecycle {
    replace_triggered_by = [vault_database_secret_backend_connection.tasks_db]
  }
}

resource "vault_database_secret_backend_role" "tasks_api" {
  backend     = vault_mount.database.path
  name        = "tasks-api"
  db_name     = vault_database_secret_backend_connection.tasks_db.name
  default_ttl = 3600
  max_ttl     = 86400

  creation_statements = [
    "CREATE ROLE \"{{name}}\" WITH LOGIN PASSWORD '{{password}}' VALID UNTIL '{{expiration}}' IN ROLE tasks_rw INHERIT;",
  ]

  revocation_statements = [
    "SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE usename = '{{name}}';",
    "DROP ROLE IF EXISTS \"{{name}}\";",
  ]
}

resource "vault_database_secret_backend_role" "tasks_migrator" {
  backend     = vault_mount.database.path
  name        = "tasks-migrator"
  db_name     = vault_database_secret_backend_connection.tasks_db.name
  default_ttl = 600
  max_ttl     = 1800

  creation_statements = [
    "CREATE ROLE \"{{name}}\" WITH LOGIN NOINHERIT PASSWORD '{{password}}' VALID UNTIL '{{expiration}}' IN ROLE tasks_app;",
  ]

  revocation_statements = [
    "SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE usename = '{{name}}';",
    "DROP ROLE IF EXISTS \"{{name}}\";",
  ]
}
