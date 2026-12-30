#!/bin/bash
# End-to-end tests of utmwifi-login.sh against tests/mock_portal.py.
# Runs on Linux and macOS; needs bash, curl and python3. Sends nothing to the real portal.
#
# Usage: tests/test_unix.sh
set -u

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SCRIPT="$ROOT/utmwifi-login.sh"
MOCK="$ROOT/tests/mock_portal.py"
PORT="${MOCK_PORT:-18765}"
BASE="http://127.0.0.1:$PORT"
# A password with characters that break naive quoting or URL encoding.
# shellcheck disable=SC2016  # the literal "$HOME" is part of the test password
PASSWORD='p"a\ss wörd&=+%密码 $HOME'

WORK="$(mktemp -d)"
MOCK_PID=""
# shellcheck disable=SC2329  # called by the EXIT trap
cleanup() { [ -n "$MOCK_PID" ] && kill "$MOCK_PID" 2>/dev/null; rm -rf "$WORK"; }
trap cleanup EXIT

FAILED=0
pass() { printf 'PASS  %s\n' "$1"; }
fail() { printf 'FAIL  %s\n' "$1"; FAILED=$((FAILED + 1)); }

start_mock() {   # start_mock [extra args...]
    stop_mock
    MOCK_PASSWORD="$PASSWORD" python3 -I "$MOCK" "$PORT" "$@" & MOCK_PID=$!
    for _ in $(seq 1 50); do
        curl -s -o /dev/null "$BASE/_posts" && return 0
        sleep 0.1
    done
    echo "mock portal did not start" >&2; exit 1
}
stop_mock() {
    if [ -n "$MOCK_PID" ]; then kill "$MOCK_PID" 2>/dev/null; wait "$MOCK_PID" 2>/dev/null; MOCK_PID=""; fi
}
posts() { curl -s "$BASE/_posts"; }

# run_script [env assignments...]: runs one check with a fresh log, prints its stderr.
run_script() {
    rm -f "$WORK/log"
    env PROBE="$BASE/hotspot-detect.html" LOG="$WORK/log" TMPDIR="$WORK" XDG_RUNTIME_DIR="$WORK" \
        UTM_USER="TestUser" UTM_PASS="$PASSWORD" \
        UTMWIFI_ACTION_PATTERN="^http://127\.0\.0\.1:$PORT/" \
        UTMWIFI_SETTLE_DELAY=0 UTMWIFI_RETRY_DELAY=0 \
        "$@" bash "$SCRIPT" -v 2>&1
}

# --- 1. already online: no login attempt ------------------------------------
start_mock --logged-in
out="$(run_script)"
if printf '%s' "$out" | grep -q 'online, nothing to do' && [ "$(posts)" = "[]" ]; then
    pass "online: does nothing"
else
    fail "online: does nothing"; printf '%s\n' "$out"
fi

# --- 2. captive: logs in with the right fields --------------------------------
start_mock
run_script >/dev/null
if grep -q 'logged in as testuser (attempt 1' "$WORK/log"; then
    pass "captive: logs in"
else
    fail "captive: logs in"; cat "$WORK/log"
fi
if posts | python3 -I -c '
import json, sys
p = json.load(sys.stdin)
assert len(p) == 1, p
f = p[0]
assert f["username"] == "testuser", f["username"]
assert f["password"] == sys.argv[1], repr(f["password"])
want = {"sip": "sz.example.test", "mac": "00:11:22:33:44:55", "uip": "192.0.2.10",
        "client_mac": "66:77:88:99:AA:BB", "dn": "sz.example.test",
        "url": "http://captive.apple.com/hotspot-detect.html?a=1&b=2&q=O\x27Brien&quot;", "ssid": "UTMWiFi"}
for k, v in want.items():
    assert f.get(k) == v, (k, f.get(k))
' "$PASSWORD"; then
    pass "captive: username lowercased, password and hidden fields intact"
else
    fail "captive: username lowercased, password and hidden fields intact"
fi

# A 307 would replay the password at the redirect target. A user's curlrc may
# also turn on redirect following even if the script doesn't ask for it.
start_mock --redirect-307
echo location > "$WORK/.curlrc"
run_script CURL_HOME="$WORK" >/dev/null
if [ "$(posts | python3 -I -c 'import json,sys; print(len(json.load(sys.stdin)))')" = 1 ] &&
   grep -q 'logged in as testuser' "$WORK/log"; then
    pass "redirect: password posted only to the form action"
else
    fail "redirect: password posted only to the form action"
fi

start_mock --action "$BASE/SubscriberPortal/hotspotlogin?field=[1-2]"
run_script >/dev/null
if [ "$(posts | python3 -I -c 'import json,sys; print(len(json.load(sys.stdin)))')" = 1 ]; then
    pass "literal URL: no expansion into multiple login requests"
else
    fail "literal URL: no expansion into multiple login requests"
fi

# --- 3. wrong password: three attempts, failure logged ------------------------
start_mock
out="$(run_script UTM_PASS=wrong)"
n="$(posts | python3 -I -c 'import json,sys; print(len(json.load(sys.stdin)))')"
if [ "$n" = 3 ] && grep -q 'login attempt 3 failed (response 200)' "$WORK/log"; then
    pass "wrong password: 3 attempts, status logged"
