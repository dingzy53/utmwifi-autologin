<#
.SYNOPSIS
    End-to-end tests of windows/utmwifi-login.ps1 against tests/mock_portal.py.

.DESCRIPTION
    Runs the script under the same PowerShell that runs this file, so
    "powershell -File tests/test_powershell.ps1" tests Windows PowerShell 5.1 and
    "pwsh -File tests/test_powershell.ps1" tests PowerShell 7 (Windows, Linux, macOS).
    Needs python (3.x) and curl. Sends nothing to the real portal.
#>
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 2

$Root   = Split-Path -Parent $PSScriptRoot
$Script = Join-Path $Root 'windows/utmwifi-login.ps1'
$Mock   = Join-Path $Root 'tests/mock_portal.py'
$Port   = if ($env:MOCK_PORT) { [int]$env:MOCK_PORT } else { 18766 }
$Base   = "http://127.0.0.1:$Port"
$Shell  = (Get-Process -Id $PID).Path          # powershell.exe (5.1) or pwsh
# On Windows "python3" may be the Microsoft Store stub, so use "python" there.
$OnWindows = $env:OS -eq 'Windows_NT'
$Python = if ($OnWindows) { 'python' } else { 'python3' }
# A password with characters that break naive quoting or URL encoding.
# Built from code points so this file stays ASCII (Windows PowerShell 5.1 reads
# BOM-less files in the ANSI code page).
$Password = 'p"a\ss w' + [char]0x00F6 + 'rd&=+%' + [char]0x5BC6 + [char]0x7801 + ' $HOME'

Write-Host "PowerShell $($PSVersionTable.PSVersion) ($Shell)"
$Work = Join-Path ([IO.Path]::GetTempPath()) ("utmwifi-[test]-" + [guid]::NewGuid())
New-Item -ItemType Directory -Path $Work | Out-Null
$LogFile = Join-Path $Work 'utmwifi-autologin/utmwifi-autologin.log'
$script:MockProc = $null
$script:Failed = 0

function Pass([string]$Name) { Write-Host "PASS  $Name" }
function Fail([string]$Name, [string]$Detail = '') {
    Write-Host "FAIL  $Name"
    if ($Detail) { Write-Host $Detail }
    $script:Failed++
}

