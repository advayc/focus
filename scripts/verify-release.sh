#!/bin/bash
# Check the actual website and updater downloads on macOS.
# Usage: scripts/verify-release.sh DIRECTORY v1.6.0
set -euo pipefail

cd "${1:?Provide the directory containing the release downloads}"
tag="${2:?Provide the expected release tag}"
work="$(mktemp -d "${TMPDIR:-/tmp}/focus-verify.XXXXXX")"
mount="$work/volume"
mkdir "$mount"
mounted=0
cleanup() {
  if [ "$mounted" = 1 ]; then
    hdiutil detach -quiet "$mount" || return 1
  fi
  rm -rf "$work"
}
trap cleanup EXIT

for name in Focus.zip Focus.dmg; do
  echo "Checking $name"
  actual="$(shasum -a 256 "$name")"
  [ "$actual" = "$(cat "$name.sha256")" ] || { echo "Checksum mismatch for $name" >&2; exit 1; }
done

ditto -x -k Focus.zip "$work/zip"
hdiutil attach -quiet -nobrowse -readonly -verify -mountpoint "$mount" Focus.dmg
mounted=1
[ "$(readlink "$mount/Applications")" = /Applications ]
cmp "$work/zip/install-app.sh" "$work/zip/Focus.app/Contents/Resources/install-app.sh"
diff -qr "$work/zip/Focus.app" "$mount/Focus.app"

for app in "$work/zip/Focus.app" "$mount/Focus.app"; do
  echo "Verifying $app"
  plist="$app/Contents/Info.plist"
  [ "$(plutil -extract CFBundleIdentifier raw "$plist")" = local.controltrack.tracker ]
  version="$(plutil -extract CFBundleShortVersionString raw "$plist")"
  [ "v$version" = "$tag" ] || { echo "Found v$version, expected $tag" >&2; exit 1; }
  codesign --verify --deep --strict --all-architectures "$app"
  for exe in Focus focus-block; do
    binary="$app/Contents/MacOS/$exe"
    test -x "$binary"
    lipo "$binary" -verify_arch arm64 x86_64
  done
  "$app/Contents/MacOS/focus-block" self-test
  "$app/Contents/MacOS/Focus" --self-test
done
echo "Verified Focus $tag for the website and updater."
