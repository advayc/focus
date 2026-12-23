#!/bin/bash
# Install a prebuilt Focus.app using only tools that ship with macOS.
# Usage: install-app.sh /path/to/Focus.app
set -euo pipefail

if [ "${1:-}" = "" ] || [ "${1:-}" = "-h" ] || [ "${1:-}" = "--help" ]; then
  echo "Usage: $0 /path/to/Focus.app" >&2
  exit 1
fi

source_app="$(cd "$(dirname "$1")" && pwd)/$(basename "$1")"
if [ ! -d "$source_app" ]; then
  echo "Focus.app not found at $source_app" >&2
  exit 1
fi

helper="$source_app/Contents/MacOS/Focus"
blocker="$source_app/Contents/MacOS/focus-block"
if [ ! -x "$helper" ] || [ ! -x "$blocker" ]; then
  echo "That folder is not a complete Focus.app (missing Focus or focus-block)." >&2
  exit 1
fi

if [ "$(uname -s)" != "Darwin" ]; then
  echo "Focus can only be installed on macOS." >&2
  exit 1
fi

data_dir="${FOCUS_DATA_DIR:-$HOME/Library/Application Support/Focus Ledger}"
agent_dir="${FOCUS_AGENT_DIR:-$HOME/Library/LaunchAgents}"
agent_path="$agent_dir/local.focusledger.tracker.plist"
app_path="$data_dir/Focus.app"
legacy_app="$data_dir/SelfControl Tracker Helper.app"
service="gui/$(id -u)/local.focusledger.tracker"
uid="$(id -u)"
lsregister="/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"

plist_escape() {
  printf '%s' "$1" | sed -e 's/&/\&amp;/g' -e 's/</\&lt;/g' -e 's/>/\&gt;/g'
}

stop_executable() {
  local executable="$1"
  /usr/bin/awk -v uid="$uid" -v prefix="$executable" '
    {
      pid = $1
      proc_uid = $2
      if (proc_uid != uid) next
      cmd = $0
      sub(/^[[:space:]]*[0-9]+[[:space:]]+[0-9]+[[:space:]]+/, "", cmd)
      if (cmd == prefix || index(cmd, prefix " ") == 1) print pid
    }
  ' < <(/bin/ps -ax -o pid=,uid=,command=) | while IFS= read -r pid; do
    kill "$pid" 2>/dev/null || true
  done
}

write_agent() {
  local executable="$1"
  local output="$2"
  cat > "$output" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key>
  <string>local.focusledger.tracker</string>
  <key>ProgramArguments</key>
  <array>
    <string>$(plist_escape "$executable")</string>
    <string>--background</string>
  </array>
  <key>RunAtLoad</key>
  <true/>
  <key>KeepAlive</key>
  <dict>
    <key>SuccessfulExit</key>
    <false/>
  </dict>
</dict>
</plist>
EOF
}

mkdir -p "$data_dir" "$agent_dir"
stage_dir="$(mktemp -d "$data_dir/.helper-install.XXXXXX")"
trap 'rm -rf "$stage_dir"' EXIT
staged_app="$stage_dir/Focus.app"

# Preserve the original signature and notarization ticket.
/usr/bin/ditto "$source_app" "$staged_app"
if ! codesign --verify --deep --strict "$staged_app" 2>/dev/null; then
  # Finder and some sync providers attach these attributes to otherwise valid bundles.
  # Preserve the download's quarantine and all signing metadata.
  /usr/bin/xattr -rd com.apple.FinderInfo "$staged_app" 2>/dev/null || true
  /usr/bin/xattr -rd com.apple.ResourceFork "$staged_app" 2>/dev/null || true
  codesign --verify --deep --strict "$staged_app"
fi

"$staged_app/Contents/MacOS/focus-block" self-test
"$staged_app/Contents/MacOS/Focus" --self-test >/dev/null

write_agent "$app_path/Contents/MacOS/Focus" "$stage_dir/new-agent.plist"
if [ -f "$agent_path" ]; then /bin/cp -p "$agent_path" "$stage_dir/previous-agent.plist"; fi

launchctl bootout "$service" 2>/dev/null || true
for _ in {1..50}; do
  if ! launchctl print "$service" >/dev/null 2>&1; then break; fi
  sleep 0.1
done
if launchctl print "$service" >/dev/null 2>&1; then
  echo "The previous Focus process did not stop; its installation was left unchanged." >&2
  exit 1
fi

stop_executable "$app_path/Contents/MacOS/Focus"
stop_executable "$legacy_app/Contents/MacOS/SelfControl Tracker Helper"
stop_executable "$source_app/Contents/MacOS/Focus"

backup_path=""
previous_app="$app_path"
if [ ! -e "$previous_app" ] && [ -e "$legacy_app" ]; then previous_app="$legacy_app"; fi
if [ -e "$previous_app" ]; then
  backup_path="$data_dir/Focus.backup-$(date +%Y%m%d%H%M%S)-$$.disabled"
  mv "$previous_app" "$backup_path"
fi
mv "$staged_app" "$app_path"
"$lsregister" -f "$app_path" >/dev/null 2>&1 || true
mv "$stage_dir/new-agent.plist" "$agent_path"

if ! launchctl bootstrap "gui/$uid" "$agent_path"; then
  echo "Could not start Focus; restoring the previous install." >&2
  rm -rf "$app_path"
  if [ -n "$backup_path" ]; then
    mv "$backup_path" "$previous_app"
    "$lsregister" -f "$previous_app" >/dev/null 2>&1 || true
  fi
  if [ -f "$stage_dir/previous-agent.plist" ]; then
    /bin/cp -p "$stage_dir/previous-agent.plist" "$agent_path"
    launchctl bootstrap "gui/$uid" "$agent_path" || true
  else
    rm -f "$agent_path"
  fi
  exit 1
fi

# Terminal installs also need a Finder entry after quitting from the Dock.
# Keep the managed bundle in place for the updater and leave existing apps alone.
if [ -z "${FOCUS_DATA_DIR:-}" ] && [ ! -e /Applications/Focus.app ] &&
   [ ! -e "$HOME/Applications/Focus.app" ] && [ ! -L "$HOME/Applications/Focus.app" ]; then
  mkdir -p "$HOME/Applications" && ln -s "$app_path" "$HOME/Applications/Focus.app" ||
    echo "Could not add a shortcut to ~/Applications." >&2
fi

if [ "${FOCUS_OPEN:-0}" = "1" ]; then
  /bin/sleep 0.4
  /usr/bin/open "$app_path" >/dev/null 2>&1 || true
fi

echo "Focus is installed and starts at login."
echo "Open it from the Dock or menu bar. macOS will ask for an administrator password the first time you start a block."
