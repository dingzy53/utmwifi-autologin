#!/bin/bash
# Install/uninstall test for install-macos.sh (run on a macOS CI machine).
# Installs with test credentials, checks the LaunchAgent and the Keychain item, then
# uninstalls and checks that everything is gone. Changes the current user's
# LaunchAgents and Keychain: meant for disposable CI machines.
# The captive-detection change is skipped (UTMWIFI_SKIP_CAPTIVE=1): restarting configd
# would drop the CI machine's network.
set -u

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
# Both launchd and the installer run the installed script. Keep the install
# test offline even when launchd starts with a fresh environment.
SOURCE=$(mktemp -d) || exit 1
trap 'rm -rf "$SOURCE"' EXIT
cp "$ROOT/install-macos.sh" "$SOURCE/" || exit 1
printf '#!/bin/bash\nexit 0\n' > "$SOURCE/utmwifi-login.sh"
LABEL="local.utmwifi.autologin"
PLIST="$HOME/Library/LaunchAgents/$LABEL.plist"
FAILED=0
check() {  # check "name" command...
    local name="$1"; shift
    if "$@" >/dev/null 2>&1; then echo "PASS  $name"; else echo "FAIL  $name"; FAILED=$((FAILED + 1)); fi
}

# security(1) asks for the password twice. The password has spaces, quotes and a backslash.
# shellcheck disable=SC2016  # the literal "$HOME" is part of the test password
PASSWORD='ci "sec\ret" $HOME'
printf 'CIUser\n%s\n%s\n' "$PASSWORD" "$PASSWORD" | UTMWIFI_SKIP_CAPTIVE=1 "$SOURCE/install-macos.sh"

check "LaunchAgent plist written"   test -f "$PLIST"
check "plist is valid"              plutil -lint "$PLIST"
check "script installed"            test -x "$HOME/.utmwifi/utmwifi-login.sh"
check "offline stub installed"      cmp "$SOURCE/utmwifi-login.sh" "$HOME/.utmwifi/utmwifi-login.sh"
check "LaunchAgent loaded"          launchctl print "gui/$(id -u)/$LABEL"
check "Keychain account lowercased" sh -c "security find-generic-password -s utmwifi-autologin | grep -q '\"acct\"<blob>=\"ciuser\"'"
check "Keychain password stored"    test "$(security find-generic-password -s utmwifi-autologin -w 2>/dev/null)" = "$PASSWORD"

touch "$HOME/.utmwifi/keep"
UTMWIFI_SKIP_CAPTIVE=1 "$ROOT/install-macos.sh" uninstall

check "uninstall removes plist"     test ! -e "$PLIST"
check "uninstall removes script"    test ! -e "$HOME/.utmwifi/utmwifi-login.sh"
check "uninstall keeps other files" test -e "$HOME/.utmwifi/keep"
rm -f "$HOME/.utmwifi/keep"
rmdir "$HOME/.utmwifi" 2>/dev/null || true
check "uninstall unloads agent"     sh -c "! launchctl print gui/$(id -u)/$LABEL"
check "uninstall removes Keychain"  sh -c "! security find-generic-password -s utmwifi-autologin"

echo
if [ "$FAILED" -eq 0 ]; then echo "All install tests passed."; else echo "$FAILED install test(s) failed."; fi
exit "$FAILED"
