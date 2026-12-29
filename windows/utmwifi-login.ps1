<#
.SYNOPSIS
    UTMWiFi captive-portal auto-login for Windows (port of utmwifi-login.sh).

.DESCRIPTION
    Each check: if http://captive.apple.com/hotspot-detect.html returns "Success",
    do nothing. Otherwise follow the captive redirect to the portal page
    (https://wifi.utm.my/?...), read the login form (action URL + hidden fields that
    the portal fills in from the redirect), and POST the credentials. See README.md.

    Runs on Windows PowerShell 5.1 (built into Windows 11) and PowerShell 7+.
    No admin rights needed. HTTP is done with the built-in curl.exe (see the note
    above $Curl below for why not Invoke-WebRequest).

    Credentials, first match wins:
      UTM_USER / UTM_PASS environment variables (testing only)
      %LOCALAPPDATA%\utmwifi-autologin\credential.xml
          A PSCredential written by Export-Clixml. The password is encrypted with
          Windows DPAPI, so only this Windows user on this PC can decrypt it.

    Log: %LOCALAPPDATA%\utmwifi-autologin\utmwifi-autologin.log
    (successful checks are not logged; trimmed to the last 2000 lines above 1 MB).

.PARAMETER Loop
    Keep running and check every -Interval seconds (what the scheduled task uses).

.PARAMETER Interval
    Seconds between checks in -Loop mode. Default 30.

.PARAMETER Show
    Also print log lines (and "online" results) to the console.

.PARAMETER DryRun
    Parse the portal page and print what would be sent, without sending it.
    Also enabled by the environment variable DRY_RUN=1.

.EXAMPLE
    powershell -NoProfile -ExecutionPolicy Bypass -File utmwifi-login.ps1 -Show

.EXAMPLE
    $env:PROBE = 'https://wifi.utm.my/?sip=1&mac=2'; $env:UTM_USER = 'x'; $env:UTM_PASS = 'y'
    .\utmwifi-login.ps1 -DryRun -Show
#>
[CmdletBinding()]
param(
    [switch]$Loop,
    [int]$Interval = 30,
    [switch]$Show,
    [switch]$DryRun
)

Set-StrictMode -Version 2
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'   # Invoke-WebRequest's progress bar is very slow in 5.1

$AppDir   = Join-Path $env:LOCALAPPDATA 'utmwifi-autologin'
$LogFile  = Join-Path $AppDir 'utmwifi-autologin.log'
$CredFile = Join-Path $AppDir 'credential.xml'
$Probe    = if ($env:PROBE) { $env:PROBE } else { 'http://captive.apple.com/hotspot-detect.html' }
$UA       = 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0 Safari/537.36'
$Fields   = 'sip', 'mac', 'uip', 'client_mac', 'dn', 'url', 'ssid'
if ($env:DRY_RUN -eq '1') { $DryRun = $true }
# Waits after a login POST; the tests set both to 0.
$SettleDelay = if ($env:UTMWIFI_SETTLE_DELAY) { [int]$env:UTMWIFI_SETTLE_DELAY } else { 3 }
$RetryDelay  = if ($env:UTMWIFI_RETRY_DELAY)  { [int]$env:UTMWIFI_RETRY_DELAY }  else { 5 }

# HTTP goes through curl.exe (built into Windows 10 1803+ and 11), not Invoke-WebRequest.
# Reason: UTMWiFi hands out IPv6 addresses and an IPv6 default route, but IPv6 traffic
# does not get through. Windows prefers IPv6, and .NET (Invoke-WebRequest) does not fall
# back to IPv4 quickly ("Happy Eyeballs"), so every request hangs until it times out.
# curl falls back within milliseconds, just like the macOS/Linux version.
# Use the full path: in Windows PowerShell 5.1 "curl" is an alias of Invoke-WebRequest.
$Curl = if ($env:CURL) { $env:CURL }
         elseif ($env:SystemRoot) { Join-Path $env:SystemRoot 'System32\curl.exe' }
         else { 'curl' }   # PowerShell 7 on Linux/macOS (used by the tests)

New-Item -ItemType Directory -Force -Path $AppDir | Out-Null
$script:LastFailure = $null
$script:ShowOutput = [bool]$Show

function Add-LogLine([string]$Message) {
    $line = '{0} {1}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Message
    Add-Content -Path $LogFile -Value $line -Encoding UTF8
    if ($script:ShowOutput) { Write-Host $Message }
}

# Off campus every check fails the same way: log a failure only when it changes.
# Numbers are ignored when comparing: curl's messages carry timings
# ("after 2008 ms") that differ on every attempt.
function Add-LogLineOnce([string]$Message) {
    $key = $Message -replace '\d+', '#'
    if ($script:ShowOutput -or $key -ne $script:LastFailure) { Add-LogLine $Message }
    $script:LastFailure = $key
}

function Limit-Log {
    if ((Test-Path $LogFile) -and (Get-Item $LogFile).Length -gt 1MB) {
        $tail = Get-Content $LogFile -Tail 2000
        Set-Content -Path $LogFile -Value $tail -Encoding UTF8
    }
}

