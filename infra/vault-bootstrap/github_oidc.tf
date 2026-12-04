locals {
  github_issuer   = "https://token.actions.githubusercontent.com"
  vault_workflow  = "${var.github_repository}/.github/workflows/vault-terraform.yml"
  github_owner_id = "124441574"
  github_metadata = {
    actor        = "actor"
    run_id       = "run_id"
    sha          = "sha"
    workflow_ref = "workflow_ref"
  }
}

resource "vault_jwt_auth_backend" "github" {
  path               = "jwt-github"
  type               = "jwt"
  description        = "GitHub Actions OIDC for ${var.github_repository}"
  oidc_discovery_url = local.github_issuer
  bound_issuer       = local.github_issuer

  depends_on = [vault_audit.stdout]
}

resource "vault_policy" "terraform_plan" {
  name   = "terraform-plan"
  policy = file("${path.module}/policies/terraform-plan.hcl")

  depends_on = [vault_audit.stdout]
}

resource "vault_policy" "terraform_apply" {
  name   = "terraform-apply"
  policy = file("${path.module}/policies/terraform-apply.hcl")

  depends_on = [vault_audit.stdout]
}

resource "vault_jwt_auth_backend_role" "terraform_plan" {
  backend           = vault_jwt_auth_backend.github.path
  role_name         = "terraform-plan"
  role_type         = "jwt"
  bound_audiences   = ["vault"]
  bound_subject     = "repo:FatCaf@${local.github_owner_id}/devops@${var.github_repository_id}:pull_request"
  bound_claims_type = "glob"
  bound_claims = {
    repository_id = var.github_repository_id
    event_name    = "pull_request"
    workflow_ref  = "${local.vault_workflow}@refs/pull/*/merge"
  }
  user_claim     = "sub"
  claim_mappings = local.github_metadata
  token_policies = [vault_policy.terraform_plan.name]
  token_ttl      = 1200
  token_max_ttl  = 1200
}

resource "vault_jwt_auth_backend_role" "terraform_apply" {
  backend           = vault_jwt_auth_backend.github.path
  role_name         = "terraform-apply"
  role_type         = "jwt"
  bound_audiences   = ["vault"]
  bound_subject     = "repo:FatCaf@${local.github_owner_id}/devops@${var.github_repository_id}:ref:refs/heads/main"
  bound_claims_type = "string"
  bound_claims = {
    repository_id = var.github_repository_id
    event_name    = "push"
    ref           = "refs/heads/main"
    workflow_ref  = "${local.vault_workflow}@refs/heads/main"
  }
  user_claim     = "sub"
  claim_mappings = local.github_metadata
  token_policies = [vault_policy.terraform_apply.name]
  token_ttl      = 1200
  token_max_ttl  = 1200
}
