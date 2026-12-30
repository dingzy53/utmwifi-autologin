#!/bin/bash
# utmwifi-login.sh: UTMWiFi captive-portal auto-login for macOS and Linux.
#
# Run it every ~30 s (launchd on macOS, a systemd user service on Linux; see the
# installers). Each run: if http://captive.apple.com/hotspot-detect.html returns
# "Success", exit. Otherwise follow the captive redirect to the portal page, read
# the login form, and POST the credentials. See README.md for details.
#
# Credentials, first match wins:
#   UTM_USER / UTM_PASS env vars (testing)
#   $CREDENTIALS_DIRECTORY/utm-user, utm-pass (systemd LoadCredentialEncrypted=)
#   macOS login Keychain, service "utmwifi-autologin"
#
# Logs: macOS -> ~/Library/Logs/utmwifi-autologin.log; Linux -> stderr (journald).
#
# Dry run (sends nothing):
#   DRY_RUN=1 UTM_USER=x UTM_PASS=y PROBE='https://wifi.utm.my/?sip=1' ./utmwifi-login.sh -v
#
# Test-only overrides (see README, Development): UTMWIFI_ACTION_PATTERN, UTMWIFI_SETTLE_DELAY,
# UTMWIFI_RETRY_DELAY.

set -u
PATH=/usr/bin:/bin:/usr/sbin:/sbin

KC_SERVICE="utmwifi-autologin"
PROBE="${PROBE:-http://captive.apple.com/hotspot-detect.html}"
# macOS: log to a file.  Linux (systemd): LOG empty -> stderr -> journald.
if [ "$(uname)" = Darwin ]; then
    LOG="${LOG-$HOME/Library/Logs/utmwifi-autologin.log}"
else
    LOG="${LOG-}"
fi
UA="Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Safari/605.1.15"
VERBOSE=0; [ "${1:-}" = "-v" ] && VERBOSE=1

log() {
    if [ -n "$LOG" ]; then
        if [ ! -L "$LOG" ]; then
            printf '%s %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >> "$LOG"
        fi
        [ "$VERBOSE" = 1 ] && printf '%s\n' "$*" >&2
    else
        printf '%s\n' "$*" >&2
    fi
    return 0
}
if [ -n "$LOG" ] && [ ! -L "$LOG" ]; then
    mkdir -p "$(dirname "$LOG")"
    # keep the log small
    if [ -f "$LOG" ] && [ "$(wc -c < "$LOG")" -gt 1000000 ] && tmp=$(mktemp "$LOG.XXXXXX"); then
        if ! tail -n 2000 "$LOG" > "$tmp" || ! mv -f "$tmp" "$LOG"; then
            rm -f "$tmp"
        fi
    fi
fi

# Off campus the probe fails every 30 s: log a failure only when it differs from the last one.
# Keep the predictable filename out of shared temporary directories.
STATE="${XDG_RUNTIME_DIR:-$HOME/.cache/utmwifi-autologin}"
LAST="$STATE/utmwifi-autologin.$(id -u).last"
# Numbers are ignored when comparing: curl's messages carry timings
# ("after 2008 ms") that differ on every attempt.
log_once() {
    local key tmp; key=$(printf '%s' "$1" | sed 's/[0-9][0-9]*/#/g')
    if [ "$VERBOSE" = 1 ] || [ -L "$LAST" ] || [ ! -f "$LAST" ] || [ "$(cat "$LAST" 2>/dev/null)" != "$key" ]; then
        log "$1"
        mkdir -p "$STATE" && tmp=$(mktemp "$LAST.XXXXXX") || return 0
        printf '%s' "$key" > "$tmp" && mv -f "$tmp" "$LAST"
    fi
}

online() {
    curl -q -g -s -m 8 --noproxy '*' -A "$UA" -H 'Cache-Control: no-cache' "$PROBE" 2>/dev/null \
        | grep -q '<TITLE>Success</TITLE>'
}

if online; then
    [ "$VERBOSE" = 1 ] && echo "online, nothing to do" >&2
    rm -f "$LAST"
    exit 0
fi

WORK=$(mktemp -d "${TMPDIR:-/tmp}/utmwifi.XXXXXX") || exit 1
trap 'rm -rf "$WORK"' EXIT
PAGE="$WORK/portal.html"

# 1. Follow the captive redirect to the login page.
out=$(curl -q -g -sS -L --max-redirs 6 -m 15 --noproxy '*' -A "$UA" -o "$PAGE" \
        -w ' [http %{http_code}]' "$PROBE" 2>&1); rc=$?
if [ $rc -ne 0 ]; then
    log_once "probe failed (curl rc=$rc):$out"
    exit 0
fi
rm -f "$LAST"
log "captive detected:$out"