# Curl reads one option per line, including for fields taken from the page.
function ConvertTo-CurlQuoted([string]$s) {
    '"' + ($s -replace '\\', '\\' -replace '"', '\"' -replace '\r', '\r' -replace '\n', '\n') + '"'
}

# GET (or POST when -FormData is given) with curl.exe; follows GET redirects, bypasses any
# proxy. Throws on network errors; HTTP error codes are returned, not thrown.
# Every curl option, form fields and password included, goes to curl in a config file
# ("-K file"), never as command-line arguments:
#   - the password never appears on a command line that other processes can see;
#   - it avoids Windows PowerShell 5.1's broken quoting of native arguments, and
#     PowerShell on Unix expanding a bare "*" (for --noproxy) into file names.
# Why a file and not stdin, like the bash version: .NET Framework (behind Windows
# PowerShell 5.1) writes a byte-order mark into a child's stdin as soon as it opens it,
# and curl then rejects the first option. The file lives in the user's %TEMP% (readable
# only by this user, SYSTEM and administrators, who can decrypt the DPAPI credential
# anyway), is written as UTF-8 without BOM and is deleted right after the request.
function Invoke-Http {
    param([string]$Uri, [System.Collections.IDictionary]$FormData, [string]$Referer, [int]$TimeoutSec = 15)
    $bodyFile = [IO.Path]::GetTempFileName()
    $errFile  = [IO.Path]::GetTempFileName()
    $cfgFile  = [IO.Path]::GetTempFileName()
    try {
        # Each element in parentheses: in PowerShell "," binds tighter than "+".
        $config = @(
            ('silent'),
            ('show-error'),
            ('max-time = {0}' -f $TimeoutSec),
            ('noproxy = "*"'),
            ('user-agent = {0}' -f (ConvertTo-CurlQuoted $UA)),
            ('header = "Cache-Control: no-cache"'),
            ('output = {0}' -f (ConvertTo-CurlQuoted $bodyFile)),
            ('stderr = {0}' -f (ConvertTo-CurlQuoted $errFile)),
            ('write-out = "%{http_code} %{url_effective}"')
        )
        # 307/308 can replay a POST at an unchecked URL. Verify login with a fresh probe.
        if (-not $FormData) { $config += @('location', 'max-redirs = 6') }
        if ($Referer) { $config += ('referer = {0}' -f (ConvertTo-CurlQuoted $Referer)) }
        if ($FormData) {
            foreach ($kv in $FormData.GetEnumerator()) {
                $config += ('data-urlencode = {0}' -f (ConvertTo-CurlQuoted ('{0}={1}' -f $kv.Key, $kv.Value)))
            }
        }
        $config += ('url = {0}' -f (ConvertTo-CurlQuoted $Uri))
        [IO.File]::WriteAllBytes($cfgFile, (New-Object System.Text.UTF8Encoding $false).GetBytes(($config -join "`n") + "`n"))
        $psi = New-Object System.Diagnostics.ProcessStartInfo
        $psi.FileName = $Curl
        $psi.Arguments = '-q -K "{0}"' -f $cfgFile   # ignore curlrc
        $psi.UseShellExecute = $false
        $psi.CreateNoWindow = $true
        $psi.RedirectStandardOutput = $true
        $proc = [System.Diagnostics.Process]::Start($psi)
        $out = $proc.StandardOutput.ReadToEnd()
        $proc.WaitForExit()
        $rc = $proc.ExitCode
        if ($rc -ne 0) {
            # [string]: Get-Content -Raw of an empty file is not a string in 5.1.
            $msg = ([string](Get-Content $errFile -Raw) -replace '\s+', ' ').Trim()
            throw "curl rc=${rc}: $msg"
        }
        $status, $final = ([string]$out).Split(' ', 2)
        [pscustomobject]@{
            Status  = [int]$status
            Url     = $final
            Content = [string](Get-Content $bodyFile -Raw -Encoding UTF8)
        }
    } finally {
        Remove-Item $cfgFile, $bodyFile, $errFile -Force -ErrorAction SilentlyContinue
    }
}

function Test-Online {
    try { (Invoke-Http -Uri $Probe -TimeoutSec 8).Content -match '<TITLE>Success</TITLE>' }
    catch { $false }
}

function ConvertFrom-HtmlEntity([string]$s) {
    $s -replace '&amp;', '&' -replace '&quot;', '"' -replace '&#039;', "'" -replace '&lt;', '<' -replace '&gt;', '>'
}

function Get-FieldValue([string]$Html, [string]$Name) {
    $m = [regex]::Match($Html, "<input[^>]*name=""$([regex]::Escape($Name))""[^>]*>")
    if (-not $m.Success) { return '' }
    $v = [regex]::Match($m.Value, 'value="([^"]*)"')
    if ($v.Success) { ConvertFrom-HtmlEntity $v.Groups[1].Value } else { '' }
}