else
    fail "wrong password: 3 attempts, status logged (posts=$n)"; cat "$WORK/log"
fi
if grep -Eq 'password=wrong|[?&]mac=|[?&]uip=' "$WORK/log"; then
    fail "logs omit session parameters and reflected form data"
else
    pass "logs omit session parameters and reflected form data"
fi

# --- 4. form action outside the allowed pattern: password not sent -----------
start_mock --action "https://evil.example.com/SubscriberPortal/hotspotlogin"
run_script >/dev/null
if grep -q "refusing to send password" "$WORK/log" && [ "$(posts)" = "[]" ]; then
    pass "foreign form action: refuses, sends nothing"
else
    fail "foreign form action: refuses, sends nothing"; cat "$WORK/log"
fi

# --- 5. default pattern refuses a non-utm.my action ---------------------------
start_mock
rm -f "$WORK/log"
env PROBE="$BASE/hotspot-detect.html" LOG="$WORK/log" TMPDIR="$WORK" XDG_RUNTIME_DIR="$WORK" \
    UTM_USER=x UTM_PASS=y bash "$SCRIPT" >/dev/null 2>&1
if grep -q "refusing to send password" "$WORK/log" && [ "$(posts)" = "[]" ]; then
    pass "default pattern: only https://*.utm.my is allowed"
else
    fail "default pattern: only https://*.utm.my is allowed"; cat "$WORK/log"
fi

printf '%s' testuser > "$WORK/utm-user"
printf '%s' "$PASSWORD" > "$WORK/utm-pass"
run_script UTM_USER= UTM_PASS= CREDENTIALS_DIRECTORY="$WORK" >/dev/null
if grep -q 'refusing to send password' "$WORK/log" && [ "$(posts)" = "[]" ]; then
    pass "test pattern cannot authorize stored credentials"
else
    fail "test pattern cannot authorize stored credentials"
fi

# --- 6. dry run sends nothing -------------------------------------------------
start_mock
out="$(run_script DRY_RUN=1)"
if printf '%s' "$out" | grep -q "DRY RUN: would POST to $BASE/SubscriberPortal/hotspotlogin" \
   && printf '%s' "$out" | grep -q 'ssid=UTMWiFi' && [ "$(posts)" = "[]" ]; then
    pass "dry run: parses, sends nothing"
else
    fail "dry run: parses, sends nothing"; printf '%s\n' "$out"
fi

# --- 7. unreachable probe: the same failure is logged once --------------------
# The port changes each time so the curl messages differ only in numbers, as
# timings ("after 2008 ms") do in real use.
stop_mock
rm -f "$WORK/log" "$WORK"/utmwifi-autologin.*.last
for port in 1 2 3; do
    env PROBE="http://127.0.0.1:$port/" LOG="$WORK/log" TMPDIR="$WORK" XDG_RUNTIME_DIR="$WORK" \
        bash "$SCRIPT" >/dev/null 2>&1
done
n="$(grep -c 'probe failed' "$WORK/log" 2>/dev/null || echo 0)"
if [ "$n" = 1 ]; then
    pass "unreachable: repeated failure logged once"
else
    fail "unreachable: repeated failure logged once (got $n)"; cat "$WORK/log" 2>/dev/null
fi

printf '%s' unchanged > "$WORK/unrelated"
ln -sf "$WORK/unrelated" "$WORK/utmwifi-autologin.$(id -u).last"
run_script PROBE=http://127.0.0.1:1/ >/dev/null
if [ "$(cat "$WORK/unrelated")" = unchanged ]; then
    pass "failure cache leaves symlink targets alone"
else
    fail "failure cache leaves symlink targets alone"
fi

# Pre-existing log links must never redirect the rotation or a new log entry.
printf '%s' unchanged > "$WORK/original"
ln -s "$WORK/original" "$WORK/rotate.tmp"
python3 -I -c 'print(("record " * 75 + "\n") * 2100, end="")' > "$WORK/rotate"
env PROBE=http://127.0.0.1:1/ LOG="$WORK/rotate" TMPDIR="$WORK" XDG_RUNTIME_DIR="$WORK" \
    bash "$SCRIPT" -v >/dev/null 2>&1
if [ ! -L "$WORK/rotate" ] && [ "$(grep -c '^record ' "$WORK/rotate")" -eq 2000 ] \
   && grep -q 'probe failed' "$WORK/rotate" && [ "$(cat "$WORK/original")" = unchanged ]; then
    pass "rotation keeps the last 2000 lines and leaves existing links alone"
else
    fail "rotation changed a linked file or failed to trim the log"
fi

printf '%s' unchanged > "$WORK/other"
ln -s "$WORK/other" "$WORK/linked-log"
env PROBE=http://127.0.0.1:1/ LOG="$WORK/linked-log" TMPDIR="$WORK" XDG_RUNTIME_DIR="$WORK" \
    bash "$SCRIPT" -v >/dev/null 2>&1
if [ "$(cat "$WORK/other")" = unchanged ]; then
    pass "logging leaves symlink targets alone"
else
    fail "logging followed a symlink"
fi

echo
if [ "$FAILED" -eq 0 ]; then echo "All tests passed."; else echo "$FAILED test(s) failed."; fi
exit "$FAILED"