has_form() { grep -q 'name="login"' "$PAGE" && grep -q 'hotspotlogin' "$PAGE"; }

# Some APs redirect with an HTML/JS page instead of an HTTP 302: find the portal link in it.
if ! has_form; then
    next=$(grep -Eo 'https?://[A-Za-z0-9.-]*utm\.my[^"'"'"' <>]*' "$PAGE" | head -n1 | sed 's/&amp;/\&/g')
    if [ -n "$next" ]; then
        out=$(curl -q -g -sS -L --max-redirs 6 -m 15 --noproxy '*' -A "$UA" -o "$PAGE" \
                -w ' [http %{http_code}]' "$next" 2>&1)
        log "followed page link (curl rc=$?):$out"
    fi
fi
if ! has_form; then
    log "offline but no UTM login form found"
    exit 0
fi

# 2. Read the form: action URL and hidden fields (the portal fills them from the redirect).
action=$(tr '\n' ' ' < "$PAGE" | grep -Eo '<form[^>]*name="login"[^>]*>' | head -n1 \
         | sed -n 's/.*action="\([^"]*\)".*/\1/p' | tr -d '[:space:]')
# UTMWIFI_ACTION_PATTERN (extended regex) exists only so the tests can use a local mock portal.
ACTION_PATTERN='^https://[A-Za-z0-9.-]+\.utm\.my(:[0-9]+)?/'
if [ -n "${UTM_USER:-}" ] && [ -n "${UTM_PASS:-}" ] && [ -n "${UTMWIFI_ACTION_PATTERN:-}" ]; then
    ACTION_PATTERN="$UTMWIFI_ACTION_PATTERN"
fi
if ! printf '%s' "$action" | grep -Eq "$ACTION_PATTERN"; then
    log "refusing to send password: unexpected form action"
    exit 1
fi

field() {
    grep -Eo "<input[^>]*name=\"$1\"[^>]*>" "$PAGE" | head -n1 \
        | sed -n 's/.*value="\([^"]*\)".*/\1/p' \
        | sed 's/&quot;/"/g; s/&#0*39;/'"'"'/g; s/&#[xX]0*27;/'"'"'/g; s/&lt;/</g; s/&gt;/>/g; s/&amp;/\&/g'
}

# 3. Credentials: test env vars > systemd credentials (Linux) > Keychain (macOS).
CRED="${CREDENTIALS_DIRECTORY:-}"
if [ -n "${UTM_USER:-}" ] && [ -n "${UTM_PASS:-}" ]; then
    user="$UTM_USER"; pass="$UTM_PASS"
elif [ -n "$CRED" ] && [ -r "$CRED/utm-user" ] && [ -r "$CRED/utm-pass" ]; then
    user=$(cat "$CRED/utm-user"); pass=$(cat "$CRED/utm-pass")
elif command -v security >/dev/null 2>&1; then
    user=$(security find-generic-password -s "$KC_SERVICE" 2>/dev/null \
           | sed -n 's/.*"acct"<blob>="\(.*\)"$/\1/p')
    pass=$(security find-generic-password -s "$KC_SERVICE" -w 2>/dev/null)
fi
if [ -z "${user:-}" ] || [ -z "${pass:-}" ]; then
    log "no credentials (macOS: Keychain service $KC_SERVICE / Linux: systemd credentials): run the installer"
    exit 1
fi
user=$(printf '%s' "$user" | tr '[:upper:]' '[:lower:]')   # the portal lowercases the ID

set -- --data-urlencode "username=$user"
for f in sip mac uip client_mac dn url ssid; do
    set -- "$@" --data-urlencode "$f=$(field "$f")"
done

if [ "${DRY_RUN:-0}" = 1 ]; then
    echo "DRY RUN: would POST to $action" >&2
    for f in sip mac uip client_mac dn url ssid; do echo "  $f=$(field "$f")" >&2; done
    echo "  username=$user  password=(hidden)" >&2
    exit 0
fi

# 4. Log in; the password goes through stdin so it never shows in `ps`.
for attempt in 1 2 3; do
    # Ignore curlrc and never follow POST redirects: 307/308 can replay the password.
    code=$(printf '%s' "$pass" | curl -q -g -s -m 20 --noproxy '*' -A "$UA" \
             -e "https://wifi.utm.my/" -o /dev/null -w '%{http_code}' \
             "$@" --data-urlencode "password@-" "$action")
    sleep "${UTMWIFI_SETTLE_DELAY:-3}"
    if online; then
        log "logged in as $user (attempt $attempt, response $code)"
        exit 0
    fi
    log "login attempt $attempt failed (response $code)"
    sleep $((attempt * ${UTMWIFI_RETRY_DELAY:-5}))   # tests set UTMWIFI_RETRY_DELAY=0
done
exit 1
