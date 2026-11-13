resource "vault_policy" "tasks_api" {
  name   = "tasks-api"
  policy = file("${path.module}/policies/tasks-api.hcl")
}
