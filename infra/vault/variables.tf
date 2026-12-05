variable "pg_vault_password" {
  type      = string
  default   = null
  ephemeral = true
}

variable "rabbitmq_admin_user" {
  type    = string
  default = "admin"
}

variable "rabbitmq_app_user" {
  type    = string
  default = "tasks_app"
}
