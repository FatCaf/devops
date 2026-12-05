#!/usr/bin/env bash
set -euo pipefail

# shellcheck source=scripts/common.sh
source "$(dirname "$0")/common.sh"

TIMEOUT_SECONDS="${ARGOCD_SYNC_TIMEOUT:-600}"
POLL_SECONDS=5

usage() {
  printf 'usage: %s APPLICATION\n' "$0" >&2
  printf '  starts a sync of APPLICATION (hooks included) and waits until that sync operation finishes\n' >&2
  exit 2
}

operation_state() {
  kubectl get application "$1" -n argocd \
    -o jsonpath='{.status.operationState.startedAt}{"|"}{.status.operationState.phase}{"|"}{.status.operationState.message}'
}

main() {
  [[ $# -eq 1 ]] || usage
  local app="$1" previous_start started phase message deadline
  IFS='|' read -r previous_start _ _ <<<"$(operation_state "$app")" || true
  kubectl patch application "$app" -n argocd --type merge \
    -p '{"operation":{"initiatedBy":{"username":"make"},"sync":{"syncStrategy":{"hook":{}}}}}' >/dev/null
  log "Sync of $app requested, waiting up to ${TIMEOUT_SECONDS}s for it to finish"
  deadline=$((SECONDS + TIMEOUT_SECONDS))
  while ((SECONDS < deadline)); do
    IFS='|' read -r started phase message <<<"$(operation_state "$app")" || true
    if [[ -n "$started" && "$started" != "$previous_start" ]]; then
      case "$phase" in
        Succeeded)
          printf 'sync of %s succeeded\n' "$app"
          return 0
          ;;
        Failed | Error)
          fail "sync of $app ended with $phase: $message"
          ;;
      esac
    fi
    sleep "$POLL_SECONDS"
  done
  fail "sync of $app did not finish in ${TIMEOUT_SECONDS}s"
}

main "$@"
