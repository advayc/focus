#!/bin/bash
# Build Focus.app, and optionally a GitHub-release zip, from this checkout.
# Use --standalone for an app managed by an external package manager.
set -euo pipefail

project_dir="$(cd "$(dirname "$0")/.." && pwd)"
universal=0
app_dir=""
want_zip=0
notarize=0
standalone=0

while [ $# -gt 0 ]; do
  case "$1" in
    --universal) universal=1; shift ;;
    --app-dir) app_dir="${2:?--app-dir requires a directory}"; shift 2 ;;
    --standalone) standalone=1; shift ;;
    --zip) want_zip=1; shift ;;
    --notarize) notarize=1; shift ;;
    -h|--help)
      echo "Usage: $0 [--universal] [--app-dir DIR] [--standalone | --zip | --notarize]" >&2
      exit 0
      ;;
    *)
      echo "Unknown option: $1" >&2
      exit 1
      ;;
  esac
done

if [ -z "$app_dir" ]; then
  app_dir="$project_dir/dist"
  want_zip=1
fi

if [ "$standalone" -eq 1 ] && { [ "$want_zip" -eq 1 ] || [ "$notarize" -eq 1 ]; }; then
  echo "Use --standalone with --app-dir only. Release downloads need their installer." >&2
  exit 1
fi

if [ "$notarize" -eq 1 ]; then
  : "${FOCUS_SIGN_IDENTITY:?Set FOCUS_SIGN_IDENTITY to a Developer ID Application identity}"
  : "${FOCUS_NOTARY_PROFILE:?Set FOCUS_NOTARY_PROFILE to a notarytool keychain profile}"
  if [[ "$FOCUS_SIGN_IDENTITY" != "Developer ID Application: "* ]] ||
     ! /usr/bin/security find-identity -v -p codesigning | /usr/bin/grep -Fq -- "$FOCUS_SIGN_IDENTITY"; then
    echo "The requested Developer ID Application identity is unavailable." >&2
    exit 1
  fi
  xcrun --find notarytool >/dev/null
  xcrun --find stapler >/dev/null
  universal=1
  want_zip=1
fi

arch="$(uname -m)"
if [ "$arch" = "arm64" ]; then
  rust_native="aarch64-apple-darwin"
  other_arch="x86_64"
  rust_other="x86_64-apple-darwin"
else
  rust_native="x86_64-apple-darwin"
  other_arch="arm64"
  rust_other="aarch64-apple-darwin"
fi

if ! command -v cargo >/dev/null 2>&1; then
  echo "Rust is required to package Focus. Install rustup, then run this again." >&2
  exit 1
fi
if ! xcrun --find swiftc >/dev/null 2>&1; then
  echo "Apple command-line developer tools are required to package Focus." >&2
  echo "  xcode-select --install" >&2
  exit 1
fi

swift_frameworks=(
  -framework SwiftUI
  -framework AppKit
  -framework ApplicationServices
  -framework LocalAuthentication
  -framework IOKit
  -framework AuthenticationServices
  -framework Security
  -framework UniformTypeIdentifiers
)

build_blocker() {
  local rust_target="$1"
  local output="$2"
  if command -v rustup >/dev/null 2>&1; then
    rustup target add "$rust_target" >/dev/null
  fi
  MACOSX_DEPLOYMENT_TARGET=13.0 cargo build --release --locked --manifest-path "$project_dir/blocker/Cargo.toml" --target "$rust_target"
  /bin/cp "$project_dir/blocker/target/$rust_target/release/focus-block" "$output"
}