function Stop-Mock {
    if ($script:MockProc) {
        Stop-Process -Id $script:MockProc.Id -Force -ErrorAction SilentlyContinue
        $script:MockProc.WaitForExit()
        $script:MockProc = $null
    }
}
function Start-Mock([string[]]$Extra = @()) {
    Stop-Mock
    $env:MOCK_PASSWORD = $Password   # env var: survives any quoting rules
    $a = @('-I', "`"$Mock`"", $Port) + $Extra
    $script:MockProc = Start-Process -FilePath $Python -ArgumentList $a -PassThru -NoNewWindow
    for ($i = 0; $i -lt 50; $i++) {
        try { [void](Get-Posts); return } catch { Start-Sleep -Milliseconds 100 }
    }
    throw 'mock portal did not start'
}
# The mock sends JSON with \u escapes, so the 5.1 charset guess does not matter.
function Get-Posts { @(Invoke-RestMethod -Uri "$Base/_posts" -TimeoutSec 5) }

# Run one check with a fresh log; $Env is a hashtable of extra environment variables.
function Invoke-Script([hashtable]$Env = @{}, [string[]]$Arguments = @('-Show')) {
    Remove-Item -LiteralPath $LogFile -ErrorAction SilentlyContinue
    $vars = @{
        LOCALAPPDATA           = $Work
        TMPDIR                 = $Work
        TEMP                   = $Work
        TMP                    = $Work
        PROBE                  = "$Base/hotspot-detect.html"
        UTM_USER               = 'TestUser'
        UTM_PASS               = $Password
        UTMWIFI_ACTION_PATTERN = "^http://127\.0\.0\.1:$Port/"
        UTMWIFI_SETTLE_DELAY   = '0'
        UTMWIFI_RETRY_DELAY    = '0'
        DRY_RUN                = ''
    }
    foreach ($k in $Env.Keys) { $vars[$k] = $Env[$k] }
    $saved = @{}
    foreach ($k in $vars.Keys) {
        $saved[$k] = [Environment]::GetEnvironmentVariable($k)
        [Environment]::SetEnvironmentVariable($k, $(if ($vars[$k] -eq '') { $null } else { $vars[$k] }))
    }
    $eap = $ErrorActionPreference
    try {
        # Continue: in 5.1, stderr from a native program under "Stop" would throw.
        $ErrorActionPreference = 'Continue'
        $out = & $Shell -NoProfile -ExecutionPolicy Bypass -File $Script @Arguments 2>&1 | Out-String
    } finally {
        $ErrorActionPreference = $eap
        foreach ($k in $saved.Keys) { [Environment]::SetEnvironmentVariable($k, $saved[$k]) }
    }
    $out
}
function Get-Log { if (Test-Path -LiteralPath $LogFile) { Get-Content -LiteralPath $LogFile -Raw -Encoding UTF8 } else { '' } }

try {
    if (-not $OnWindows) {
        # On Unix Export-Clixml writes an unencrypted password. Refuse before prompting.
        $env:LOCALAPPDATA = $Work
        $installer = Join-Path $Root 'windows/install-windows.ps1'
        try {
            & $installer
            Fail 'Windows installer refused on Unix'
        } catch {
            if ($_.Exception.Message -match 'requires Windows') { Pass 'Windows installer refused on Unix' }
            else { Fail 'Windows installer refused on Unix' $_.Exception.Message }
        }
    }
    # --- 1. already online: no login attempt --------------------------------
    Start-Mock @('--logged-in')
    $out = Invoke-Script
    if ($out -match 'online, nothing to do' -and (Get-Posts).Count -eq 0) { Pass 'online: does nothing' }
    else { Fail 'online: does nothing' $out }

    # --- 2. captive: logs in with the right fields ----------------------------
    Start-Mock
    $out = Invoke-Script
    if ((Get-Log) -match 'logged in as testuser \(attempt 1') { Pass 'captive: logs in' }
    else { Fail 'captive: logs in' "$out`n$(Get-Log)" }
    $posts = Get-Posts
    $want = [ordered]@{
        username = 'testuser'; password = $Password
        sip = 'sz.example.test'; mac = '00:11:22:33:44:55'; uip = '192.0.2.10'
        client_mac = '66:77:88:99:AA:BB'; dn = 'sz.example.test'
        url = 'http://captive.apple.com/hotspot-detect.html?a=1&b=2&q=O''Brien&quot;'; ssid = 'UTMWiFi'
    }
    $bad = @()
    if ($posts.Count -ne 1) { $bad += "expected 1 POST, got $($posts.Count)" }
    else {
        foreach ($k in $want.Keys) {
            $got = $posts[0].$k
            if ($got -cne $want[$k]) { $bad += "$k = '$got' (want '$($want[$k])')" }
        }
    }
    if ($bad.Count -eq 0) { Pass 'captive: username lowercased, password and hidden fields intact' }
    else { Fail 'captive: username lowercased, password and hidden fields intact' ($bad -join "`n") }
    if (Get-ChildItem -LiteralPath $Work -File -Filter '*.tmp') { Fail 'temporary files removed' }
    else { Pass 'temporary files removed' }

    Start-Mock @('--multiline')
    $out = Invoke-Script
    $posts = Get-Posts
    if ($posts.Count -eq 1 -and $posts[0].ssid -ceq "line1`r`nline2") {
        Pass 'line breaks in a field stay inside the value'
    } else { Fail 'line breaks in a field stay inside the value' $out }

    Start-Mock @('--redirect-307')
    Set-Content -LiteralPath (Join-Path $Work '.curlrc') -Encoding ASCII -Value 'location'
    $out = Invoke-Script @{ CURL_HOME = $Work }
    if ((Get-Posts).Count -eq 1 -and (Get-Log) -match 'logged in as testuser') {
        Pass 'redirect: password posted only to the form action'
    } else { Fail 'redirect: password posted only to the form action' $out }

    Start-Mock @('--action', "$Base/SubscriberPortal/hotspotlogin?field=[1-2]")
    $out = Invoke-Script
    if ((Get-Posts).Count -eq 1) { Pass 'literal URL: no expansion into multiple login requests' }
    else { Fail 'literal URL: no expansion into multiple login requests' $out }

    # --- 3. wrong password: three attempts, failure logged --------------------
    Start-Mock
    $out = Invoke-Script @{ UTM_PASS = 'wrong' }
    $n = (Get-Posts).Count
    if ($n -eq 3 -and (Get-Log) -match 'login attempt 3 failed \(response 200\)') {
        Pass 'wrong password: 3 attempts, status logged'
    } else { Fail "wrong password: 3 attempts, status logged (posts=$n)" "$out`n$(Get-Log)" }
    if ((Get-Log) -match 'password=wrong|[?&]mac=|[?&]uip=') {
        Fail 'logs omit session parameters and reflected form data'
    } else { Pass 'logs omit session parameters and reflected form data' }

    # --- 4. form action outside the allowed pattern: password not sent ------
    Start-Mock @('--action', 'https://evil.example.com/SubscriberPortal/hotspotlogin')
    $out = Invoke-Script
    if ((Get-Log) -match 'refusing to send password' -and (Get-Posts).Count -eq 0) {
        Pass 'foreign form action: refuses, sends nothing'
    } else { Fail 'foreign form action: refuses, sends nothing' "$out`n$(Get-Log)" }

    # --- 5. default pattern refuses a non-utm.my action ---------------------
    Start-Mock
    $out = Invoke-Script @{ UTMWIFI_ACTION_PATTERN = '' }
    if ((Get-Log) -match 'refusing to send password' -and (Get-Posts).Count -eq 0) {
        Pass 'default pattern: only https://*.utm.my is allowed'
    } else { Fail 'default pattern: only https://*.utm.my is allowed' "$out`n$(Get-Log)" }

    $out = Invoke-Script @{ UTM_USER = ''; UTM_PASS = '' }
    if ((Get-Log) -match 'refusing to send password' -and (Get-Posts).Count -eq 0) {
        Pass 'test pattern cannot authorize stored credentials'
    } else { Fail 'test pattern cannot authorize stored credentials' $out }

    # --- 6. dry run sends nothing --------------------------------------------
    Start-Mock
    $out = Invoke-Script @{ DRY_RUN = '1' }
    if ($out -match [regex]::Escape("DRY RUN: would POST to $Base/SubscriberPortal/hotspotlogin") -and
        $out -match 'ssid=UTMWiFi' -and (Get-Posts).Count -eq 0) {
        Pass 'dry run: parses, sends nothing'
    } else { Fail 'dry run: parses, sends nothing' $out }

    # --- 7. -Loop with an unreachable probe: failure logged once ------------
    Stop-Mock
    Remove-Item -LiteralPath $LogFile -ErrorAction SilentlyContinue
    $env:LOCALAPPDATA = $Work; $env:PROBE = 'http://127.0.0.1:1/'
    $loop = Start-Process -FilePath $Shell -PassThru -NoNewWindow -ArgumentList @(
        '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "`"$Script`"", '-Loop', '-Interval', '1')
    # On Windows a refused loopback connect takes ~2 s (SYN retries), and each
    # check probes twice, so wait for the first failure line (up to 60 s), then
    # give the loop time for several more checks before counting.
    $deadline = (Get-Date).AddSeconds(60)
    while ((Get-Date) -lt $deadline -and -not ((Get-Log) -match 'probe failed')) {
        Start-Sleep -Milliseconds 500
    }
    Start-Sleep -Seconds 12
    Stop-Process -Id $loop.Id -Force
    $n = @((Get-Log) -split "`n" | Where-Object { $_ -match 'probe failed' }).Count
    if ($n -eq 1) { Pass 'loop + unreachable: repeated failure logged once' }
    else { Fail "loop + unreachable: repeated failure logged once (got $n)" (Get-Log) }
} finally {
    Stop-Mock
    Remove-Item -Recurse -Force -LiteralPath $Work -ErrorAction SilentlyContinue
}

Write-Host ''
if ($script:Failed -eq 0) { Write-Host 'All tests passed.' } else { Write-Host "$($script:Failed) test(s) failed." }
exit $script:Failed
