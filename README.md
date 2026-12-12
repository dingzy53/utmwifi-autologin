# utmwifi-autologin

Automatically logs back in to the **UTMWiFi** captive portal on campus. The network
signs clients out at random. This tool notices within about 30 seconds and logs in
again, so long-running jobs aren't cut off.

One shell script (`bash` + `curl`) works on both **macOS** and **Linux**. A
PowerShell port in [`windows/`](windows/) covers **Windows 11**. Each platform has
its own installer.

> Unofficial personal tool. Not affiliated with or endorsed by UTM. Use only your
> own UTMID and follow the university's network policies.

## How it works

Every 30 seconds:

1. Request `http://captive.apple.com/hotspot-detect.html`. If the page says `Success`,
   you're online, so do nothing.
2. Otherwise the campus network redirects the request to `https://wifi.utm.my/?...`.
   The redirect URL carries session parameters (`sip`, `mac`, `uip`, `client_mac`,
   `dn`, `url`, `ssid`, …), and the portal page copies them into hidden form fields.
3. Read the login form (`name="login"`) from that page: its `action` URL (currently
   `https://smartzone22.utm.my:9998/SubscriberPortal/hotspotlogin`, a Ruckus SmartZone
   endpoint) and the hidden fields.
4. POST `username` (lowercased, as the portal does) and `password` together with the
   hidden fields. Then check connectivity again, retrying up to 3 times.

The form is parsed on every login, so the script follows small changes to the portal
(new parameters, a different SmartZone host) without edits.

### Safety

- The password is only sent if the form's `action` is an `https://*.utm.my` URL.
  On any other captive network the script refuses and logs why.
- The password reaches `curl` through stdin (`--data-urlencode password@-`), or on
  Windows through a short-lived config file, so it never appears in `ps` output or
  in a process's command line.
- Credentials are never stored in plain text:
  - macOS: login Keychain item, service `utmwifi-autologin`.
  - Linux: `systemd-creds --user` encrypted files. They are tied to the host key/TPM
    and your user, and useless if copied elsewhere.
  - Windows: a `PSCredential` saved with `Export-Clixml`. The password is encrypted
    with DPAPI, so only your Windows user on that PC can decrypt it.

## Install

### Linux (systemd)

Requirements: systemd ≥ 256, `curl`.

```bash
./install-linux.sh            # asks for UTMID + password the first time
./install-linux.sh --reset    # change the stored credentials
./install-linux.sh uninstall
```

The installer sets up a **systemd user service** (no root needed):

| What        | Where |
|-------------|-------|
| script      | `~/.local/share/utmwifi-autologin/utmwifi-login.sh` |
| credentials | `~/.config/utmwifi-autologin/utm-{user,pass}.cred` |
| unit        | `~/.config/systemd/user/utmwifi-autologin.service` |
| logs        | `journalctl --user -u utmwifi-autologin -f` |

User services only run while you're logged in, unless lingering is on:
`loginctl enable-linger "$USER"`.

The service runs a `while … sleep 30` loop rather than a 30-second timer. A timer
would add "Started/Finished" lines to the journal on every run.

### macOS

```bash
./install-macos.sh            # asks for UTMID + password, and sudo once (see below)
./install-macos.sh uninstall  # also turns macOS captive detection back on
```

| What        | Where |
|-------------|-------|
| script      | `~/.utmwifi/utmwifi-login.sh` |
| credentials | login Keychain, service `utmwifi-autologin` |
| agent       | `~/Library/LaunchAgents/local.utmwifi.autologin.plist` (every 30 s, on load and on network changes) |
| logs        | `~/Library/Logs/utmwifi-autologin.log` |

The script is installed outside `~/Documents`, `~/Desktop` and `~/Downloads`,
because macOS privacy controls (TCC) stop launchd jobs from reading those folders.

#### Important: macOS blocks scripts on captive networks

By default, background auto-login **cannot work on macOS**. When macOS detects a
captive portal, it sets that Wi-Fi interface's rank to **Never**. Until you log in
through the system's popup window (the "Websheet"), the interface gets no global
default route and normal programs can't use DNS. `curl` therefore fails with
`Could not resolve host` / `No route to host`, even though the Wi-Fi link works.

You can see it in the `configd` log:

