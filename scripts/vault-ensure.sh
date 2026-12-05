#!/usr/bin/env bash
set -euo pipefail

NS=vault
KMS_POD=vault-kms-0
PRIMARY_POD=vault-0
TIMEOUT_SECONDS="${VAULT_POD_TIMEOUT:-900}"
POLL_SECONDS=5

# shellcheck source=scripts/common.sh
source "$(dirname "$0")/common.sh"

vault_status_json() {
  kubectl exec -n "$NS" "$1" -c vault -- vault status -format=json 2>/dev/null || true
}

status_matches() {
  jq -e "$2" <<<"$1" >/dev/null 2>&1
}

wait_for_kms_api() {
  local waited=0
  log "Waiting up to ${TIMEOUT_SECONDS}s for ArgoCD to start $KMS_POD and for its Vault API to answer"
  until status_matches "$(vault_status_json "$KMS_POD")" 'has("initialized")'; do
    ((waited >= TIMEOUT_SECONDS)) && fail "$KMS_POD Vault API did not answer after ${TIMEOUT_SECONDS}s (make argocd-status)"
    sleep "$POLL_SECONDS"
    waited=$((waited + POLL_SECONDS))
  done
}

main() {
  local primary kms
  wait_for_kms_api
  primary="$(vault_status_json "$PRIMARY_POD")"
  kms="$(vault_status_json "$KMS_POD")"
  if status_matches "$primary" '.initialized and (.sealed | not)'; then
    printf '%s is initialised and unsealed, skipping bootstrap\n' "$PRIMARY_POD"
  elif status_matches "$primary" '.initialized' || status_matches "$kms" '.initialized'; then
    printf 'Vault is initialised but sealed, running vault-resume\n'
    exec "$ROOT_DIR/scripts/vault-resume.sh"
  else
    exec "$ROOT_DIR/scripts/vault-bootstrap.sh"
  fi
}

main "$@"
