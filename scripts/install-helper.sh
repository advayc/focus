#!/bin/bash
# Build Focus from this checkout and install it for the current user.
set -euo pipefail

project_dir="$(cd "$(dirname "$0")/.." && pwd)"
stage="$(mktemp -d "${TMPDIR:-/tmp}/focus-helper.XXXXXX")"
trap 'rm -rf "$stage"' EXIT
"$project_dir/scripts/package.sh" --app-dir "$stage"
"$project_dir/scripts/install.sh" --app "$stage/Focus.app"
