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

for kind in directory link; do
    home=$(mktemp -d "$WORK/bad-cred.XXXXXX")
    conf="$home/.config/utmwifi-autologin"
    mkdir -p "$conf" "$home/other"
    printf keep > "$conf/utm-user.cred"
    if [ "$kind" = directory ]; then
        mkdir "$conf/utm-pass.cred"
    else
        ln -s "$home/other" "$conf/utm-pass.cred"
    fi
    if printf 'NewUser\nnew password\n' | HOME="$home" bash "$ROOT/install-linux.sh" --reset >/dev/null 2>&1; then
        echo "FAIL  accepted a $kind as a password file"; exit 1
    fi
    test "$(cat "$conf/utm-user.cred")" = keep || { echo 'FAIL  reset changed just the user'; exit 1; }
done
echo 'PASS  invalid credential paths leave the other credential untouched'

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

# Generate the macOS plist on Linux. Stub every platform command and the login.
export HOME="$WORK/test & <home>" UTMWIFI_SKIP_CAPTIVE=1
cp "$ROOT/install-macos.sh" "$WORK/"
printf '#!/bin/bash\necho Darwin\n' > "$WORK/uname"
for stub in security launchctl utmwifi-login.sh; do
    printf '#!/bin/bash\nexit 0\n' > "$WORK/$stub"
    chmod +x "$WORK/$stub"
done
chmod +x "$WORK/uname"
printf 'TestUser\n' | bash "$WORK/install-macos.sh"
python3 -I - <<'PY'
import plistlib
from pathlib import Path
home = Path.home()
agent = plistlib.loads((home / "Library/LaunchAgents/local.utmwifi.autologin.plist").read_bytes())
assert agent["ProgramArguments"] == ["/bin/bash", str(home / ".utmwifi/utmwifi-login.sh")]
assert agent["StandardOutPath"] == agent["StandardErrorPath"] == str(home / "Library/Logs/utmwifi-autologin.log")
print("PASS  plist preserves paths containing XML characters")
PY

check_linked_folder() {
    local installer="$1" folder="$2" file="$3"
    local home
    home=$(mktemp -d "$WORK/linked.XXXXXX")
    mkdir -p "$(dirname "$home/$folder")" "$home/other"
    chmod 755 "$home/other"
    printf keep > "$home/other/$file"
    ln -s "$home/other" "$home/$folder"
    if printf 'TestUser\ntest\n' | HOME="$home" bash "$installer" >/dev/null 2>&1; then
        echo "FAIL  installed through $folder link"; exit 1
    fi
    if HOME="$home" bash "$installer" uninstall >/dev/null 2>&1; then
        echo "FAIL  uninstalled through $folder link"; exit 1
    fi
    test "$(cat "$home/other/$file")" = keep
    test "$(stat -c %a "$home/other")" = 755
}
check_linked_folder "$ROOT/install-linux.sh" .local/share/utmwifi-autologin utmwifi-login.sh
check_linked_folder "$ROOT/install-linux.sh" .config/utmwifi-autologin utm-pass.cred
check_linked_folder "$WORK/install-macos.sh" .utmwifi utmwifi-login.sh
echo 'PASS  install and uninstall refuse linked application and credential folders'

check_script_destination() {
    local installer="$1" folder="$2" home
    home=$(mktemp -d "$WORK/script.XXXXXX")
    mkdir -p "$home/$folder" "$home/other"
    printf keep > "$home/other/utmwifi-login.sh"
    ln -s "$home/other" "$home/$folder/utmwifi-login.sh"
    if printf 'TestUser\ntest\n' | HOME="$home" bash "$installer" >/dev/null 2>&1; then
        echo 'FAIL  installed inside a linked directory named like the login script'; exit 1
    fi
    test "$(cat "$home/other/utmwifi-login.sh")" = keep
}
check_script_destination "$ROOT/install-linux.sh" .local/share/utmwifi-autologin
check_script_destination "$WORK/install-macos.sh" .utmwifi
echo 'PASS  the login script cannot redirect installation to another directory'

check_service_file() {
    local installer="$1" file="$2" home kind
    for kind in symbolic hard; do
        home=$(mktemp -d "$WORK/service.XXXXXX")
        mkdir -p "$(dirname "$home/$file")"
        printf keep > "$home/other"
        if [ "$kind" = symbolic ]; then
            ln -s "$home/other" "$home/$file"
            if printf 'TestUser\ntest\n' | HOME="$home" bash "$installer" >/dev/null 2>&1; then
                echo "FAIL  replaced linked $file"; exit 1
            fi
            test -L "$home/$file"
        else
            ln "$home/other" "$home/$file"
            printf 'TestUser\ntest\n' | HOME="$home" bash "$installer" >/dev/null
            grep -q 'utmwifi-login.sh' "$home/$file"
        fi
        test "$(cat "$home/other")" = keep
    done
}
check_service_file "$ROOT/install-linux.sh" .config/systemd/user/utmwifi-autologin.service
check_service_file "$WORK/install-macos.sh" Library/LaunchAgents/local.utmwifi.autologin.plist
echo 'PASS  installing a service file never overwrites a link target'

# Exercise release file handling only in a temporary copy of the package inputs.
pkg="$WORK/release checkout"
mkdir -p "$pkg/scripts" "$pkg/build" "$pkg/dist" "$pkg/windows"
cp "$ROOT/scripts/package.sh" "$pkg/scripts/"
cp "$ROOT/utmwifi-login.sh" "$ROOT/install-linux.sh" "$ROOT/install-macos.sh" "$ROOT/README.md" "$ROOT/LICENSE" "$pkg/"
cp "$ROOT/windows/utmwifi-login.ps1" "$ROOT/windows/install-windows.ps1" "$pkg/windows/"
cd "$pkg"
touch dist/keep
for version in 'vnext/../../outside' 'v1;other' "v\$(invalid)"; do
    if bash scripts/package.sh "$version" >/dev/null 2>&1; then
        echo 'FAIL  unsafe version accepted'; exit 1
    fi
    test ! -e outside-linux
    test -f dist/keep
done
echo 'PASS  reject unsafe release versions before touching build outputs'

# A failed build must keep the previous archives and unrelated files in both directories.
touch build/keep
archive=dist/utmwifi-autologin-v1.0.0-linux.tar.gz
printf old > "$archive"
mkdir fail
printf '#!/bin/bash\nexit 1\n' > fail/zip
chmod +x fail/zip
if PATH="$pkg/fail:$PATH" bash scripts/package.sh v1.0.0 >/dev/null 2>&1; then
    echo 'FAIL  zip failure went unnoticed'; exit 1
fi
test "$(cat "$archive")" = old
test -f dist/keep
test -f build/keep
bash scripts/package.sh v1.0.0 >/dev/null
test -f dist/keep
test -f build/keep
test -s build/release-notes.md
(cd dist && sha256sum -c SHA256SUMS.txt >/dev/null)
test "$(wc -l < dist/SHA256SUMS.txt)" -eq 3
echo 'PASS  package only this release and preserve old outputs on build failure'
