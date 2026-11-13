variable "admin_username" {
  type = string
}

variable "admin_password" {
  type      = string
  default   = null
  ephemeral = true
}

variable "github_repository" {
  type = string
}

variable "github_repository_id" {
  type = string
}
