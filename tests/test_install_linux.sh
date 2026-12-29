#!/bin/bash
# Exercise file handling without a user manager or real credentials.
set -eu
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
export HOME="$WORK/test home"
export PATH="$WORK:$PATH"
CONF="$HOME/.config/utmwifi-autologin"

cat > "$WORK/systemctl" <<'EOF'
#!/bin/bash
if [ "$1" = --version ]; then echo 'systemd 256'; fi
EOF
cat > "$WORK/systemd-creds" <<'EOF'
#!/bin/bash
set -eu
[ "$1" = encrypt ] && [ "$2" = --user ] && [ "$4" = - ] || exit 1
if [ "${FAIL_PASS:-0}" = 1 ] && [ "$3" = --name=utm-pass ]; then exit 1; fi
cat > "$5"
EOF
chmod +x "$WORK/systemctl" "$WORK/systemd-creds"

printf 'TestUser\n  test password  \n' | bash "$ROOT/install-linux.sh"
test "$(cat "$CONF/utm-user.cred")" = testuser
test "$(cat "$CONF/utm-pass.cred")" = '  test password  '
echo 'PASS  password whitespace preserved'

if printf 'NewUser\nnew password\n' | FAIL_PASS=1 bash "$ROOT/install-linux.sh" --reset; then
    echo 'FAIL  encryption failure went unnoticed'; exit 1
fi
if printf 'NewUser\n\n' | bash "$ROOT/install-linux.sh" --reset; then
    echo 'FAIL  empty password was accepted'; exit 1
fi
test "$(cat "$CONF/utm-user.cred")" = testuser
test "$(cat "$CONF/utm-pass.cred")" = '  test password  '
echo 'PASS  failed reset preserves the previous pair'

# Model systemd's %h and $$ substitutions. Run one iteration with a stub login.
UNIT="$HOME/.config/systemd/user/utmwifi-autologin.service"
echo 'echo checked' > "$HOME/.local/share/utmwifi-autologin/utmwifi-login.sh"
loop=$(sed -n "s/^ExecStart=\/bin\/bash -c '\(.*\)'$/\1/p" "$UNIT" | sed 's/\$\$/\$/g; s/sleep 30/break/')
[[ "$loop" == *break* ]]
test "$(bash -c "${loop//%h/$HOME}")" = checked
echo 'PASS  service runs from a home with spaces'

touch "$CONF/keep"
bash "$ROOT/install-linux.sh" uninstall
test -f "$CONF/keep"
test ! -e "$CONF/utm-user.cred"
test ! -e "$CONF/utm-pass.cred"
echo 'PASS  uninstall leaves unrelated files alone'
