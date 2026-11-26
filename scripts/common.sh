#!/usr/bin/env bash
# shellcheck disable=SC2034

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PRIMARY_INIT_FILE="$ROOT_DIR/primary.vault-init.json"
KMS_INIT_FILE="$ROOT_DIR/kms.vault-init.json"
LOCAL_VAULT_DIR="$ROOT_DIR/.vault"
KEYCHAIN_ACCOUNT=devops-practice
KMS_UNSEAL_KEYCHAIN_ITEM=vault-kms-0-unseal
KMS_ROOT_KEYCHAIN_ITEM=vault-kms-0-root
BOOTSTRAP_ENV_FILE="${BOOTSTRAP_ENV:-$ROOT_DIR/bootstrap.env}"
BOOTSTRAP_ENV_KEYS=(
  GITHUB_APP_ID
  GITHUB_APP_INSTALLATION_ID
  GITHUB_APP_PRIVATE_KEY_FILE
  ARGOCD_REPO_URL
  ARGOCD_REPO_USERNAME
  ARGOCD_REPO_PASSWORD
  GHCR_USERNAME
  GHCR_TOKEN
)

log() { printf '\n==> %s\n' "$*"; }
fail() { printf '\nERROR: %s\n' "$*" >&2; exit 1; }

keychain_read() {
  command -v security >/dev/null || fail "the macOS security CLI is required to read $1 from Keychain"
  security find-generic-password -s "$1" -a "$KEYCHAIN_ACCOUNT" -w 2>/dev/null \
    || fail "Keychain item $1 (account $KEYCHAIN_ACCOUNT) is not in the login keychain"
}

keychain_write() {
  local item="$1" value
  value="$(cat)"
  [[ -n "$value" && "$value" != *'"'* && "$value" != *\\* ]] || fail "refusing to store an empty or unquotable value in Keychain item $item"
  printf 'add-generic-password -U -s "%s" -a "%s" -w "%s"\n' "$item" "$KEYCHAIN_ACCOUNT" "$value" | security -i >/dev/null
  [[ "$(security find-generic-password -s "$item" -a "$KEYCHAIN_ACCOUNT" -w 2>/dev/null)" == "$value" ]] || fail "Keychain item $item was not stored"
}

kms_unseal_key() { keychain_read "$KMS_UNSEAL_KEYCHAIN_ITEM"; }
kms_root_token() { keychain_read "$KMS_ROOT_KEYCHAIN_ITEM"; }

is_bootstrap_env_key() {
  local candidate="$1" key
  for key in "${BOOTSTRAP_ENV_KEYS[@]}"; do
    [[ "$key" == "$candidate" ]] && return 0
  done
  return 1
}

strip_quotes() {
  local value="$1"
  if [[ "$value" =~ ^\"(.*)\"$ || "$value" =~ ^\'(.*)\'$ ]]; then
    value="${BASH_REMATCH[1]}"
  fi
  printf '%s' "$value"
}

load_bootstrap_env() {
  local line key value line_number=0
  [[ -f "$BOOTSTRAP_ENV_FILE" ]] || fail "$BOOTSTRAP_ENV_FILE not found; copy bootstrap.env.example to bootstrap.env and fill it in"
  while IFS= read -r line || [[ -n "$line" ]]; do
    line_number=$((line_number + 1))
    [[ "$line" =~ ^[[:space:]]*$ || "$line" =~ ^[[:space:]]*\# ]] && continue
    [[ "$line" =~ ^[[:space:]]*(export[[:space:]]+)?([A-Z0-9_]+)=(.*)$ ]] \
      || fail "$BOOTSTRAP_ENV_FILE:$line_number is not KEY=VALUE"
    key="${BASH_REMATCH[2]}"
    value="$(strip_quotes "${BASH_REMATCH[3]}")"
    is_bootstrap_env_key "$key" || fail "$BOOTSTRAP_ENV_FILE:$line_number has unknown key $key"
    printf -v "$key" '%s' "$value"
    export "${key?}"
  done < "$BOOTSTRAP_ENV_FILE"
  GITHUB_APP_PRIVATE_KEY_FILE="$(resolve_path "${GITHUB_APP_PRIVATE_KEY_FILE:-}")"
  export GITHUB_APP_PRIVATE_KEY_FILE
}

resolve_path() {
  local path="$1"
  [[ -z "$path" ]] && return 0
  path="${path/#\~/$HOME}"
  [[ "$path" == /* ]] || path="$ROOT_DIR/$path"
  printf '%s' "$path"
}

missing_bootstrap_env_keys() {
  local key
  for key in "${BOOTSTRAP_ENV_KEYS[@]}"; do
    [[ -n "${!key:-}" ]] || printf '%s\n' "$key"
  done
}

root_token() {
  [[ -s "$PRIMARY_INIT_FILE" ]] || fail "$PRIMARY_INIT_FILE is missing; run make vault-bootstrap first"
  jq -er '.root_token' "$PRIMARY_INIT_FILE" 2>/dev/null || fail "$PRIMARY_INIT_FILE has no root_token"
}

vault_pod() {
  root_token | kubectl exec -i -n vault vault-0 -c vault -- \
    sh -c 'read -r VAULT_TOKEN; export VAULT_TOKEN; exec vault "$@"' vault "$@"
}

vault_pod_stdin() {
  local token
  token="$(root_token)"
  { printf '%s\n' "$token"; cat; } | kubectl exec -i -n vault vault-0 -c vault -- \
    sh -c 'read -r VAULT_TOKEN; export VAULT_TOKEN; exec vault "$@"' vault "$@"
}

vault_pod_sh() {
  local script="$1"
  root_token | kubectl exec -i -n vault vault-0 -c vault -- \
    sh -c "read -r VAULT_TOKEN; export VAULT_TOKEN; $script"
}

require_vault_root() {
  vault_pod token lookup -format=json >/dev/null 2>&1 \
    || fail "cannot use the root token against vault-0 (is it unsealed and is $PRIMARY_INIT_FILE current?)"
}

pg_primary_pod() {
  kubectl get pod -n database -l cnpg.io/cluster=pg,cnpg.io/instanceRole=primary -o name
}

psql_primary() {
  kubectl exec -i -n database "$(pg_primary_pod)" -c postgres -- psql -v ON_ERROR_STOP=1 -X -q "$@"
}
