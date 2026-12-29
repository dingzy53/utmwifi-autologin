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
cat > "$5"
EOF
chmod +x "$WORK/systemctl" "$WORK/systemd-creds"

printf 'TestUser\n  test password  \n' | bash "$ROOT/install-linux.sh"
test "$(cat "$CONF/utm-user.cred")" = testuser
test "$(cat "$CONF/utm-pass.cred")" = '  test password  '
echo 'PASS  password whitespace preserved'
