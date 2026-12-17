#!/usr/bin/env bash
set -euo pipefail

LABEL="com.local.sun-darkmode"
BIN_PATH="$HOME/.local/bin/sun-darkmode"
CONFIG_DIR="$HOME/.config/sun-darkmode"
STATE_DIR="$HOME/Library/Application Support/sun-darkmode"
PLIST_PATH="$HOME/Library/LaunchAgents/$LABEL.plist"

UID_NUM="$(id -u)"
if launchctl bootout "gui/$UID_NUM/$LABEL" 2>/dev/null; then
    echo "Unloaded background schedule ($LABEL)."
fi

remove_if_exists() {
    local label="$1"
    local path="$2"
    if [[ -e "$path" || -L "$path" ]]; then
        rm -rf "$path"
        echo "Removed $label: $path"
    fi
}

remove_if_exists "schedule plist" "$PLIST_PATH"
remove_if_exists "state directory" "$STATE_DIR"
remove_if_exists "config directory" "$CONFIG_DIR"
remove_if_exists "binary" "$BIN_PATH"

echo "sun-darkmode uninstalled cleanly. Night Shift settings were not touched."
echo "To return to Apple's automatic appearance schedule, go to System Settings -> Appearance and select Auto."
