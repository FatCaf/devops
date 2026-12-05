#!/usr/bin/env bash
set -euo pipefail

if python3 -c 'import yaml' >/dev/null 2>&1; then
  exec python3 "$@"
fi

command -v uv >/dev/null 2>&1 \
  || { printf 'ERROR: python3 has no PyYAML and uv is missing; install uv (brew install uv) or pip install pyyaml\n' >&2; exit 1; }

versions_file="$(cd "$(dirname "$0")/.." && pwd)/versions.mk"
pyyaml_version="$(awk '$1 == "PYYAML_VERSION" { print $3 }' "$versions_file")"
[[ -n "$pyyaml_version" ]] || { printf 'ERROR: PYYAML_VERSION is not set in %s\n' "$versions_file" >&2; exit 1; }

exec uv run --quiet --no-project --with "pyyaml==$pyyaml_version" python "$@"
