#!/usr/bin/env bash
set -euo pipefail
umask 077

# shellcheck source=scripts/common.sh
source "$(dirname "$0")/common.sh"

MODULE="${1:-}"
TUNNELS="$ROOT_DIR/scripts/with-vault-tunnels.sh"
ADMIN_PASSWORD_FILE="$LOCAL_VAULT_DIR/admin-password"
TOTP_QR_FILE="$LOCAL_VAULT_DIR/admin-totp.png"
TOTP_URL_FILE="$LOCAL_VAULT_DIR/admin-totp.url"
STATE_USER=terraform-state-rw

usage() { fail "usage: $0 infra/vault-bootstrap|infra/vault"; }

scram_verifier() {
  python3 -I - <<'PY'
import base64, hashlib, hmac, os
password = os.environ["SCRAM_PASSWORD"].encode()
salt = os.urandom(16)
iterations = 4096
salted = hashlib.pbkdf2_hmac("sha256", password, salt, iterations)
client_key = hmac.new(salted, b"Client Key", "sha256").digest()
stored_key = hashlib.sha256(client_key).digest()
server_key = hmac.new(salted, b"Server Key", "sha256").digest()
encode = lambda raw: base64.b64encode(raw).decode()
print(f"SCRAM-SHA-256${iterations}:{encode(salt)}${encode(stored_key)}:{encode(server_key)}")
PY
}

export_state_credentials() {
  AWS_ACCESS_KEY_ID="$STATE_USER"
  AWS_SECRET_ACCESS_KEY="$(kubectl get secret rustfs-iam-users -n backup -o "jsonpath={.data.$STATE_USER}" | base64 -d)"
  [[ -n "$AWS_SECRET_ACCESS_KEY" ]] || fail "backup/rustfs-iam-users has no key for $STATE_USER (make storage-apply)"
  export AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY
}

export_root_token() {
  VAULT_TOKEN="$(root_token)"
  export VAULT_TOKEN
}

terraform_init() {
  log "terraform init $MODULE"
  "$TUNNELS" terraform -chdir="$ROOT_DIR/$MODULE" init -input=false >/dev/null
}

terraform_apply() {
  log "terraform apply $MODULE"
  "$TUNNELS" terraform -chdir="$ROOT_DIR/$MODULE" apply -input=false -auto-approve
}

terraform_state_has() {
  "$TUNNELS" terraform -chdir="$ROOT_DIR/$MODULE" state list 2>/dev/null | grep -qxF "$1"
}

terraform_import() {
  log "Adopting existing $1 into Terraform state"
  "$TUNNELS" terraform -chdir="$ROOT_DIR/$MODULE" import -input=false "$1" "$2" >/dev/null
}

admin_username() {
  local username
  username="$(sed -n 's/^admin_username[[:space:]]*=[[:space:]]*"\(.*\)"[[:space:]]*$/\1/p' "$ROOT_DIR/$MODULE/terraform.tfvars")"
  [[ -n "$username" ]] || fail "admin_username is not set in $MODULE/terraform.tfvars"
  printf '%s' "$username"
}

read_admin_entity() {
  local output
  if output="$(vault_pod read -format=json "identity/entity/name/$1" 2>&1)"; then
    printf '%s' "$output"
    return 0
  fi
  if printf '%s' "$output" | grep -q 'No value found'; then
    return 0
  fi
  fail "could not read identity entity $1 from Vault"
}

adopt_existing_admin_identity() {
  local username entity entity_id alias_id
  username="$(admin_username)"
  entity="$(read_admin_entity "$username")"
  [[ -n "$entity" ]] || return 0
  entity_id="$(printf '%s' "$entity" | jq -r '.data.id')"
  if ! terraform_state_has vault_identity_entity.admin; then
    terraform_import vault_identity_entity.admin "$entity_id"
  fi
  alias_id="$(printf '%s' "$entity" | jq -r '[.data.aliases[]? | select(.mount_type == "userpass")][0].id // empty')"
  if [[ -n "$alias_id" ]] && ! terraform_state_has vault_identity_entity_alias.admin; then
    terraform_import vault_identity_entity_alias.admin "$alias_id"
  fi
}

ensure_admin_password() {
  mkdir -p "$LOCAL_VAULT_DIR"
  chmod 700 "$LOCAL_VAULT_DIR"
  if [[ ! -s "$ADMIN_PASSWORD_FILE" ]]; then
    openssl rand -base64 24 | tr -d '\n' > "$ADMIN_PASSWORD_FILE"
    log "Generated Vault admin password in $ADMIN_PASSWORD_FILE"
  fi
  chmod 600 "$ADMIN_PASSWORD_FILE"
  TF_VAR_admin_password="$(cat "$ADMIN_PASSWORD_FILE")"
  export TF_VAR_admin_password
}

terraform_output() {
  "$TUNNELS" terraform -chdir="$ROOT_DIR/$MODULE" output -raw "$1"
}

enroll_admin_totp() {
  local method_id entity_id response
  method_id="$(terraform_output totp_method_id)"
  entity_id="$(terraform_output admin_entity_id)"
  [[ -n "$method_id" && -n "$entity_id" ]] || fail "terraform outputs totp_method_id/admin_entity_id are empty"
  log "Enrolling the Vault admin entity in TOTP"
  response="$(vault_pod write -format=json identity/mfa/method/totp/admin-generate \
    method_id="$method_id" entity_id="$entity_id")"
  if ! printf '%s' "$response" | jq -e '.data.barcode // empty' >/dev/null 2>&1; then
    printf 'admin entity already has a TOTP secret, keeping the existing enrolment\n'
    return 0
  fi
  printf '%s' "$response" | jq -r '.data.barcode' | base64 -d > "$TOTP_QR_FILE"
  printf '%s' "$response" | jq -r '.data.url' > "$TOTP_URL_FILE"
  chmod 600 "$TOTP_QR_FILE" "$TOTP_URL_FILE"
  printf 'TOTP QR code written to %s, scan it with an authenticator app\n' "$TOTP_QR_FILE"
}

database_connection_exists() {
  vault_pod read -format=json database/config/tasks-db >/dev/null 2>&1
}

wait_for_vault_role() {
  local waited=0
  until [[ "$(psql_primary -d tasks_db -Atc "SELECT count(*) FROM pg_roles WHERE rolname = 'vault'" 2>/dev/null)" == 1 ]]; do
    (( waited >= 300 )) && fail "postgres role vault does not exist after 300s (make db-apply)"
    sleep 5; waited=$((waited + 5))
  done
}

set_pg_vault_password() {
  local password verifier
  wait_for_vault_role
  password="$(openssl rand -hex 32)"
  verifier="$(SCRAM_PASSWORD="$password" scram_verifier)"
  printf "ALTER ROLE vault WITH PASSWORD '%s';\n" "$verifier" | psql_primary -d tasks_db
  TF_VAR_pg_vault_password="$password"
  export TF_VAR_pg_vault_password
  log "Set a fresh password for postgres role vault; Vault rotates it after the connection is created"
}

case "$MODULE" in
  infra/vault-bootstrap)
    export_state_credentials
    export_root_token
    require_vault_root
    ensure_admin_password
    terraform_init
    adopt_existing_admin_identity
    terraform_apply
    enroll_admin_totp
    ;;
  infra/vault)
    export_state_credentials
    export_root_token
    require_vault_root
    if database_connection_exists; then
      log "database/config/tasks-db already exists, Vault owns the vault role password"
    else
      set_pg_vault_password
    fi
    terraform_init
    terraform_apply
    ;;
  *)
    usage
    ;;
esac
