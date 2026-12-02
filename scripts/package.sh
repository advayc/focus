#!/bin/bash
# Build Focus.app, and optionally a GitHub-release zip, from this checkout.
# Usage: package.sh [--universal] [--app-dir DIR] [--zip]
set -euo pipefail

project_dir="$(cd "$(dirname "$0")/.." && pwd)"
universal=0
app_dir=""
want_zip=0

while [ $# -gt 0 ]; do
  case "$1" in
    --universal) universal=1; shift ;;
    --app-dir) app_dir="${2:-}"; shift 2 ;;
    --zip) want_zip=1; shift ;;
    -h|--help)
      echo "Usage: $0 [--universal] [--app-dir DIR] [--zip]" >&2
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
  cargo build --release --locked --manifest-path "$project_dir/blocker/Cargo.toml" --target "$rust_target"
  /bin/cp "$project_dir/blocker/target/$rust_target/release/focus-block" "$output"
}

compile_helper() {
  local macos_target="$1"
  local output="$2"
  swiftc -target "$macos_target" -O -whole-module-optimization \
    "$stage/sources"/*.swift -o "$output" "${swift_frameworks[@]}"
}

mkdir -p "$app_dir"
stage="$(mktemp -d "${TMPDIR:-/tmp}/focus-package.XXXXXX")"
trap 'rm -rf "$stage"' EXIT
mkdir -p "$stage/sources" "$stage/bin"
/bin/cp "$project_dir"/helper/*.swift "$stage/sources/"

echo "Building focus-block ($rust_native)…"
build_blocker "$rust_native" "$stage/bin/focus-block-$arch"
echo "Compiling Focus ($arch)…"
compile_helper "${arch}-apple-macosx13.0" "$stage/bin/Focus-$arch"

if [ "$universal" -eq 1 ]; then
  echo "Building $other_arch slice…"
  set +e
  build_blocker "$rust_other" "$stage/bin/focus-block-$other_arch"
  blocker_ok=$?
  compile_helper "${other_arch}-apple-macosx13.0" "$stage/bin/Focus-$other_arch"
  helper_ok=$?
  set -e
  if [ "$blocker_ok" -eq 0 ] && [ "$helper_ok" -eq 0 ]; then
    echo "Creating universal binaries…"
    lipo -create "$stage/bin/Focus-$arch" "$stage/bin/Focus-$other_arch" -output "$stage/bin/Focus"
    lipo -create "$stage/bin/focus-block-$arch" "$stage/bin/focus-block-$other_arch" -output "$stage/bin/focus-block"
  else
    echo "Could not build the $other_arch slice; packaging a $arch app." >&2
    /bin/cp "$stage/bin/Focus-$arch" "$stage/bin/Focus"
    /bin/cp "$stage/bin/focus-block-$arch" "$stage/bin/focus-block"
  fi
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
/bin/cp "$project_dir/scripts/install-app.sh" "$app/Contents/Resources/install-app.sh"
chmod 755 "$app/Contents/Resources/install-app.sh"
/bin/cp "$stage/bin/Focus" "$app/Contents/MacOS/Focus"
/bin/cp "$stage/bin/focus-block" "$app/Contents/MacOS/focus-block"
chmod 755 "$app/Contents/MacOS/Focus" "$app/Contents/MacOS/focus-block"
xattr -cr "$app" 2>/dev/null || true
codesign --force --deep --sign - "$app"
codesign --verify --deep --strict "$app"

rm -rf "$app_dir/Focus.app"
/usr/bin/ditto "$app" "$app_dir/Focus.app"
echo "Wrote $app_dir/Focus.app"

if [ "$want_zip" -eq 1 ]; then
  bundle="$stage/zip"
  mkdir -p "$bundle"
  /usr/bin/ditto "$app" "$bundle/Focus.app"
  /bin/cp "$project_dir/scripts/install-app.sh" "$bundle/install-app.sh"
  chmod 755 "$bundle/install-app.sh"
  cat > "$bundle/How to open.txt" <<'EOF'
Open Focus.app.

If macOS says it cannot be opened:
1. Close that warning.
2. Right-click Focus.app.
3. Choose Open, then Open again.

Focus appears in the menu bar and starts at login. You do not need Homebrew, Xcode, or Terminal.

If right-click Open still fails, double-click "Install Focus.command".
EOF
  cat > "$bundle/Install Focus.command" <<'EOF'
#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
echo "Installing Focus…"
/usr/bin/xattr -cr "./Focus.app" 2>/dev/null || true
FOCUS_OPEN=1 /bin/bash ./install-app.sh "$(pwd)/Focus.app"
echo
echo "Focus is in the menu bar. You can close this window."
EOF
  chmod 755 "$bundle/Install Focus.command"
  rm -f "$app_dir/Focus.zip"
  COPYFILE_DISABLE=1 /usr/bin/ditto -c -k --norsrc "$bundle" "$app_dir/Focus.zip"
  (
    cd "$app_dir"
    /usr/bin/shasum -a 256 Focus.zip > Focus.zip.sha256
  )
  echo "Wrote $app_dir/Focus.zip"

  dmg="$stage/dmg"
  mkdir -p "$dmg"
  /usr/bin/ditto "$app" "$dmg/Focus.app"
  /bin/cp "$bundle/How to open.txt" "$dmg/How to open.txt"
  rm -f "$app_dir/Focus.dmg"
  /usr/bin/hdiutil create -volname "Focus" -srcfolder "$dmg" -ov -format UDZO "$app_dir/Focus.dmg" >/dev/null
  echo "Wrote $app_dir/Focus.dmg"
fi
