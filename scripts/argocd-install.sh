#!/usr/bin/env bash
set -euo pipefail

# shellcheck source=scripts/common.sh
source "$(dirname "$0")/common.sh"

APPLICATION_FILE="$ROOT_DIR/k8s/argocd/apps/argocd.yaml"
HELM_TIMEOUT="${ARGOCD_INSTALL_TIMEOUT:-10m}"

chart_source() {
  "$ROOT_DIR/scripts/pyyaml.sh" - "$APPLICATION_FILE" <<'PY'
import sys
import yaml

path = sys.argv[1]
with open(path) as handle:
    app = yaml.safe_load(handle)
charts = [source for source in app["spec"]["sources"] if "chart" in source]
if len(charts) != 1:
    sys.exit(f"expected exactly one chart source in {path}, found {len(charts)}")
chart = charts[0]
value_files = chart["helm"]["valueFiles"]
if len(value_files) != 1 or not value_files[0].startswith("$values/"):
    sys.exit(f"expected exactly one $values/ value file in {path}")
print("\t".join([
    chart["repoURL"],
    chart["chart"],
    str(chart["targetRevision"]),
    chart["helm"]["releaseName"],
    app["spec"]["destination"]["namespace"],
    value_files[0].removeprefix("$values/"),
]))
PY
}

main() {
  local chart_line repo chart version release namespace values
  chart_line="$(chart_source)" || fail "cannot read the ArgoCD chart source from $APPLICATION_FILE"
  IFS=$'\t' read -r repo chart version release namespace values <<<"$chart_line"
  [[ -n "$values" ]] || fail "incomplete chart source in $APPLICATION_FILE"
  kubectl get namespace "$namespace" >/dev/null || fail "namespace $namespace is missing (make base-apply)"
  log "Installing $chart $version from $repo as release $release in $namespace (values $values)"
  helm upgrade --install "$release" "$chart" \
    --repo "$repo" \
    --version "$version" \
    --namespace "$namespace" \
    --values "$ROOT_DIR/$values" \
    --wait \
    --timeout "$HELM_TIMEOUT"
}

main "$@"
