#!/bin/bash
# Install UTMWiFi auto-login on macOS (user LaunchAgent; sudo only to turn off captive detection).
# Usage:  ./install-macos.sh            install / update
#         ./install-macos.sh uninstall  remove everything (and re-enable captive detection)
set -eu

LABEL="local.utmwifi.autologin"
KC_SERVICE="utmwifi-autologin"
DEST="$HOME/.utmwifi"          # not in Documents/Desktop/Downloads: launchd is blocked there
PLIST="$HOME/Library/LaunchAgents/$LABEL.plist"
LOG="$HOME/Library/Logs/utmwifi-autologin.log"
HERE="$(cd "$(dirname "$0")" && pwd)"

[ "$(uname)" = Darwin ] || { echo "This installer is for macOS."; exit 1; }

if [ -L "$DEST" ]; then
    echo "Refusing to modify a linked $DEST directory." >&2
    exit 1
fi

if [ "${1:-}" = uninstall ]; then
    launchctl bootout "gui/$(id -u)/$LABEL" 2>/dev/null || true
    rm -f "$PLIST" "$DEST/utmwifi-login.sh"
    rmdir "$DEST" 2>/dev/null || true
    security delete-generic-password -s "$KC_SERVICE" >/dev/null 2>&1 || true
    if [ "${UTMWIFI_SKIP_CAPTIVE:-0}" != 1 ]; then
        echo "Re-enabling macOS captive portal detection (sudo)..."
        sudo defaults delete /Library/Preferences/SystemConfiguration/com.apple.captive.control Active 2>/dev/null || true
        sudo killall configd || true
    fi
    echo "Removed. (Log left at $LOG)"
    exit 0
fi

for file in "$PLIST" "$DEST/utmwifi-login.sh"; do
    if [ -L "$file" ] || { [ -e "$file" ] && [ ! -f "$file" ]; }; then
        echo "Refusing to replace a linked or non-regular file: $file" >&2
        exit 1
    fi
done

# Credentials -> login Keychain. /usr/bin/security is allowed to read it without a prompt.
# A trailing -w makes `security` prompt for the password itself, so it never appears
# in a process's arguments.
read -r -p "UTMID: " user
security add-generic-password -U -s "$KC_SERVICE" -a "$(printf '%s' "$user" | tr '[:upper:]' '[:lower:]')" \
    -T /usr/bin/security -w

# macOS ranks a captive Wi-Fi "Never" (no default route, no DNS for normal apps)
# until you log in through its popup. Turn that off so this script can reach the portal.
# UTMWIFI_SKIP_CAPTIVE=1 skips this (CI only: restarting configd drops the runner's network).
if [ "${UTMWIFI_SKIP_CAPTIVE:-0}" != 1 ]; then
    echo "Disabling macOS captive portal detection (needs sudo)..."
    sudo defaults write /Library/Preferences/SystemConfiguration/com.apple.captive.control Active -bool false
    sudo killall configd || true
fi

mkdir -p "$DEST" "$HOME/Library/LaunchAgents" "$HOME/Library/Logs"
install -m 755 "$HERE/utmwifi-login.sh" "$DEST/utmwifi-login.sh"

xml_text() { printf '%s' "$1" | sed 's/&/\&amp;/g; s/</\&lt;/g; s/>/\&gt;/g'; }
# Replace the directory entry only after writing the complete plist. Other hard links stay intact.
(
    tmp=$(mktemp "$PLIST.XXXXXX")
    trap 'rm -f "$tmp"' EXIT
    cat > "$tmp" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key><string>$LABEL</string>
    <key>ProgramArguments</key>
    <array>
        <string>/bin/bash</string>
        <string>$(xml_text "$DEST")/utmwifi-login.sh</string>
    </array>
    <key>StartInterval</key><integer>30</integer>
    <key>RunAtLoad</key><true/>
    <key>WatchPaths</key>
    <array><string>/Library/Preferences/SystemConfiguration</string></array>
    <key>ThrottleInterval</key><integer>10</integer>
    <key>ProcessType</key><string>Background</string>
    <key>StandardOutPath</key><string>$(xml_text "$LOG")</string>
    <key>StandardErrorPath</key><string>$(xml_text "$LOG")</string>
</dict>
</plist>
EOF
    mv -f "$tmp" "$PLIST"
)

launchctl bootout "gui/$(id -u)/$LABEL" 2>/dev/null || true
launchctl bootstrap "gui/$(id -u)" "$PLIST"
echo "Installed. Checking now..."
/bin/bash "$DEST/utmwifi-login.sh" -v || true
echo "Status:  launchctl print gui/$(id -u)/$LABEL | grep -E 'state|last exit'"
echo "Log:     tail -f $LOG"
