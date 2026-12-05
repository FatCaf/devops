#!/usr/bin/env bash
set -euo pipefail

# shellcheck source=scripts/common.sh
source "$(dirname "$0")/common.sh"

ROOT_APPLICATION=root
APPS_DIR="$ROOT_DIR/k8s/argocd/apps"
TIMEOUT_SECONDS="${ARGOCD_PLATFORM_TIMEOUT:-1800}"
POLL_SECONDS=10

usage() {
  printf 'usage: %s [MAX_WAVE]\n' "$0" >&2
  printf '  without MAX_WAVE: wait for root and every Application in k8s/argocd/apps\n' >&2
  printf '  with MAX_WAVE:    wait only for Applications whose sync wave is <= MAX_WAVE (root is skipped)\n' >&2
  exit 2
}

application_waves() {
  local file
  for file in "$APPS_DIR"/*.yaml; do
    grep -qxF 'kind: Application' "$file" || continue
    awk '
      /^  name: / && name == "" { name = $2 }
      /argocd\.argoproj\.io\/sync-wave:/ { gsub(/"/, "", $2); wave = $2 }
      END { printf "%s\t%s\n", name, (wave == "" ? 0 : wave) }
    ' "$file"
  done
}

wanted_applications() {
  local max_wave="$1"
  if [[ -z "$max_wave" ]]; then
    printf '%s\n' "$ROOT_APPLICATION"
    application_waves | cut -f1
    return 0
  fi
  application_waves | awk -F'\t' -v max="$max_wave" '$2 + 0 <= max + 0 { print $1 }'
}

platform_state() {
  kubectl get applications -n argocd -o json | jq --argjson names "$1" '
    (.items | map({key: .metadata.name, value: .}) | from_entries) as $apps
    | $names
    | map({
        name: .,
        sync: ($apps[.].status.sync.status // "Missing"),
        health: ($apps[.].status.health.status // "Missing"),
        phase: ($apps[.].status.operationState.phase // "None"),
        message: ($apps[.].status.operationState.message // $apps[.].status.health.message // "")
      })'
}

is_ready() {
  jq -e 'length > 0 and all(.[]; .sync == "Synced" and .health == "Healthy" and .phase != "Running" and .phase != "Terminating")' >/dev/null
}

report_unready() {
  jq -r '.[] | select(.sync != "Synced" or .health != "Healthy" or .phase == "Running" or .phase == "Terminating") | "  \(.name): sync=\(.sync) health=\(.health) operation=\(.phase) \(.message)"'
}

main() {
  local max_wave="${1:-}" names count state deadline
  [[ $# -le 1 ]] || usage
  [[ -z "$max_wave" || "$max_wave" =~ ^-?[0-9]+$ ]] || usage
  names="$(wanted_applications "$max_wave" | jq -Rn '[inputs | select(length > 0)]')"
  count="$(jq -r 'length' <<<"$names")"
  ((count > 0)) || fail "no Applications selected in $APPS_DIR (MAX_WAVE=${max_wave:-all})"
  deadline=$((SECONDS + TIMEOUT_SECONDS))
  log "Waiting up to ${TIMEOUT_SECONDS}s for $count Applications (sync wave <= ${max_wave:-any}) to be Synced and Healthy: $(jq -r 'join(" ")' <<<"$names")"
  while true; do
    state="$(platform_state "$names" 2>/dev/null || printf '[]')"
    if is_ready <<<"$state"; then
      printf 'all %s Applications are Synced and Healthy\n' "$count"
      return 0
    fi
    if ((SECONDS >= deadline)); then
      printf 'FAIL: Applications not ready after %ss:\n' "$TIMEOUT_SECONDS" >&2
      report_unready <<<"$state" >&2
      exit 1
    fi
    sleep "$POLL_SECONDS"
  done
}

main "$@"
