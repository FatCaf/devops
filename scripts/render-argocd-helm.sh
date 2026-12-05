#!/usr/bin/env bash
set -euo pipefail

# shellcheck source=scripts/common.sh
source "$(dirname "$0")/common.sh"

APPS_DIR="$ROOT_DIR/k8s/argocd/apps"

helm_sources() {
  "$ROOT_DIR/scripts/pyyaml.sh" - "$APPS_DIR"/*.yaml <<'PY'
import sys
import yaml

for path in sys.argv[1:]:
    with open(path) as handle:
        for doc in yaml.safe_load_all(handle):
            if not doc or doc.get("kind") != "Application":
                continue
            spec = doc["spec"]
            for source in spec.get("sources", []):
                if "chart" not in source:
                    continue
                helm = source.get("helm", {})
                values = ",".join(v.removeprefix("$values/") for v in helm.get("valueFiles", []))
                print("\t".join([
                    doc["metadata"]["name"],
                    helm.get("releaseName", doc["metadata"]["name"]),
                    spec["destination"]["namespace"],
                    source["repoURL"],
                    source["chart"],
                    source["targetRevision"],
                    values,
                ]))
PY
}

render() {
  local app="$1" release="$2" namespace="$3" repo="$4" chart="$5" version="$6" values="$7"
  local args=(template "$release" --namespace "$namespace" --version "$version")
  local file
  if [[ "$repo" == *://* ]]; then
    args+=("$chart" --repo "$repo")
  else
    args+=("oci://$repo/$chart")
  fi
  IFS=',' read -r -a files <<<"$values"
  for file in "${files[@]}"; do
    args+=(--values "$ROOT_DIR/$file")
  done
  printf -- '--- %s\n' "$app" >&2
  helm "${args[@]}"
}

helm_sources | while IFS=$'\t' read -r app release namespace repo chart version values; do
  render "$app" "$release" "$namespace" "$repo" "$chart" "$version" "$values"
done
