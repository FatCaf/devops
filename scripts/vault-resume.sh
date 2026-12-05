#!/usr/bin/env bash
set -euo pipefail
umask 077

NS=vault
KMS_POD=vault-kms-0
PRIMARY_POD=vault-0
TOKEN_SECRET=vault-kms-token
TOKEN_PERIOD=24h
TIMEOUT_SECONDS="${VAULT_POD_TIMEOUT:-900}"

# shellcheck source=scripts/common.sh
source "$(dirname "$0")/common.sh"

vault_status_json() {
  kubectl exec -n "$NS" "$1" -- vault status -format=json 2>/dev/null || true
}

is_unsealed() {
  vault_status_json "$1" | jq -e '.sealed == false' >/dev/null
}

wait_for_vault_api() {
  local pod="$1" waited=0
  until vault_status_json "$pod" | jq -e 'has("initialized")' >/dev/null 2>&1; do
    (( waited >= TIMEOUT_SECONDS )) && fail "Vault API in $pod did not respond after ${TIMEOUT_SECONDS}s"
    sleep 3; waited=$((waited + 3))
  done
}

wait_for_unsealed() {
  local pod="$1" waited=0
  until is_unsealed "$pod"; do
    (( waited >= TIMEOUT_SECONDS )) && fail "$pod is still sealed after ${TIMEOUT_SECONDS}s"
    sleep 3; waited=$((waited + 3))
  done
}

unseal_kms() {
  wait_for_vault_api "$KMS_POD"
  if is_unsealed "$KMS_POD"; then
    printf '%s is already unsealed\n' "$KMS_POD"
    return 0
  fi
  log "Unsealing $KMS_POD"
  # shellcheck disable=SC2016
  kms_unseal_key | kubectl exec -i -n "$NS" "$KMS_POD" -- \
    sh -c 'read -r key; vault operator unseal "$key"' >/dev/null
  is_unsealed "$KMS_POD" || fail "$KMS_POD is still sealed"
}

current_autounseal_token() {
  kubectl get secret "$TOKEN_SECRET" -n "$NS" -o jsonpath='{.data.token}' | base64 -d
}

autounseal_token_valid() {
  local token
  token="$(current_autounseal_token)"
  [[ -n "$token" ]] || return 1
  # shellcheck disable=SC2016
  { kms_root_token; printf '%s\n' "$token"; } \
    | kubectl exec -i -n "$NS" "$KMS_POD" -- \
      sh -c 'read -r VAULT_TOKEN; export VAULT_TOKEN; read -r token; vault token lookup -format=json "$token"' 2>/dev/null \
    | jq -e '.data.policies | index("autounseal")' >/dev/null
}

issue_autounseal_token() {
  kms_root_token | kubectl exec -i -n "$NS" "$KMS_POD" -- \
    sh -c "read -r VAULT_TOKEN; export VAULT_TOKEN; vault token create -orphan -policy=autounseal -period=$TOKEN_PERIOD -field=token"
}

refresh_autounseal_token() {
  local token
  log "Autounseal token is expired or missing, issuing a new one"
  token="$(issue_autounseal_token)"
  [[ -n "$token" ]] || fail "vault-kms returned an empty autounseal token"
  kubectl create secret generic "$TOKEN_SECRET" -n "$NS" \
    --from-file=token=<(printf '%s' "$token") \
    --dry-run=client -o yaml | kubectl apply -f - >/dev/null
}

restart_primary() {
  log "Restarting $PRIMARY_POD so it unseals with the current token"
  kubectl delete pod -n "$NS" "$PRIMARY_POD" --ignore-not-found --wait=false >/dev/null
  sleep 3
  wait_for_vault_api "$PRIMARY_POD"
}

kubectl get pod -n "$NS" "$KMS_POD" >/dev/null 2>&1 \
  || fail "$KMS_POD does not exist: the cluster was recreated, run make up (vault-resume is for a stopped and restarted cluster)"
unseal_kms

token_refreshed=false
if autounseal_token_valid; then
  printf 'Autounseal token is valid\n'
else
  refresh_autounseal_token
  token_refreshed=true
fi

if [[ "$token_refreshed" == true ]] || ! is_unsealed "$PRIMARY_POD"; then
  restart_primary
fi
wait_for_unsealed "$PRIMARY_POD"
printf '%s is unsealed\n' "$PRIMARY_POD"
