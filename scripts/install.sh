#!/bin/bash
# Install Focus on a stock Mac. No Homebrew, Xcode, Git, or Rust required.
# Usage:
#   curl -fsSL https://raw.githubusercontent.com/advayc/focus/main/scripts/install.sh | bash
#   ./scripts/install.sh --app /path/to/Focus.app
#   ./scripts/install.sh --from-source
set -euo pipefail

REPO="${FOCUS_REPO:-advayc/focus}"
RELEASE_ZIP="${FOCUS_ZIP_URL:-https://github.com/${REPO}/releases/latest/download/Focus.zip}"
RELEASE_SHA_URL="${FOCUS_SHA_URL:-https://github.com/${REPO}/releases/latest/download/Focus.zip.sha256}"
RAW_INSTALL_APP="${FOCUS_INSTALL_APP_URL:-https://raw.githubusercontent.com/${REPO}/main/scripts/install-app.sh}"
UA="Focus-installer (+https://github.com/${REPO})"

this="${BASH_SOURCE[0]:-$0}"
local_dir=""
if [ -f "$this" ]; then
  local_dir="$(cd "$(dirname "$this")" && pwd)"
fi

usage() {
  cat <<'EOF'
Install Focus on macOS 13 or later.

  curl -fsSL https://raw.githubusercontent.com/advayc/focus/main/scripts/install.sh | bash

Options:
  --app PATH       Install a Focus.app you already have
  --from-source    Build from GitHub (needs Git, Swift, and Rust)
  -h, --help       Show this help

Re-run this command to update. Homebrew is optional and is not required.
SelfControl.app is not required.
EOF
}

need_macos() {
  if [ "$(uname -s)" != "Darwin" ]; then
    echo "Focus can only be installed on macOS." >&2
    exit 1
  fi
  local major
  major="$(sw_vers -productVersion | cut -d. -f1)"
  if [ "${major:-0}" -lt 13 ]; then
    echo "Focus needs macOS 13 or later. This Mac is running $(sw_vers -productVersion)." >&2
    exit 1
  fi
}

download() {
  local url="$1"
  local out="$2"
  /usr/bin/curl -fL --retry 3 --retry-delay 1 -A "$UA" --progress-bar -o "$out" "$url"
}

resolve_install_app() {
  if [ -n "${FOCUS_INSTALL_APP:-}" ] && [ -f "$FOCUS_INSTALL_APP" ]; then
    printf '%s' "$FOCUS_INSTALL_APP"
    return
  fi
  if [ -n "$local_dir" ] && [ -f "$local_dir/install-app.sh" ]; then
    printf '%s' "$local_dir/install-app.sh"
    return
  fi
  return 1
}

install_app() {
  local app="$1"
  local script
  if script="$(resolve_install_app)"; then
    /bin/bash "$script" "$app"
    return
  fi
  local tmp
  tmp="$(mktemp -d "${TMPDIR:-/tmp}/focus-install-app.XXXXXX")"
  download "$RAW_INSTALL_APP" "$tmp/install-app.sh"
  chmod 755 "$tmp/install-app.sh"
  /bin/bash "$tmp/install-app.sh" "$app"
  rm -rf "$tmp"
}

install_zip() {
  local zip="$1"
  local extract
  extract="$(mktemp -d "${TMPDIR:-/tmp}/focus-unzip.XXXXXX")"
  /usr/bin/ditto -x -k "$zip" "$extract"
  local app
  app="$(/usr/bin/find "$extract" -name Focus.app -type d -prune | /usr/bin/head -n 1)"
  if [ -z "$app" ]; then
    echo "The download did not contain Focus.app." >&2
    rm -rf "$extract"
    exit 1
  fi
  local bundled="$extract/install-app.sh"
  if [ -f "$bundled" ]; then
    FOCUS_INSTALL_APP="$bundled" install_app "$app"
  else
    install_app "$app"
  fi
  rm -rf "$extract"
}

verify_zip() {
  local zip="$1"
  local sha_file="$2"
  local expected
  expected="$(awk '{print $1; exit}' "$sha_file")"
  if [ -z "$expected" ]; then
    echo "The checksum file was empty." >&2
    exit 1
  fi
  local actual
  actual="$(/usr/bin/shasum -a 256 "$zip" | awk '{print $1}')"
  if [ "$expected" != "$actual" ]; then
    echo "The Focus download did not match its checksum." >&2
    echo "Expected $expected" >&2
    echo "Got      $actual" >&2
    exit 1
  fi
}

install_prebuilt() {
  echo "Downloading Focus…"
  if [ -n "${FOCUS_ZIP:-}" ]; then
    if [ ! -f "$FOCUS_ZIP" ]; then
      echo "FOCUS_ZIP is not a file: $FOCUS_ZIP" >&2
      exit 1
    fi
    install_zip "$FOCUS_ZIP"
    return
  fi
  local work
  work="$(mktemp -d "${TMPDIR:-/tmp}/focus-download.XXXXXX")"
  if ! download "$RELEASE_ZIP" "$work/Focus.zip"; then
    rm -rf "$work"
    echo "Could not download a prebuilt Focus app from GitHub." >&2
    echo "See https://github.com/${REPO}/releases" >&2
    exit 1
  fi
  if download "$RELEASE_SHA_URL" "$work/Focus.zip.sha256"; then
    verify_zip "$work/Focus.zip" "$work/Focus.zip.sha256"
  else
    rm -rf "$work"
    echo "Could not download the Focus checksum; not installing an unverified file." >&2
    exit 1
  fi
  install_zip "$work/Focus.zip"
  rm -rf "$work"
}

install_from_source() {
  if ! xcrun --find swiftc >/dev/null 2>&1; then
    echo "Building from source needs Apple command-line developer tools:" >&2
    echo "  xcode-select --install" >&2
    exit 1
  fi
  if ! command -v git >/dev/null 2>&1; then
    echo "Building from source needs Git." >&2
    exit 1
  fi
  if ! command -v cargo >/dev/null 2>&1; then
    if command -v rustup >/dev/null 2>&1; then
      rustup toolchain install stable
    else
      echo "Building from source needs Rust. Install it with:" >&2
      echo "  curl --proto '=https' --tlsv1.2 -sSf https://sh.rustup.rs | sh" >&2
      exit 1
    fi
  fi
  local checkout project
  if [ -n "$local_dir" ] && [ -f "$local_dir/../helper/main.swift" ]; then
    project="$(cd "$local_dir/.." && pwd)"
    echo "Building Focus from $project"
    /bin/bash "$project/scripts/install-helper.sh"
    return
  fi
  checkout="$(mktemp -d "${TMPDIR:-/tmp}/focus-src.XXXXXX")"
  git clone --depth 1 "https://github.com/${REPO}.git" "$checkout"
  /bin/bash "$checkout/scripts/install-helper.sh"
  rm -rf "$checkout"
}

need_macos

mode="prebuilt"
app_path=""
while [ $# -gt 0 ]; do
  case "$1" in
    -h|--help)
      usage
      exit 0
      ;;
    --app)
      mode="app"
      app_path="${2:-}"
      if [ -z "$app_path" ]; then
        echo "--app needs a path to Focus.app" >&2
        exit 1
      fi
      shift 2
      ;;
    --from-source)
      mode="source"
      shift
      ;;
    *)
      echo "Unknown option: $1" >&2
      usage >&2
      exit 1
      ;;
  esac
done

case "$mode" in
  app) install_app "$app_path" ;;
  source) install_from_source ;;
  *) install_prebuilt ;;
esac
