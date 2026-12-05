#!/usr/bin/env bash
set -euo pipefail

# shellcheck source=scripts/common.sh
source "$(dirname "$0")/common.sh"

REQUIRED_TOOLS=(minikube kubectl helm jq terraform openssl python3 uv nc base64)

missing_tools=()
for tool in "${REQUIRED_TOOLS[@]}"; do
  command -v "$tool" >/dev/null 2>&1 || missing_tools+=("$tool")
done
(( ${#missing_tools[@]} == 0 )) || fail "missing CLI tools: ${missing_tools[*]} (run make host-setup)"

load_bootstrap_env

missing_keys="$(missing_bootstrap_env_keys | tr '\n' ' ')"
[[ -z "$missing_keys" ]] || fail "$BOOTSTRAP_ENV_FILE is missing values for: ${missing_keys% }"

[[ "$GITHUB_APP_ID" =~ ^[0-9]+$ ]] || fail "GITHUB_APP_ID must be numeric"
[[ "$GITHUB_APP_INSTALLATION_ID" =~ ^[0-9]+$ ]] || fail "GITHUB_APP_INSTALLATION_ID must be numeric"
[[ -r "$GITHUB_APP_PRIVATE_KEY_FILE" ]] || fail "GITHUB_APP_PRIVATE_KEY_FILE ($GITHUB_APP_PRIVATE_KEY_FILE) is not readable"
grep -q -- '-----BEGIN .*PRIVATE KEY-----' "$GITHUB_APP_PRIVATE_KEY_FILE" \
  || fail "GITHUB_APP_PRIVATE_KEY_FILE ($GITHUB_APP_PRIVATE_KEY_FILE) is not a PEM private key"
[[ "$ARGOCD_REPO_URL" =~ ^https:// ]] || fail "ARGOCD_REPO_URL must be an https:// URL"

printf 'bootstrap.env OK: %s keys set, GitHub App key readable\n' "${#BOOTSTRAP_ENV_KEYS[@]}"
