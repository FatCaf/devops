#!/usr/bin/env bash
set -euo pipefail
umask 077

NS=vault
KMS_POD=vault-kms-0
PRIMARY_POD=vault-0
TIMEOUT_SECONDS="${VAULT_POD_TIMEOUT:-900}"
BACKUP_ROOT="$HOME/vault-backups"

# shellcheck source=scripts/common.sh
source "$(dirname "$0")/common.sh"

wait_for_pod_running() {
  local pod="$1" waited=0 phase
  until phase="$(kubectl get pod -n "$NS" "$pod" -o jsonpath='{.status.phase}' 2>/dev/null)" && [[ "$phase" == "Running" ]]; do
    (( waited >= TIMEOUT_SECONDS )) && fail "$pod is not Running after ${TIMEOUT_SECONDS}s (phase: ${phase:-missing})"
    sleep 3; waited=$((waited + 3))
  done
}

vault_status_json() {
  kubectl exec -n "$NS" "$1" -- vault status -format=json 2>/dev/null || true
}

wait_for_vault_api() {
  local pod="$1" waited=0
  until vault_status_json "$pod" | jq -e 'has("initialized")' >/dev/null 2>&1; do
    (( waited >= TIMEOUT_SECONDS )) && fail "Vault API in $pod did not respond after ${TIMEOUT_SECONDS}s"
    sleep 3; waited=$((waited + 3))
  done
}

is_initialized() {
  vault_status_json "$1" | jq -e '.initialized == true' >/dev/null
}

is_unsealed() {
  vault_status_json "$1" | jq -e '.sealed == false' >/dev/null
}

store_init_secrets() {
  local init_json="$1" fallback_file="$2" key_item="$3" key_value="$4" root_item="$5" root_value="$6"
  if ! ( printf '%s' "$key_value" | keychain_write "$key_item" \
      && printf '%s' "$root_value" | keychain_write "$root_item" ); then
    printf '%s\n' "$init_json" > "$fallback_file"
    fail "could not store secrets in Keychain, saved the init output to $fallback_file instead"
  fi
}

