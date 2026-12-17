#!/usr/bin/env bash
set -euo pipefail

LABEL="com.local.sun-darkmode"
RAW_BASE_URL="${SUN_DARKMODE_RAW_URL:-https://raw.githubusercontent.com/IbrahimElSherbini/sun-darkmode/main}"

BIN_DIR="$HOME/.local/bin"
BIN_PATH="$BIN_DIR/sun-darkmode"
CONFIG_DIR="$HOME/.config/sun-darkmode"
CONFIG_PATH="$CONFIG_DIR/config.json"
LAUNCH_AGENTS_DIR="$HOME/Library/LaunchAgents"
PLIST_PATH="$LAUNCH_AGENTS_DIR/$LABEL.plist"

TMP_BIN=""
TMP_SRC=""
cleanup() {
    if [[ -n "$TMP_BIN" ]]; then rm -f "$TMP_BIN"; fi
    if [[ -n "$TMP_SRC" ]]; then rm -f "$TMP_SRC"; fi
}
trap cleanup EXIT

if ! command -v swiftc >/dev/null 2>&1; then
    echo "Error: swiftc not found. Install Apple's Command Line Tools first:" >&2
    echo "  xcode-select --install" >&2
    echo "Once that finishes, re-run this install command." >&2
    exit 1
fi

SRC=""
if [[ -n "${BASH_SOURCE[0]:-}" && -f "${BASH_SOURCE[0]}" ]]; then
    SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
    if [[ -f "$SCRIPT_DIR/sun-darkmode.swift" ]]; then
        SRC="$SCRIPT_DIR/sun-darkmode.swift"
    fi
fi

if [[ -z "$SRC" ]]; then
    if ! command -v curl >/dev/null 2>&1; then
        echo "Error: curl not found and sun-darkmode.swift is not in the current folder." >&2
        exit 1
    fi
    TMP_SRC="$(mktemp "${TMPDIR:-/tmp}/sun-darkmode.XXXXXX.swift")"
    echo "Downloading sun-darkmode.swift..."
    if ! curl -fsSL "$RAW_BASE_URL/sun-darkmode.swift" -o "$TMP_SRC"; then
        echo "Error: could not download sun-darkmode.swift from $RAW_BASE_URL" >&2
        exit 1
    fi
    SRC="$TMP_SRC"
fi

mkdir -p "$BIN_DIR" "$CONFIG_DIR" "$LAUNCH_AGENTS_DIR"

echo "Compiling sun-darkmode..."
TMP_BIN="$(mktemp "$BIN_DIR/.sun-darkmode.tmp.XXXXXX")"
swiftc -O "$SRC" -o "$TMP_BIN"
chmod 755 "$TMP_BIN"
mv -f "$TMP_BIN" "$BIN_PATH"
TMP_BIN=""
echo "Installed binary to $BIN_PATH"

if [[ ! -f "$CONFIG_PATH" ]]; then
    AUTO_LOCATE="false"
    CFG_LAT="null"
    CFG_LON="null"

    if [[ -t 1 && -r /dev/tty ]]; then
        echo ""
        printf "Auto-detect your city via HTTPS once a day? [Y/n] "
        read -r LOC_REPLY </dev/tty || LOC_REPLY="n"
        case "$LOC_REPLY" in
            ""|[Yy]|[Yy][Ee][Ss])
                AUTO_LOCATE="true"
                ;;
            *)
                AUTO_LOCATE="false"
                printf "Optional: enter 'latitude, longitude' (or press Enter to estimate from timezone): "
                read -r COORD_REPLY </dev/tty || COORD_REPLY=""
                if [[ -n "$COORD_REPLY" ]]; then
                    if [[ "$COORD_REPLY" =~ ^[[:space:]]*(-?[0-9]+(\.[0-9]+)?)[[:space:]]*,[[:space:]]*(-?[0-9]+(\.[0-9]+)?)[[:space:]]*$ ]]; then
                        RAW_LAT="${BASH_REMATCH[1]}"
                        RAW_LON="${BASH_REMATCH[3]}"
                        if awk -v lat="$RAW_LAT" -v lon="$RAW_LON" 'BEGIN { exit !(lat >= -90 && lat <= 90 && lon >= -180 && lon <= 180) }'; then
                            CFG_LAT="$RAW_LAT"
                            CFG_LON="$RAW_LON"
                        else
                            echo "Coordinates out of range; using timezone estimate instead (you can edit $CONFIG_PATH anytime)."
                        fi
                    else
                        echo "Could not parse coordinates; using timezone estimate instead (you can edit $CONFIG_PATH anytime)."
                    fi
                fi
                ;;
        esac
    fi

    cat > "$CONFIG_PATH" <<EOF
{
  "latitude": $CFG_LAT,
  "longitude": $CFG_LON,
  "auto_locate_via_ip": $AUTO_LOCATE,
  "sunrise_offset_minutes": 0,
  "sunset_offset_minutes": 0
}
EOF
    echo "Created config at $CONFIG_PATH"
