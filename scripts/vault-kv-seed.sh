#!/usr/bin/env bash
set -euo pipefail
umask 077

# shellcheck source=scripts/common.sh
source "$(dirname "$0")/common.sh"

kv_put_from_stdin() {
  vault_pod_stdin kv put "secret/$1" - >/dev/null
  printf 'secret/%s written\n' "$1"
}

put_github_app() {
  jq -n --rawfile key "$GITHUB_APP_PRIVATE_KEY_FILE" \
    '{github_app_id: env.GITHUB_APP_ID, github_app_installation_id: env.GITHUB_APP_INSTALLATION_ID, github_app_private_key: $key}' \
    | kv_put_from_stdin arc/github-app
}

put_argocd_repo() {
  jq -n '{type: "git", url: env.ARGOCD_REPO_URL, username: env.ARGOCD_REPO_USERNAME, password: env.ARGOCD_REPO_PASSWORD}' \
    | kv_put_from_stdin argocd/repo-devops
}

put_ghcr_pull() {
  jq -n '{username: env.GHCR_USERNAME, token: env.GHCR_TOKEN}' | kv_put_from_stdin ghcr/pull
}

put_terraform_state_key() {
  local path="$1" user="$2"
  kubectl get secret rustfs-iam-users -n backup -o "jsonpath={.data.$user}" | base64 -d \
    | jq -Rn --arg user "$user" '(try input catch "") as $key | if $key == "" then error("empty key for \($user)") else {access_key_id: $user, secret_access_key: $key} end' \
    | kv_put_from_stdin "$path"
}

load_bootstrap_env
missing_keys="$(missing_bootstrap_env_keys | tr '\n' ' ')"
[[ -z "$missing_keys" ]] || fail "$BOOTSTRAP_ENV_FILE is missing values for: ${missing_keys% }"
require_vault_root
vault_pod secrets list -format=json | jq -e 'has("secret/")' >/dev/null \
  || fail "KV mount secret/ does not exist yet (make vault-terraform)"

log "Writing external secrets from $BOOTSTRAP_ENV_FILE"
put_github_app
put_argocd_repo
put_ghcr_pull

log "Writing scoped RustFS keys for CI Terraform state"
put_terraform_state_key ci/terraform-state terraform-state-rw
put_terraform_state_key ci/terraform-state-ro terraform-state-ro
