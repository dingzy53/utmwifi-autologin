# utmwifi-autologin

Logs back in to the **UTMWiFi** captive portal automatically. The network signs
clients out at random; this notices within ~30 s and logs in again, so long-running
jobs aren't cut off.

Works on **Linux** and **macOS** (one `bash` + `curl` script) and **Windows 11**
(a PowerShell port in [`windows/`](windows/)).

> Unofficial personal tool, not affiliated with or endorsed by UTM. Use only your
> own UTMID and follow the university's network policies.

## How it works

Every 30 seconds:

1. Fetch `http://captive.apple.com/hotspot-detect.html`. If it says `Success`, stop.
2. Otherwise the network redirects to `https://wifi.utm.my/?...`, whose login form
   (`name="login"`) carries the session parameters (`sip`, `mac`, `uip`, …) as
   hidden fields and posts to a Ruckus SmartZone endpoint on `*.utm.my`.
3. POST the username (lowercased, as the portal does), password and hidden fields,
   then check again. Up to 3 attempts.

The form is parsed on every login, so small portal changes need no edits.

### Security

- The password is sent only if the form's `action` is an `https://*.utm.my` URL.
  Both clients ignore the default curl config and never follow redirects on
  this POST. A separate probe checks whether login worked.
- The password never appears on a command line: curl gets it on stdin (Windows: in a
  short-lived config file in `%TEMP%`), and the macOS installer lets `security`
  prompt for it.
- Credentials are stored encrypted:
  - Linux: `systemd-creds --user`, tied to this host's key/TPM and your user.
  - macOS: login Keychain, service `utmwifi-autologin`.
  - Windows: `Export-Clixml` credential, DPAPI-encrypted for your user on that PC.

## Install