archive_previous_init_files() {
  local files=() file destination
  for file in "$KMS_INIT_FILE" "$PRIMARY_INIT_FILE"; do
    [[ -e "$file" ]] && files+=("$file")
  done
  (( ${#files[@]} > 0 )) || return 0
  destination="$BACKUP_ROOT/$(date -u +%Y%m%dT%H%M%SZ)"
  mkdir -p "$destination"
  chmod 700 "$BACKUP_ROOT" "$destination"
  mv "${files[@]}" "$destination/"
  log "Archived init files of the previous cluster to $destination"
}

log "Waiting for $KMS_POD"
wait_for_pod_running "$KMS_POD"
wait_for_vault_api "$KMS_POD"
is_initialized "$KMS_POD" && fail "$KMS_POD is already initialized, this script only bootstraps a fresh cluster"
archive_previous_init_files

log "Initializing $KMS_POD"
KMS_INIT_JSON="$(kubectl exec -n "$NS" "$KMS_POD" -- vault operator init -key-shares=1 -key-threshold=1 -format=json)"
KMS_UNSEAL_KEY="$(printf '%s' "$KMS_INIT_JSON" | jq -er '.unseal_keys_b64[0]')"
KMS_ROOT_TOKEN="$(printf '%s' "$KMS_INIT_JSON" | jq -er '.root_token')"

log "Storing vault-kms unseal key and root token in Keychain"
store_init_secrets "$KMS_INIT_JSON" "$KMS_INIT_FILE" \
  "$KMS_UNSEAL_KEYCHAIN_ITEM" "$KMS_UNSEAL_KEY" "$KMS_ROOT_KEYCHAIN_ITEM" "$KMS_ROOT_TOKEN"

log "Unsealing $KMS_POD"
# shellcheck disable=SC2016
printf '%s\n' "$KMS_UNSEAL_KEY" | kubectl exec -i -n "$NS" "$KMS_POD" -- \
  sh -c 'read -r key; vault operator unseal "$key"' >/dev/null
is_unsealed "$KMS_POD" || fail "$KMS_POD is still sealed"

log "Configuring transit engine, autounseal key and policy"
kubectl exec -i -n "$NS" "$KMS_POD" -- sh -s <<EOF
set -e
export VAULT_TOKEN='$KMS_ROOT_TOKEN'
vault secrets enable transit
vault write -f transit/keys/autounseal
printf '%s\n' 'path "transit/encrypt/autounseal" { capabilities = ["update"] }' 'path "transit/decrypt/autounseal" { capabilities = ["update"] }' | vault policy write autounseal -
EOF

log "Issuing autounseal token"
AUTOUNSEAL_TOKEN="$(kubectl exec -i -n "$NS" "$KMS_POD" -- sh -s <<EOF
export VAULT_TOKEN='$KMS_ROOT_TOKEN'
vault token create -orphan -policy=autounseal -period=24h -field=token
EOF
)"
[[ -n "$AUTOUNSEAL_TOKEN" ]] || fail "Empty autounseal token"

log "Creating Secret $NS/vault-kms-token"
kubectl create secret generic vault-kms-token -n "$NS" \
  --from-file=token=<(printf '%s' "$AUTOUNSEAL_TOKEN") \
  --dry-run=client -o yaml | kubectl apply -f - >/dev/null

log "Restarting $PRIMARY_POD so it picks up the token"
kubectl delete pod -n "$NS" "$PRIMARY_POD" --ignore-not-found --wait=false >/dev/null
sleep 3
wait_for_pod_running "$PRIMARY_POD"
wait_for_vault_api "$PRIMARY_POD"
is_initialized "$PRIMARY_POD" && fail "$PRIMARY_POD is already initialized"

log "Initializing $PRIMARY_POD"
PRIMARY_INIT_JSON="$(kubectl exec -n "$NS" "$PRIMARY_POD" -- vault operator init -recovery-shares=1 -recovery-threshold=1 -format=json)"
PRIMARY_RECOVERY_KEY="$(printf '%s' "$PRIMARY_INIT_JSON" | jq -er '.recovery_keys_b64[0]')"
PRIMARY_ROOT_TOKEN="$(printf '%s' "$PRIMARY_INIT_JSON" | jq -er '.root_token')"

log "Storing vault-0 recovery key and root token in Keychain"
store_init_secrets "$PRIMARY_INIT_JSON" "$PRIMARY_INIT_FILE" \
  "$PRIMARY_RECOVERY_KEYCHAIN_ITEM" "$PRIMARY_RECOVERY_KEY" "$PRIMARY_ROOT_KEYCHAIN_ITEM" "$PRIMARY_ROOT_TOKEN"

log "Waiting for $PRIMARY_POD to auto-unseal"
waited=0
until is_unsealed "$PRIMARY_POD"; do
  (( waited >= 60 )) && fail "$PRIMARY_POD did not auto-unseal in 60s"
  sleep 3; waited=$((waited + 3))
done

kubectl exec -n "$NS" "$PRIMARY_POD" -- vault status | grep -E 'Seal Type|Initialized|Sealed'

cat <<EOF

Done. Secrets written:
  Keychain (login), account $KEYCHAIN_ACCOUNT:
    $KMS_UNSEAL_KEYCHAIN_ITEM   vault-kms unseal key
    $KMS_ROOT_KEYCHAIN_ITEM     vault-kms root token
    $PRIMARY_RECOVERY_KEYCHAIN_ITEM     vault-0 recovery key
    $PRIMARY_ROOT_KEYCHAIN_ITEM         vault-0 root token (break-glass; vault-terraform, vault-kv-seed and tests read it)

A later bootstrap on a fresh cluster overwrites these Keychain items and moves
legacy *.vault-init.json files to $BACKUP_ROOT/<UTC timestamp>/.
EOF