```
[com.apple.captive:Controller] en0: SSID 'UTMWiFi' setting interface rank Never (no cache entry)
[IPMonitor] SetInterfaceRank(en0) = Never (3)
en0: WISPr detected on 'UTMWiFi'
en0: Launching Websheet on SSID UTMWiFi ...
```

The installer therefore turns off macOS captive-portal detection:

```bash
sudo defaults write /Library/Preferences/SystemConfiguration/com.apple.captive.control Active -bool false
sudo killall configd
```

Afterwards the Wi-Fi stays primary while the network is captive, the script can
reach the portal, and the login popup no longer appears. To undo this by hand:

```bash
sudo defaults delete /Library/Preferences/SystemConfiguration/com.apple.captive.control Active
sudo killall configd
```

Linux has nothing like this: NetworkManager's connectivity check never removes routes.

### Windows 11

> **Status:** CI tests the script under Windows PowerShell 5.1 and PowerShell 7, and
> installs and uninstalls it, on GitHub's Windows runners (see [Tests](#tests)). It
> has not been tried on campus yet.

In PowerShell, from the `windows` folder:

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\install-windows.ps1             # install / update
powershell -NoProfile -ExecutionPolicy Bypass -File .\install-windows.ps1 -Reset      # change credentials
powershell -NoProfile -ExecutionPolicy Bypass -File .\install-windows.ps1 -Uninstall
```

No admin rights are needed.

| What        | Where |
|-------------|-------|
| script      | `%LOCALAPPDATA%\utmwifi-autologin\utmwifi-login.ps1` |
| credentials | `%LOCALAPPDATA%\utmwifi-autologin\credential.xml` (DPAPI-encrypted) |
| task        | Task Scheduler → `UTMWiFi Auto-Login` |
| logs        | `%LOCALAPPDATA%\utmwifi-autologin\utmwifi-autologin.log` |

How it runs:

- The scheduled task starts `utmwifi-login.ps1 -Loop`, which checks every 30 s, while
  you're logged in.
- Its trigger fires every 5 minutes, plus at logon where Windows allows that without
  admin rights. With *"if the task is already running: do not start a new instance"*,
  these triggers only restart the loop after a crash, a reboot or a logon.
- It starts through `conhost.exe --headless`, so no console window flashes.
- It uses Windows PowerShell 5.1, which is built in. PowerShell 7 works too.

HTTP goes through the built-in `curl.exe` rather than `Invoke-WebRequest`. See
[IPv6 on UTMWiFi](#ipv6-on-utmwifi) for why. Every curl option, the password
included, reaches curl as a config file (`curl -K <file>`), never as command-line
arguments. The file is UTF-8 without BOM, sits in your `%TEMP%` (readable only by you,
SYSTEM and administrators), and is deleted after each request. It isn't passed on
stdin, as the bash version does, because .NET Framework (which Windows PowerShell 5.1
runs on) writes a byte-order mark into a child's stdin, and curl then rejects the
first option.

## Troubleshooting

Run one check by hand with verbose output:

```bash
bash ~/.local/share/utmwifi-autologin/utmwifi-login.sh -v   # Linux
bash ~/.utmwifi/utmwifi-login.sh -v                         # macOS
```

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File "$env:LOCALAPPDATA\utmwifi-autologin\utmwifi-login.ps1" -Show   # Windows
```

Test the form parsing without sending anything:

```bash
DRY_RUN=1 UTM_USER=x UTM_PASS=y PROBE='https://wifi.utm.my/?sip=1&mac=2' ./utmwifi-login.sh -v
```

```powershell
$env:PROBE = 'https://wifi.utm.my/?sip=1&mac=2'; $env:UTM_USER = 'x'; $env:UTM_PASS = 'y'
.\windows\utmwifi-login.ps1 -DryRun -Show
```

| Log message | Meaning |
|---|---|
| *(nothing)* | Online. Successful checks aren't logged. |
| `probe failed (curl rc=6) Could not resolve host` | No DNS. Off campus, Wi-Fi off, or on macOS the captive rank problem above. Repeats are logged once. |
| `captive detected: [... -> https://wifi.utm.my/?...]` | Portal found; a login follows. |
| `logged in as <id> (attempt N ...)` | Success. |
| `login attempt N failed (...)` | Rejected. The first 200 characters of the portal's reply are logged (wrong password, account issue, …). |
| `no UTM login form found` | Captive, but not the UTM portal, or the portal page changed. |
| `refusing to send password: unexpected form action` | The form points outside `*.utm.my`. |
| `no credentials` | Run the installer again. |