Download the archive for your platform from
[Releases](https://github.com/dingzy53/utmwifi-autologin/releases), or clone the repo.

### Linux (systemd ≥ 256, curl)

```bash
./install-linux.sh            # asks for UTMID + password the first time
./install-linux.sh --reset    # change the stored credentials
./install-linux.sh uninstall
```

Runs as a systemd **user** service (no root). To keep it running while logged out:
`loginctl enable-linger "$USER"`.

| What        | Where |
|-------------|-------|
| script      | `~/.local/share/utmwifi-autologin/utmwifi-login.sh` |
| credentials | `~/.config/utmwifi-autologin/utm-{user,pass}.cred` |
| unit        | `~/.config/systemd/user/utmwifi-autologin.service` |
| logs        | `journalctl --user -u utmwifi-autologin -f` |

### macOS

```bash
./install-macos.sh            # asks for UTMID + password, and sudo once (see below)
./install-macos.sh uninstall  # also turns macOS captive detection back on
```

| What        | Where |
|-------------|-------|
| script      | `~/.utmwifi/utmwifi-login.sh` (outside folders macOS privacy controls block for launchd) |
| credentials | login Keychain, service `utmwifi-autologin` |
| agent       | `~/Library/LaunchAgents/local.utmwifi.autologin.plist` (every 30 s and on network changes) |
| logs        | `~/Library/Logs/utmwifi-autologin.log` |

**Why sudo:** when macOS detects a captive portal it ranks that Wi-Fi interface
*Never* until you log in through its popup, so background programs get no route or
DNS (`curl`: `Could not resolve host`). The installer turns captive detection off:

```bash
sudo defaults write /Library/Preferences/SystemConfiguration/com.apple.captive.control Active -bool false
sudo killall configd
```

The login popup then no longer appears. Uninstalling undoes it; by hand:
`sudo defaults delete /Library/Preferences/SystemConfiguration/com.apple.captive.control Active && sudo killall configd`.

### Windows 11

> Tested in CI (Windows PowerShell 5.1 and PowerShell 7), not yet on campus.

Run these from the extracted Windows release folder or from `windows` in a
clone. No admin rights are needed.

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\install-windows.ps1             # install / update
powershell -NoProfile -ExecutionPolicy Bypass -File .\install-windows.ps1 -Reset      # change credentials
powershell -NoProfile -ExecutionPolicy Bypass -File .\install-windows.ps1 -Uninstall
```

| What        | Where |
|-------------|-------|
| script      | `%LOCALAPPDATA%\utmwifi-autologin\utmwifi-login.ps1` |
| credentials | `%LOCALAPPDATA%\utmwifi-autologin\credential.xml` (DPAPI) |
| task        | Task Scheduler → `UTMWiFi Auto-Login` |
| logs        | `%LOCALAPPDATA%\utmwifi-autologin\utmwifi-autologin.log` |

A scheduled task runs `utmwifi-login.ps1 -Loop` (a check every 30 s) while you're
logged in, hidden via `conhost.exe --headless`. Its 5-minute and logon triggers only
restart the loop after a crash, reboot or logon. HTTP uses the built-in `curl.exe`
instead of `Invoke-WebRequest` (see [IPv6](#ipv6-on-utmwifi)).

## Troubleshooting

Run one check with verbose output:

```bash
# Linux. The user manager must decrypt the installed credentials.
conf="$HOME/.config/utmwifi-autologin"
systemd-run --user --wait --pipe --collect \
  -p "LoadCredentialEncrypted=utm-user:$conf/utm-user.cred" \
  -p "LoadCredentialEncrypted=utm-pass:$conf/utm-pass.cred" \
  /bin/bash "$HOME/.local/share/utmwifi-autologin/utmwifi-login.sh" -v

# macOS
bash ~/.utmwifi/utmwifi-login.sh -v
```

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File "$env:LOCALAPPDATA\utmwifi-autologin\utmwifi-login.ps1" -Show
```

Test the form parsing without sending anything:

```bash
DRY_RUN=1 UTM_USER=x UTM_PASS=y PROBE='https://wifi.utm.my/?sip=1&mac=2' ./utmwifi-login.sh -v
```

| Log message | Meaning |
|---|---|
| *(nothing)* | Online. Successful checks aren't logged. |
| `probe failed (curl rc=6) Could not resolve host` | No DNS: off campus, Wi-Fi off, or the macOS captive rank above. Repeats are logged once. |
| `captive detected: ...` | Portal found; logging in. |
| `logged in as <id> (attempt N ...)` | Success. |
| `login attempt N failed (...)` | Still offline. Check the HTTP status and your credentials. Portal replies and redirect URLs may contain private data and are omitted. |
| `no UTM login form found` | Captive, but not the UTM portal, or the page changed. |
| `refusing to send password: unexpected form action` | The form points outside `*.utm.my`. |
| `no credentials` | Run the installer again. |

On macOS, `scutil --nwi` should list `en0` as `Reachable`, and
`/usr/bin/log show --last 5m --process configd` shows the captive-detection decisions.

## IPv6 on UTMWiFi

UTMWiFi hands out IPv6 addresses and a default route, but IPv6 traffic doesn't get
through. `curl` and browsers fall back to IPv4 instantly ("Happy Eyeballs"); .NET's
`Invoke-WebRequest` waits for the full timeout, hence `curl.exe` on Windows.

## Limitations

- After a sign-out, requests fail for up to ~30 s plus a few seconds to log in, so
  long jobs should still retry network calls.
- A sleeping machine drops off the network (macOS: `caffeinate -i <command>`).
- Each device needs its own install.

## Development

CI (`.github/workflows/ci.yml`) runs on Linux, macOS and Windows: shellcheck,
PSScriptAnalyzer, the script tests against a local mock portal
(`tests/mock_portal.py`, never the real one), and install/uninstall tests on macOS
and Windows. Linux installer tests use a temporary home and stand-ins for
`systemctl` and `systemd-creds`. They also package a temporary copy of the
installers with GNU tar, zip and sha256sum.

```bash
bash tests/test_unix.sh
bash tests/test_install_linux.sh
pwsh -File tests/test_powershell.ps1
```

`UTMWIFI_ACTION_PATTERN`, `UTMWIFI_SETTLE_DELAY` and `UTMWIFI_RETRY_DELAY` exist
only for the tests. The action override requires both `UTM_USER` and `UTM_PASS`
in the environment. Stored credentials always use the UTM domain check.

Pushing a `v*` tag runs CI and, if it passes, builds a release with
`scripts/package.sh`. Use a tag such as `v1.0.0` containing only letters, digits,
periods, underscores, plus signs and hyphens. It becomes part of the download
filenames and install commands.

## License

[GPL-3.0](LICENSE)
