resource "vault_policy" "tasks_api" {
  name   = "tasks-api"
  policy = file("${path.module}/policies/tasks-api.hcl")
}

resource "vault_policy" "vso_application" {
  name   = "vso-application"
  policy = file("${path.module}/policies/vso-application.hcl")
}
