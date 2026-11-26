#!/usr/bin/env bash
set -uo pipefail

# shellcheck source=scripts/common.sh
source "$(dirname "$0")/../common.sh"

STUB_OUTPUT=""
STUB_STATUS=0
failures=0

vault_pod() {
  printf '%s\n' "$STUB_OUTPUT"
  return "$STUB_STATUS"
}

stub() {
  STUB_OUTPUT="$1"
  STUB_STATUS="$2"
}

expect() {
  local description="$1" expected_status="$2" expected_text="$3" output status
  output="$( (vault_pod_lookup kv metadata get secret/example) 2>&1)"
  status=$?
  if [[ "$status" == "$expected_status" && "$output" == *"$expected_text"* ]]; then
    printf 'OK    %s\n' "$description"
  else
    printf 'FAIL  %s (status %s, output: %s)\n' "$description" "$status" "$output"
    failures=$((failures + 1))
  fi
}

stub '{"data":{"current_version":1}}' 0
expect "existing path returns 0 and prints the response" 0 '"current_version":1'

stub 'No value found at secret/metadata/example' 2
expect "missing path returns VAULT_LOOKUP_ABSENT" "$VAULT_LOOKUP_ABSENT" ''

stub $'Error making API request.\nCode: 503. Errors:\n* Vault is sealed' 2
expect "other errors abort with the last error line" 1 'Vault is sealed'

stub $'Error making API request.\nCode: 403. Errors:\n* permission denied' 2
expect "permission errors are not treated as missing" 1 'permission denied'

(( failures == 0 )) || { printf '%s test(s) failed\n' "$failures"; exit 1; }
printf 'vault_pod_lookup: all cases passed\n'
