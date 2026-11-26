#!/usr/bin/env bash
set -euo pipefail

# shellcheck source=scripts/common.sh
source "$(dirname "$0")/common.sh"

EXPECTED_AUTH_MOUNTS='["kubernetes/", "userpass/", "jwt-github/"]'
EXPECTED_K8S_ROLES='["tasks-api", "tasks-migrator", "vso-application", "vso-cache", "vso-messaging", "vso-arc", "vso-argocd", "vault-snapshot"]'
EXPECTED_KV_PATHS=(redis rabbitmq rabbitmq-app arc/github-app argocd/repo-devops ghcr/pull ci/terraform-state ci/terraform-state-ro)
DATABASE_ROLES=(tasks-api tasks-migrator)

failures=0

check() {
  local description="$1"
  shift
  if "$@"; then
    printf 'OK    %s\n' "$description"
  else
    printf 'FAIL  %s\n' "$description"
    failures=$((failures + 1))
  fi
}

auth_mounts_present() {
  vault_pod auth list -format=json | jq -e --argjson want "$EXPECTED_AUTH_MOUNTS" '. as $mounts | all($want[]; $mounts | has(.))' >/dev/null
}

audit_device_enabled() {
  vault_pod audit list -format=json | jq -e 'has("file/")' >/dev/null
}

kubernetes_roles_present() {
  vault_pod list -format=json auth/kubernetes/role | jq -e --argjson want "$EXPECTED_K8S_ROLES" '($want - .) == []' >/dev/null
}

totp_enforced() {
  vault_pod read -format=json identity/mfa/login-enforcement/userpass-totp >/dev/null 2>&1
}

kv_path_present() {
  vault_pod kv metadata get -format=json "secret/$1" >/dev/null 2>&1
}

database_credentials_issuable() {
  vault_pod_sh "lease=\$(vault read -format=json database/creds/$1 | sed -n 's/^ *\"lease_id\": *\"\\([^\"]*\\)\".*/\\1/p') && [ -n \"\$lease\" ] && vault lease revoke \"\$lease\" >/dev/null" >/dev/null 2>&1
}

require_vault_root

check "auth methods kubernetes, userpass and jwt-github are enabled" auth_mounts_present
check "audit device file/ is enabled" audit_device_enabled
check "kubernetes auth roles exist" kubernetes_roles_present
check "TOTP login enforcement userpass-totp exists" totp_enforced
for path in "${EXPECTED_KV_PATHS[@]}"; do
  check "KV secret/$path exists" kv_path_present "$path"
done
for role in "${DATABASE_ROLES[@]}"; do
  check "database/creds/$role issues a credential (lease revoked right away)" database_credentials_issuable "$role"
done

(( failures == 0 )) || fail "$failures Vault configuration check(s) failed"
printf 'Vault configuration OK\n'