function Test-LoginForm([string]$Html) { ($Html -match 'name="login"') -and ($Html -match 'hotspotlogin') }

function Get-Credentials {
    if ($env:UTM_USER -and $env:UTM_PASS) { return @($env:UTM_USER, $env:UTM_PASS) }
    if (Test-Path $CredFile) {
        $c = Import-Clixml $CredFile   # decrypts with DPAPI (this user, this PC only)
        return @($c.UserName, $c.GetNetworkCredential().Password)
    }
    return $null
}

# One check. Returns $true when online at the end.
function Invoke-Check {
    if (Test-Online) {
        if ($script:ShowOutput) { Write-Host 'online, nothing to do' }
        $script:LastFailure = $null
        return $true
    }

    # 1. Follow the captive redirect to the login page.
    try {
        $page = Invoke-Http -Uri $Probe
    } catch {
        Add-LogLineOnce "probe failed: $($_.Exception.Message)"
        return $false
    }
    $script:LastFailure = $null
    Add-LogLine "captive detected: [http $($page.Status) -> $($page.Url)]"
    $html = $page.Content

    # Some access points redirect with an HTML/JS page instead of HTTP 302.
    if (-not (Test-LoginForm $html)) {
        $m = [regex]::Match($html, 'https?://[A-Za-z0-9.-]*utm\.my[^"''\s<>]*')
        if ($m.Success) {
            $next = ConvertFrom-HtmlEntity $m.Value
            try {
                $page = Invoke-Http -Uri $next; $html = $page.Content
                Add-LogLine "followed page link $next [http $($page.Status) -> $($page.Url)]"
            } catch { Add-LogLine "following $next failed: $($_.Exception.Message)" }
        }
    }
    if (-not (Test-LoginForm $html)) {
        $start = ($html -replace '\s+', ' ')
        Add-LogLine "offline but no UTM login form found; page starts: $($start.Substring(0, [Math]::Min(300, $start.Length)))"
        return $false
    }

    # 2. Form action must be a UTM https URL, or the password is not sent.
    $form = [regex]::Match(($html -replace '\r?\n', ' '), '<form[^>]*name="login"[^>]*>')
    $action = ([regex]::Match($form.Value, 'action="([^"]*)"').Groups[1].Value) -replace '\s', ''
    # UTMWIFI_ACTION_PATTERN (regex) exists only so the tests can use a local mock portal.
    $pattern = if ($env:UTMWIFI_ACTION_PATTERN) { $env:UTMWIFI_ACTION_PATTERN } else { '^https://[A-Za-z0-9.-]+\.utm\.my(:\d+)?/' }
    if ($action -notmatch $pattern) {
        Add-LogLine "refusing to send password: unexpected form action '$action'"
        return $false
    }

    # 3. Credentials.
    $cred = Get-Credentials
    if (-not $cred -or -not $cred[0] -or -not $cred[1]) {
        Add-LogLine "no credentials: run install-windows.ps1 (expected $CredFile)"
        return $false
    }
    $user = $cred[0].ToLowerInvariant()   # the portal lowercases the ID
    $pass = $cred[1]

    $values = [ordered]@{ username = $user }
    foreach ($f in $Fields) { $values[$f] = Get-FieldValue $html $f }

    if ($DryRun) {
        Write-Host "DRY RUN: would POST to $action"
        foreach ($f in $Fields) { Write-Host "  $f=$($values[$f])" }
        Write-Host "  username=$user  password=(hidden)"
        return $false
    }

    $values['password'] = $pass

    # 4. Log in, then confirm; up to 3 attempts.
    for ($attempt = 1; $attempt -le 3; $attempt++) {
        $resp = $null; $err = ''
        try { $resp = Invoke-Http -Uri $action -FormData $values -Referer 'https://wifi.utm.my/' -TimeoutSec 20 }
        catch { $err = $_.Exception.Message }
        Start-Sleep -Seconds $SettleDelay
        if (Test-Online) {
            $info = if ($resp) { "response $($resp.Status) $($resp.Url)" } else { 'no response' }
            Add-LogLine "logged in as $user (attempt $attempt, $info)"
            return $true
        }
        $msg = if ($resp) { ($resp.Content -replace '<[^>]*>', ' ' -replace '\s+', ' ').Trim() } else { $err }
        if ($msg.Length -gt 200) { $msg = $msg.Substring(0, 200) }
        $code = if ($resp) { $resp.Status } else { 'none' }
        Add-LogLine "login attempt $attempt failed (response $code): $msg"
        Start-Sleep -Seconds ($RetryDelay * $attempt)
    }
    return $false
}

# Dot-sourcing (". .\utmwifi-login.ps1") only loads the functions, for testing.
if ($MyInvocation.InvocationName -eq '.') { return }

Limit-Log
if (-not $Loop) {
    [void](Invoke-Check)
    exit 0
}

while ($true) {
    try { [void](Invoke-Check) }
    catch { Add-LogLine "unexpected error: $($_.Exception.Message)" }   # never let the loop die
    Limit-Log
    Start-Sleep -Seconds $Interval
}