compile_helper() {
  local macos_target="$1"
  local output="$2"
  swiftc -target "$macos_target" -O -whole-module-optimization \
    -import-objc-header "$stage/sources/WindowList.h" "$stage/sources"/*.swift -o "$output" "${swift_frameworks[@]}"
}

mkdir -p "$app_dir"
stage="$(mktemp -d "${TMPDIR:-/tmp}/focus-package.XXXXXX")"
trap 'rm -rf "$stage"' EXIT
mkdir -p "$stage/sources" "$stage/bin"
/bin/cp "$project_dir"/helper/*.swift "$project_dir/helper/WindowList.h" "$stage/sources/"

echo "Building focus-block ($rust_native)…"
build_blocker "$rust_native" "$stage/bin/focus-block-$arch"
echo "Compiling Focus ($arch)…"
compile_helper "${arch}-apple-macosx13.0" "$stage/bin/Focus-$arch"

if [ "$universal" -eq 1 ]; then
  echo "Building $other_arch slice…"
  build_blocker "$rust_other" "$stage/bin/focus-block-$other_arch"
  compile_helper "${other_arch}-apple-macosx13.0" "$stage/bin/Focus-$other_arch"
  echo "Creating universal binaries…"
  lipo -create "$stage/bin/Focus-$arch" "$stage/bin/Focus-$other_arch" -output "$stage/bin/Focus"
  lipo -create "$stage/bin/focus-block-$arch" "$stage/bin/focus-block-$other_arch" -output "$stage/bin/focus-block"
else
  /bin/cp "$stage/bin/Focus-$arch" "$stage/bin/Focus"
  /bin/cp "$stage/bin/focus-block-$arch" "$stage/bin/focus-block"
fi

chmod 755 "$stage/bin/Focus" "$stage/bin/focus-block"
"$stage/bin/focus-block" self-test
"$stage/bin/Focus" --self-test >/dev/null

app="$stage/Focus.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
/bin/cp "$project_dir/helper/Info.plist" "$app/Contents/Info.plist"
/bin/cp "$project_dir/helper/SelfControlIcon.icns" "$app/Contents/Resources/SelfControlIcon.icns"
/bin/cp "$project_dir/helper/Blocked.wav" "$app/Contents/Resources/Blocked.wav"
if [ "$standalone" -eq 0 ]; then
  /bin/cp "$project_dir/scripts/install-app.sh" "$app/Contents/Resources/install-app.sh"
  chmod 755 "$app/Contents/Resources/install-app.sh"
fi
/bin/cp "$stage/bin/Focus" "$app/Contents/MacOS/Focus"
/bin/cp "$stage/bin/focus-block" "$app/Contents/MacOS/focus-block"
chmod 755 "$app/Contents/MacOS/Focus" "$app/Contents/MacOS/focus-block"
if [ "$notarize" -eq 1 ]; then
  codesign --force --options runtime --timestamp --sign "$FOCUS_SIGN_IDENTITY" \
    "$app/Contents/MacOS/focus-block"
  codesign --force --options runtime --timestamp --sign "$FOCUS_SIGN_IDENTITY" \
    --entitlements "$project_dir/helper/Distribution.entitlements" "$app"
else
  codesign --force --deep --sign - "$app"
fi
codesign --verify --deep --strict "$app"

notarize_and_staple() {
  local submission="$1"
  local target="$2"
  local result
  result="$(xcrun notarytool submit "$submission" --keychain-profile "$FOCUS_NOTARY_PROFILE" \
    --wait --output-format json)"
  if [ "$(printf '%s' "$result" | /usr/bin/plutil -extract status raw -o - -)" != "Accepted" ]; then
    printf '%s\n' "$result" >&2
    return 1
  fi
  xcrun stapler staple "$target"
  xcrun stapler validate "$target"
}

if [ "$notarize" -eq 1 ]; then
  /usr/bin/ditto -c -k --keepParent "$app" "$stage/notary-app.zip"
  notarize_and_staple "$stage/notary-app.zip" "$app"
  /usr/sbin/spctl --assess --type execute --verbose "$app"
fi

if [ "$want_zip" -eq 1 ]; then
  bundle="$stage/zip"
  mkdir -p "$bundle"
  /usr/bin/ditto "$app" "$bundle/Focus.app"
  /bin/cp "$project_dir/scripts/install-app.sh" "$bundle/install-app.sh"
  if [ "$notarize" -eq 1 ]; then
    cat > "$bundle/How to open.txt" <<'EOF'
Drag Focus.app to Applications or move it out of this download folder, then open it.
Focus appears in the Dock and menu bar and starts at login.
macOS will ask for administrator permission the first time you start a block.
EOF
  else
    platforms="$arch"
    if [ "$universal" -eq 1 ]; then platforms="Apple silicon and Intel"; fi
    cat > "$bundle/How to open.txt" <<EOF
Focus for Mac · macOS 13 or later · $platforms

1. Drag Focus.app into Applications.
2. Open Focus from Applications. Look for the Focus icon in the Dock or menu bar.

Apple has not notarized this build. If macOS cannot verify the developer,
check the release at https://github.com/advayc/focus/releases/latest.
If you trust this copy, go to System Settings > Privacy & Security and
choose Open Anyway for Focus. Do not open a damaged or modified download.

Focus installs a copy in your user account and starts at login.
macOS will ask for administrator permission the first time you start a block.
EOF
  fi
  /usr/bin/ditto -c -k "$bundle" "$stage/Focus.zip"
  (
    cd "$stage"
    /usr/bin/shasum -a 256 Focus.zip > Focus.zip.sha256
  )

  dmg="$stage/dmg"
  mkdir -p "$dmg"
  /usr/bin/ditto "$app" "$dmg/Focus.app"
  /bin/cp "$bundle/How to open.txt" "$dmg/How to open.txt"
  /bin/ln -s /Applications "$dmg/Applications"
  /usr/bin/hdiutil create -volname "Focus" -srcfolder "$dmg" -format UDZO "$stage/Focus.dmg" >/dev/null
  if [ "$notarize" -eq 1 ]; then
    codesign --sign "$FOCUS_SIGN_IDENTITY" --timestamp "$stage/Focus.dmg"
    notarize_and_staple "$stage/Focus.dmg" "$stage/Focus.dmg"
    /usr/sbin/spctl --assess --type open --context context:primary-signature --verbose "$stage/Focus.dmg"
  fi

  (
    cd "$stage"
    /usr/bin/shasum -a 256 Focus.dmg > Focus.dmg.sha256
  )
  /bin/mv -f "$stage/Focus.zip" "$stage/Focus.zip.sha256" "$stage/Focus.dmg" "$stage/Focus.dmg.sha256" "$app_dir/"
  echo "Wrote $app_dir/Focus.zip and $app_dir/Focus.dmg"
fi

rm -rf "$app_dir/Focus.app"
/usr/bin/ditto "$app" "$app_dir/Focus.app"
echo "Wrote $app_dir/Focus.app"
