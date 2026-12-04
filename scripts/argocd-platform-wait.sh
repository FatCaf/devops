#!/usr/bin/env bash
set -euo pipefail

# shellcheck source=scripts/common.sh
source "$(dirname "$0")/common.sh"

ROOT_APPLICATION=root
TIMEOUT_SECONDS="${ARGOCD_PLATFORM_TIMEOUT:-1800}"
POLL_SECONDS=10

expected_children() {
  grep -lxF 'kind: Application' "$ROOT_DIR"/k8s/argocd/apps/*.yaml | wc -l | tr -d ' '
}

platform_state() {
  kubectl get applications -n argocd -o json | jq --arg root "$ROOT_APPLICATION" '
    (.items | map({key: .metadata.name, value: .}) | from_entries) as $apps
    | ([$apps[$root].status.resources[]? | select(.kind == "Application") | .name]) as $children
    | ([$root] + $children)
    | map({
        name: .,
        sync: ($apps[.].status.sync.status // "Missing"),
        health: ($apps[.].status.health.status // "Missing"),
        message: ($apps[.].status.operationState.message // "")
      })
    | {children: ($children | length), apps: .}'
}

is_ready() {
  jq -e --argjson want "$1" '.children == $want and all(.apps[]; .sync == "Synced" and .health == "Healthy")' >/dev/null
}

report_unready() {
  jq -r '.apps[] | select(.sync != "Synced" or .health != "Healthy") | "  \(.name): sync=\(.sync) health=\(.health) \(.message)"'
}

main() {
  local want state deadline
  want="$(expected_children)"
  deadline=$((SECONDS + TIMEOUT_SECONDS))
  log "Waiting up to ${TIMEOUT_SECONDS}s for $ROOT_APPLICATION and its $want child Applications to be Synced and Healthy"
  while true; do
    state="$(platform_state 2>/dev/null || printf '{"children": 0, "apps": []}')"
    if is_ready "$want" <<<"$state"; then
      printf 'all %s platform Applications are Synced and Healthy\n' "$want"
      return 0
    fi
    if ((SECONDS >= deadline)); then
      printf 'FAIL: platform Applications not ready after %ss (%s of %s children registered):\n' \
        "$TIMEOUT_SECONDS" "$(jq -r '.children' <<<"$state")" "$want" >&2
      report_unready <<<"$state" >&2
      exit 1
    fi
    sleep "$POLL_SECONDS"
  done
}

main "$@"
