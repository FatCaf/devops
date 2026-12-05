#!/usr/bin/env bash
# shellcheck disable=SC2034

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PRIMARY_INIT_FILE="$ROOT_DIR/primary.vault-init.json"
KMS_INIT_FILE="$ROOT_DIR/kms.vault-init.json"
LOCAL_VAULT_DIR="$ROOT_DIR/.vault"
KEYCHAIN_ACCOUNT=devops-practice
KMS_UNSEAL_KEYCHAIN_ITEM=vault-kms-0-unseal
KMS_ROOT_KEYCHAIN_ITEM=vault-kms-0-root
PRIMARY_RECOVERY_KEYCHAIN_ITEM=vault-0-recovery
PRIMARY_ROOT_KEYCHAIN_ITEM=vault-0-root
VAULT_NOT_FOUND_MESSAGE='No value found at'
VAULT_LOOKUP_ABSENT=3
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

require_commands() {
  local tool missing=()
  for tool in "$@"; do
    command -v "$tool" >/dev/null 2>&1 || missing+=("$tool")
  done
  ((${#missing[@]} == 0)) || fail "missing required tools: ${missing[*]}"
}

argocd_pause_app() {
  local app
  for app in root "$1"; do
    kubectl patch application "$app" -n argocd --type merge -p '{"spec":{"syncPolicy":{"automated":null}}}' >/dev/null
  done
}

argocd_automated_from_git() {
  "$ROOT_DIR/scripts/pyyaml.sh" -c 'import json, sys, yaml; print(json.dumps(yaml.safe_load(open(sys.argv[1]))["spec"]["syncPolicy"]["automated"]))' "$1"
}

argocd_resume_all() {
  local app file automated
  for app in $(kubectl get applications -n argocd -o json | jq -r '.items[] | select(.spec.syncPolicy.automated == null) | .metadata.name'); do
    if [[ "$app" == root ]]; then file="$ROOT_DIR/k8s/argocd/root.yaml"; else file="$ROOT_DIR/k8s/argocd/apps/$app.yaml"; fi
    [[ -f "$file" ]] || { printf 'WARN: no git file for paused Application %s, left paused\n' "$app" >&2; continue; }
    automated="$(argocd_automated_from_git "$file")"
    kubectl patch application "$app" -n argocd --type merge -p "{\"spec\":{\"syncPolicy\":{\"automated\":$automated}}}" >/dev/null
    printf 'auto-sync restored for %s\n' "$app"
  done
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

root_token() { keychain_read "$PRIMARY_ROOT_KEYCHAIN_ITEM"; }

vault_pod_lookup() {
  local output
  if output="$(vault_pod "$@" 2>&1)"; then
    printf '%s' "$output"
    return 0
  fi
  [[ "$output" == *"$VAULT_NOT_FOUND_MESSAGE"* ]] && return "$VAULT_LOOKUP_ABSENT"
  fail "vault $1 $2 failed: ${output##*$'\n'}"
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
    || fail "cannot use the root token against vault-0 (is it unsealed and is Keychain item $PRIMARY_ROOT_KEYCHAIN_ITEM current?)"
}

pg_primary_pod() {
  kubectl get pod -n database -l cnpg.io/cluster=pg,cnpg.io/instanceRole=primary -o name
}

psql_primary() {
  kubectl exec -i -n database "$(pg_primary_pod)" -c postgres -- psql -v ON_ERROR_STOP=1 -X -q "$@"
}
