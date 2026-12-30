#!/bin/bash
# Install UTMWiFi auto-login on Linux as a systemd *user* service (no sudo).
#
# Usage:  ./install-linux.sh             install or update (asks for UTMID + password
#                                        only if no credentials are stored yet)
#         ./install-linux.sh --reset     install and ask for credentials again
#         ./install-linux.sh uninstall   stop, disable, remove unit, script and credentials
#
# Installed files:
#   script       ~/.local/share/utmwifi-autologin/utmwifi-login.sh
#   credentials  ~/.config/utmwifi-autologin/utm-{user,pass}.cred
#                (systemd-creds --user: encrypted with this host's key/TPM, readable
#                 only by this user on this machine)
#   unit         ~/.config/systemd/user/utmwifi-autologin.service
#   logs         journalctl --user -u utmwifi-autologin
#
# Requires systemd >= 256 (for `systemd-creds --user`). To keep it running while you
# are logged out:  loginctl enable-linger "$USER"
set -eu

NAME="utmwifi-autologin"
HERE="$(cd "$(dirname "$0")" && pwd)"
DEST="$HOME/.local/share/$NAME"
CONF="$HOME/.config/$NAME"
UNIT="$HOME/.config/systemd/user/$NAME.service"

if [ -L "$DEST" ] || [ -L "$CONF" ]; then
    echo "Refusing to modify a linked $NAME application or credential directory." >&2
    exit 1
fi

if [ "${1:-}" = uninstall ]; then
    systemctl --user disable --now "$NAME.service" 2>/dev/null || true
    rm -f "$UNIT" "$DEST/utmwifi-login.sh" "$CONF/utm-user.cred" "$CONF/utm-pass.cred"
    rmdir "$DEST" "$CONF" 2>/dev/null || true
    systemctl --user daemon-reload
    echo "Removed service, script and credentials."
    exit 0
fi

# Check both credential destinations before moving either half of a reset.
for file in "$UNIT" "$DEST/utmwifi-login.sh" "$CONF/utm-user.cred" "$CONF/utm-pass.cred"; do
    if [ -L "$file" ] || { [ -e "$file" ] && [ ! -f "$file" ]; }; then
        echo "Refusing to replace a linked or non-regular file: $file" >&2
        exit 1
    fi
done

sdver="$(systemctl --version 2>/dev/null | awk 'NR==1 {print $2}')"
if [ -z "$sdver" ] || [ "${sdver%%.*}" -lt 256 ] 2>/dev/null; then
    echo "systemd ${sdver:-not found}: need systemd >= 256 for 'systemd-creds --user'." >&2
    exit 1
fi

mkdir -p "$DEST" "$CONF" "$(dirname "$UNIT")"
chmod 700 "$CONF"
if [ "$HERE" != "$DEST" ]; then
    install -m 755 "$HERE/utmwifi-login.sh" "$DEST/utmwifi-login.sh"
fi

if [ "${1:-}" = --reset ] || [ ! -s "$CONF/utm-user.cred" ] || [ ! -s "$CONF/utm-pass.cred" ]; then
    read -r -p "UTMID: " user
    IFS= read -r -s -p "Password: " pass; echo
    if [ -z "$user" ] || [ -z "$pass" ]; then
        echo "UTMID and password must not be empty." >&2
        exit 1
    fi
    # Finish both encryptions before replacing either stored credential.
    staged=$(mktemp -d "$CONF/.reset.XXXXXX")
    trap 'rm -rf "$staged"' EXIT
    printf '%s' "$user" | tr '[:upper:]' '[:lower:]' \
        | systemd-creds encrypt --user --name=utm-user - "$staged/utm-user.cred"
    printf '%s' "$pass" | systemd-creds encrypt --user --name=utm-pass - "$staged/utm-pass.cred"
    unset pass
    chmod 600 "$staged"/*.cred
    mv -f "$staged"/*.cred "$CONF/"
else
    echo "Keeping stored credentials (use --reset to change them)."
fi

# Replace the directory entry only after writing the complete unit. Other hard links stay intact.
(
    tmp=$(mktemp "$UNIT.XXXXXX")
    trap 'rm -f "$tmp"' EXIT
    cat > "$tmp" <<EOF
[Unit]
Description=UTMWiFi captive-portal auto-login (checks every 30 s)
ConditionPathExists=%h/.config/$NAME/utm-pass.cred
StartLimitIntervalSec=0

[Service]
Type=simple
LoadCredentialEncrypted=utm-user:%h/.config/$NAME/utm-user.cred
LoadCredentialEncrypted=utm-pass:%h/.config/$NAME/utm-pass.cred
# A loop instead of a 30 s timer: a timer would add "Started/Finished" journal lines every run.
ExecStart=/bin/bash -c 'while :; do /bin/bash "\$\$HOME/.local/share/$NAME/utmwifi-login.sh"; sleep 30; done'
Restart=always
RestartSec=10
Nice=10

[Install]
WantedBy=default.target
EOF
    chmod 644 "$tmp"
    mv -f "$tmp" "$UNIT"
)

systemctl --user daemon-reload
systemctl --user enable "$NAME.service"
systemctl --user restart "$NAME.service"
sleep 2
systemctl --user --no-pager status "$NAME.service" | head -n 5
echo "Logs:  journalctl --user -u $NAME -f"