macOS diagnostics:

- `scutil --nwi` should list `en0` as `Reachable`.
- `route -n get default` should show a gateway on `en0`.
- To read the `configd` log in zsh, use the full path, because zsh has a built-in
  `log` command: `/usr/bin/log show --last 5m --style compact --process configd`.

Other things that can break networking on a Mac:

- A VPN or mesh client (e.g. Tailscale) that is half-uninstalled and still running,
  for example Homebrew's `tailscaled` left behind after the app was removed. Check
  with `pgrep -fl tailscale`. Stop it before uninstalling
  (`sudo brew services stop tailscale`).
- A wired link (e.g. Thunderbolt Bridge) ordered above Wi-Fi in
  *System Settings → Network → Set Service Order*.

## Tests

`.github/workflows/ci.yml` runs on every push, on Linux, macOS and Windows:

| Job | What it checks |
|---|---|
| Lint | `shellcheck`, PSScriptAnalyzer, and that `.ps1` files are ASCII |
| bash script (Linux, macOS) | `tests/test_unix.sh` |
| PowerShell script (5.1 on Windows; 7 on Windows, Linux, macOS) | `tests/test_powershell.ps1` |
| Install / uninstall (Windows) | scheduled task, DPAPI credentials, clean removal |
| Install / uninstall (macOS) | LaunchAgent, Keychain item, clean removal |

The script tests run against `tests/mock_portal.py`, a local stand-in for the portal
that never contacts the real one. Each run checks that the script:

- does nothing when online;
- logs in when captive, with a lowercased username and the hidden fields and password
  intact (the test password contains quotes, a backslash, spaces, `&=+%`, non-ASCII
  characters and `$HOME`);
- retries 3 times on a wrong password and logs the portal's reply;
- refuses to send the password to a form outside the allowed pattern, which is
  `https://*.utm.my` by default;
- sends nothing in dry-run mode;
- logs a repeated failure only once.

Run them locally:

```bash
bash tests/test_unix.sh
pwsh -File tests/test_powershell.ps1     # or: powershell -File ... on Windows
```

The scripts read three environment variables that exist only for these tests:
`UTMWIFI_ACTION_PATTERN` (lets the mock portal pass the form-action check),
`UTMWIFI_SETTLE_DELAY` and `UTMWIFI_RETRY_DELAY` (shorten the waits).

The Linux installer isn't tested in CI: GitHub's Ubuntu runners ship systemd 255,
and `systemd-creds --user` needs 256.

## Releases

Push a version tag to publish a release:

```bash
git tag v1.0.0 && git push origin v1.0.0
```

`.github/workflows/release.yml` runs the full CI first. If everything passes, it builds
`utmwifi-autologin-<version>-{linux,macos}.tar.gz`, `-windows.zip` and
`SHA256SUMS.txt` (`scripts/package.sh`) and publishes them on the Releases page with
install instructions.

## IPv6 on UTMWiFi

UTMWiFi hands out global IPv6 addresses and an IPv6 default route, but IPv6 traffic
doesn't get through (`curl -6 http://captive.apple.com` times out). That's harmless
for clients that use "Happy Eyeballs": `curl`, browsers and macOS apps fall back to
IPv4 within milliseconds. .NET's HTTP client (`Invoke-WebRequest`) tries the IPv6
address first and waits for the full timeout. Since Windows prefers IPv6, the
Windows port uses `curl.exe`. Keep this in mind for your own scripts on this
network.

## Limitations

- After a sign-out there's a gap of up to ~30 s before the next check, plus a few
  seconds to log in. Requests in that window still fail, so long jobs should retry
  network calls.
- A sleeping machine drops off the network. On macOS, wrap long jobs in
  `caffeinate -i <command>`. On Windows, adjust the power plan's sleep settings.
- On Windows the task only runs while you're logged in. That's needed to decrypt
  the DPAPI-protected password.
- Every device is a separate client: each machine needs its own install.
