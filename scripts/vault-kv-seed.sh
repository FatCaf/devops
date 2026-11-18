#!/usr/bin/env bash
set -euo pipefail
umask 077

# shellcheck source=scripts/common.sh
source "$(dirname "$0")/common.sh"

RABBITMQ_ADMIN_USER="admin"
RABBITMQ_APP_USER="tasks_app"

kv_exists() {
  local output
  if output="$(vault_pod kv metadata get -format=json "secret/$1" 2>&1)"; then
    return 0
  fi
  if printf '%s' "$output" | grep -q 'No value found'; then
    return 1
  fi
  fail "could not check secret/$1 in Vault, refusing to regenerate it"
}

kv_put_from_stdin() {
  vault_pod_stdin kv put "secret/$1" - >/dev/null
  printf 'secret/%s written\n' "$1"
}

seed_generated() {
  local path="$1" generator="$2"
  if kv_exists "$path"; then
    printf 'secret/%s already exists, keeping it\n' "$path"
    return 0
  fi
  "$generator" | kv_put_from_stdin "$path"
}

random_hex() { openssl rand -hex "$1"; }

generate_redis() {
  random_hex 24 | jq -Rn '{password: input}'
}

generate_rabbitmq() {
  { random_hex 24; random_hex 32; } \
    | jq -Rn --arg username "$RABBITMQ_ADMIN_USER" '{username: $username, password: input, erlang_cookie: input}'
}

generate_rabbitmq_app() {
  random_hex 24 | jq -Rn --arg username "$RABBITMQ_APP_USER" '{username: $username, password: input}'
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

log "Seeding generated secrets (only when absent)"
seed_generated redis generate_redis
seed_generated rabbitmq generate_rabbitmq
seed_generated rabbitmq-app generate_rabbitmq_app

log "Writing external secrets from $BOOTSTRAP_ENV_FILE"
put_github_app
put_argocd_repo
put_ghcr_pull

log "Writing scoped RustFS keys for CI Terraform state"
put_terraform_state_key ci/terraform-state terraform-state-rw
put_terraform_state_key ci/terraform-state-ro terraform-state-ro