else
    echo "Keeping existing config at $CONFIG_PATH"
fi

xml_escape() {
    local s="$1"
    s="${s//&/&amp;}"
    s="${s//</&lt;}"
    s="${s//>/&gt;}"
    printf '%s' "$s"
}

ESCAPED_BIN_PATH="$(xml_escape "$BIN_PATH")"

cat > "$PLIST_PATH" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>$LABEL</string>
    <key>ProgramArguments</key>
    <array>
        <string>$ESCAPED_BIN_PATH</string>
    </array>
    <key>StartCalendarInterval</key>
    <array>
        <dict><key>Minute</key><integer>0</integer></dict>
        <dict><key>Minute</key><integer>5</integer></dict>
        <dict><key>Minute</key><integer>10</integer></dict>
        <dict><key>Minute</key><integer>15</integer></dict>
        <dict><key>Minute</key><integer>20</integer></dict>
        <dict><key>Minute</key><integer>25</integer></dict>
        <dict><key>Minute</key><integer>30</integer></dict>
        <dict><key>Minute</key><integer>35</integer></dict>
        <dict><key>Minute</key><integer>40</integer></dict>
        <dict><key>Minute</key><integer>45</integer></dict>
        <dict><key>Minute</key><integer>50</integer></dict>
        <dict><key>Minute</key><integer>55</integer></dict>
    </array>
    <key>RunAtLoad</key>
    <true/>
    <key>LimitLoadToSessionType</key>
    <string>Aqua</string>
</dict>
</plist>
EOF

plutil -lint "$PLIST_PATH" >/dev/null
echo "Wrote background schedule to $PLIST_PATH"

UID_NUM="$(id -u)"
launchctl bootout "gui/$UID_NUM/$LABEL" 2>/dev/null || true

# Run once synchronously so initial IP lookup and appearance sync finish before printing --status.
"$BIN_PATH" --run >/dev/null || true

launchctl bootstrap "gui/$UID_NUM" "$PLIST_PATH"
echo "Loaded LaunchAgent ($LABEL - runs on login, every 5 minutes, and right on wake)."

echo ""
"$BIN_PATH" --status

case ":$PATH:" in
    *":$BIN_DIR:"*)
        echo ""
        echo "Tip: just type 'sun-darkmode' in Terminal anytime to open the interactive menu."
        ;;
    *)
        SHELL_RC="$HOME/.zshrc"
        if [[ "${SHELL:-}" == */bash ]]; then
            SHELL_RC="$HOME/.bash_profile"
        fi
        echo ""
        if [[ -f "$SHELL_RC" ]] && grep -Fq '.local/bin' "$SHELL_RC"; then
            echo "Shortcut is already in $SHELL_RC."
            echo "Open a new Terminal (or run: source \"$SHELL_RC\") and just type 'sun-darkmode'."
        elif [[ -t 1 && -r /dev/tty ]]; then
            printf "Add 'sun-darkmode' shortcut to Terminal so you don't need the full path? [Y/n] "
            read -r REPLY </dev/tty || REPLY="n"
            case "$REPLY" in
                ""|[Yy]|[Yy][Ee][Ss])
                    {
                        echo ""
                        echo "# sun-darkmode"
                        echo 'export PATH="$HOME/.local/bin:$PATH"'
                    } >> "$SHELL_RC"
                    echo "Added to $SHELL_RC!"
                    echo "Open a new Terminal (or run: source \"$SHELL_RC\") and just type 'sun-darkmode'."
                    ;;
                *)
                    echo "Skipped. Run '$BIN_PATH' anytime to open the interactive menu."
                    echo "Or add the shortcut later with:"
                    echo "  echo 'export PATH=\"\$HOME/.local/bin:\$PATH\"' >> \"$SHELL_RC\" && source \"$SHELL_RC\""
                    ;;
            esac
        else
            echo "Tip: run '$BIN_PATH' in Terminal anytime to open the interactive menu."
            echo "Optional: to type 'sun-darkmode' instead of '$BIN_PATH', run:"
            echo "  echo 'export PATH=\"\$HOME/.local/bin:\$PATH\"' >> \"$SHELL_RC\" && source \"$SHELL_RC\""
        fi
        ;;
esac
