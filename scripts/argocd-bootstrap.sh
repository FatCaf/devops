#!/usr/bin/env bash
set -euo pipefail
umask 077

# shellcheck source=scripts/common.sh
source "$(dirname "$0")/common.sh"

REPO_SECRET=repo-devops
ROOT_APPLICATION="$ROOT_DIR/k8s/argocd/root.yaml"

ensure_repo_secret() {
  if kubectl get secret "$REPO_SECRET" -n argocd >/dev/null 2>&1; then
    printf 'argocd/%s already exists, keeping it\n' "$REPO_SECRET"
    return 0
  fi
  load_bootstrap_env
  local key
  for key in ARGOCD_REPO_URL ARGOCD_REPO_USERNAME ARGOCD_REPO_PASSWORD; do
    [[ -n "${!key:-}" ]] || fail "$key is empty in $BOOTSTRAP_ENV_FILE"
  done
  kubectl create secret generic "$REPO_SECRET" -n argocd \
    --from-literal=type=git \
    --from-literal=url="$ARGOCD_REPO_URL" \
    --from-literal=username="$ARGOCD_REPO_USERNAME" \
    --from-file=password=<(printf '%s' "$ARGOCD_REPO_PASSWORD") \
    --dry-run=client -o yaml \
    | kubectl label --local -f - argocd.argoproj.io/secret-type=repository -o yaml \
    | kubectl apply -f - >/dev/null
  printf 'argocd/%s created from %s\n' "$REPO_SECRET" "$BOOTSTRAP_ENV_FILE"
}

ensure_repo_secret
kubectl apply -f "$ROOT_APPLICATION"
