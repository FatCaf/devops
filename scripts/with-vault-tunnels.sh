#!/usr/bin/env bash
set -euo pipefail

FORWARDS=(
  "vault svc/vault 18200:8200"
  "backup svc/rustfs 19000:9000"
)
PIDS=()

cleanup() { kill "${PIDS[@]}" 2>/dev/null || true; }
trap cleanup EXIT

for forward in "${FORWARDS[@]}"; do
  read -r namespace target ports <<<"$forward"
  kubectl port-forward -n "$namespace" "$target" "$ports" >/dev/null 2>&1 &
  PIDS+=("$!")
done

for port in 18200 19000; do
  waited=0
  until nc -z 127.0.0.1 "$port" 2>/dev/null; do
    (( waited >= 30 )) && { printf 'port-forward to %s did not come up\n' "$port" >&2; exit 1; }
    sleep 1; waited=$((waited + 1))
  done
done

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
if [[ -z "${VAULT_CACERT:-}" ]]; then
  VAULT_CACERT="$ROOT_DIR/.vault/ca.crt"
  mkdir -p "$ROOT_DIR/.vault"
  kubectl get secret vault-ca -n vault -o jsonpath='{.data.ca\.crt}' | base64 -d > "$VAULT_CACERT"
fi
[[ -s "$VAULT_CACERT" ]] || { printf 'no Vault CA in %s, trust-manager Bundle vault-ca has not synced yet (make argocd-status)\n' "$VAULT_CACERT" >&2; exit 1; }

export VAULT_CACERT
export VAULT_ADDR="${VAULT_ADDR:-https://127.0.0.1:18200}"
export AWS_ENDPOINT_URL_S3="${AWS_ENDPOINT_URL_S3:-http://127.0.0.1:19000}"
export AWS_ENDPOINT_URL="${AWS_ENDPOINT_URL:-http://127.0.0.1:19000}"

"$@"
