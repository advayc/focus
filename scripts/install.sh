#!/bin/bash
set -euo pipefail

if [ "$(uname -s)" != "Darwin" ]; then
  echo "Focus can only be installed on macOS." >&2
  exit 1
fi

if ! xcrun --find swiftc >/dev/null 2>&1; then
  echo "Install Apple command-line developer tools first:"
  echo "  xcode-select --install"
  exit 1
fi

if ! command -v git >/dev/null 2>&1; then
  echo "Git is required to install Focus." >&2
  exit 1
fi

if ! command -v cargo >/dev/null 2>&1; then
  if command -v rustup >/dev/null 2>&1; then
    rustup toolchain install stable
  else
    echo "Rust is required. Install it with:" >&2
    echo "  curl --proto '=https' --tlsv1.2 -sSf https://sh.rustup.rs | sh" >&2
    exit 1
  fi
fi

checkout="$(mktemp -d "${TMPDIR:-/tmp}/focus-install.XXXXXX")"
trap 'rm -rf "$checkout"' EXIT

git clone --depth 1 https://github.com/advayc/focus.git "$checkout"
"$checkout/scripts/install-helper.sh"
