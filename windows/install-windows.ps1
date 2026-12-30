<#
.SYNOPSIS
    Install UTMWiFi auto-login on Windows 11 as a per-user scheduled task (no admin).

.DESCRIPTION
    - Copies utmwifi-login.ps1 to %LOCALAPPDATA%\utmwifi-autologin\
    - Saves your UTMID and password to %LOCALAPPDATA%\utmwifi-autologin\credential.xml.
      The password is encrypted with Windows DPAPI: only this Windows user on this PC
      can decrypt it.
    - Registers the scheduled task "UTMWiFi Auto-Login". It runs the script in -Loop
      mode (a check every 30 s) while you are logged in. Its trigger fires every
      5 minutes; if the loop is already running the new start is ignored, so the
      trigger is only a watchdog that restarts the loop after a crash, a reboot or a
      logon.
    - The task starts the script through "conhost.exe --headless", so no console
      window flashes on screen.

.PARAMETER Reset
    Ask for the UTMID and password again even if they are already stored.

.PARAMETER Uninstall
    Remove the task, the script, the stored credentials and the log.

.EXAMPLE
    powershell -NoProfile -ExecutionPolicy Bypass -File .\install-windows.ps1

.EXAMPLE
    powershell -NoProfile -ExecutionPolicy Bypass -File .\install-windows.ps1 -Uninstall
#>
[CmdletBinding()]
param([switch]$Reset, [switch]$Uninstall)

$ErrorActionPreference = 'Stop'
if ([Environment]::OSVersion.Platform -ne [PlatformID]::Win32NT) {
    throw 'This installer requires Windows. Export-Clixml cannot encrypt credentials on this platform.'
}
$TaskName = 'UTMWiFi Auto-Login'
$AppDir   = Join-Path $env:LOCALAPPDATA 'utmwifi-autologin'
$Script   = Join-Path $AppDir 'utmwifi-login.ps1'
$CredFile = Join-Path $AppDir 'credential.xml'
$LogFile  = Join-Path $AppDir 'utmwifi-autologin.log'

function Test-LoginProcess($ProcessInfo) {
    # Match the task's final arguments literally, including any brackets in the path.
    $file = [regex]::Escape($Script)
    $ProcessInfo.Name -in @('conhost.exe', 'powershell.exe') -and
        $ProcessInfo.CommandLine -match ('\s-File\s+(?:"{0}"|{0})\s+-Loop\s*$' -f $file)
}

if ($Uninstall) {
    Stop-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
    Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false -ErrorAction SilentlyContinue
    # The task runs as conhost.exe -> powershell.exe. Leave editors and other scripts alone.
    $procs = @(Get-CimInstance Win32_Process | Where-Object { Test-LoginProcess $_ })
    foreach ($p in $procs) { Stop-Process -Id $p.ProcessId -Force -ErrorAction SilentlyContinue }
    foreach ($p in $procs) { Wait-Process -Id $p.ProcessId -Timeout 10 -ErrorAction SilentlyContinue }
    foreach ($file in @($CredFile, $Script, $LogFile)) {
        for ($i = 0; $i -lt 5 -and (Test-Path -LiteralPath $file -PathType Leaf); $i++) {
            Remove-Item -LiteralPath $file -Force -ErrorAction SilentlyContinue
            if (Test-Path -LiteralPath $file) { Start-Sleep -Seconds 1 }
        }
        if (Test-Path -LiteralPath $file) { throw "Could not remove $file" }
    }
    if ((Test-Path -LiteralPath $AppDir) -and -not (Get-ChildItem -LiteralPath $AppDir -Force)) {
        [IO.Directory]::Delete($AppDir)
    }
    Write-Host 'Removed the scheduled task, script, credentials and log.'
    return
}

New-Item -ItemType Directory -Force -Path $AppDir | Out-Null
Copy-Item -Force -LiteralPath (Join-Path $PSScriptRoot 'utmwifi-login.ps1') -Destination $Script

# Credentials (DPAPI-encrypted, this user + this PC only).
if ($Reset -or -not (Test-Path -LiteralPath $CredFile)) {
    $user = Read-Host 'UTMID'
    $pass = Read-Host 'Password' -AsSecureString
    $cred = New-Object System.Management.Automation.PSCredential ($user.Trim().ToLowerInvariant(), $pass)
    $cred | Export-Clixml -LiteralPath $CredFile
    Write-Host "Saved credentials to $CredFile (encrypted for $env:USERNAME on this PC)."
} else {
    Write-Host 'Keeping stored credentials (use -Reset to change them).'
}

# Scheduled task: hidden console, -Loop, watchdog trigger every 5 minutes.
$psArgs = "-NoProfile -NonInteractive -ExecutionPolicy Bypass -File `"$Script`" -Loop"
$action = New-ScheduledTaskAction -Execute 'conhost.exe' `
          -Argument "--headless powershell.exe $psArgs" -WorkingDirectory $env:USERPROFILE
          # (not $AppDir: a running task's working directory cannot be deleted on uninstall)
$trigger = New-ScheduledTaskTrigger -Once -At (Get-Date).AddMinutes(1) `
           -RepetitionInterval (New-TimeSpan -Minutes 5)
$settings = New-ScheduledTaskSettingsSet `
    -MultipleInstances IgnoreNew `
    -ExecutionTimeLimit ([TimeSpan]::Zero) `
    -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries `
    -StartWhenAvailable `
    -RestartCount 999 -RestartInterval (New-TimeSpan -Minutes 1)
$principal = New-ScheduledTaskPrincipal -UserId "$env:USERDOMAIN\$env:USERNAME" -LogonType Interactive -RunLevel Limited

$logon = New-ScheduledTaskTrigger -AtLogOn -User "$env:USERDOMAIN\$env:USERNAME"
$desc = 'Re-logs in to the UTMWiFi captive portal automatically (utmwifi-autologin).'

Stop-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
try {
    # Start right at logon too. Some systems refuse logon triggers without admin rights.
    Register-ScheduledTask -TaskName $TaskName -Action $action -Trigger @($trigger, $logon) `
        -Settings $settings -Principal $principal -Description $desc -Force | Out-Null
} catch {
    Write-Host 'Logon trigger not allowed without admin rights; using the 5-minute trigger only.'
    Register-ScheduledTask -TaskName $TaskName -Action $action -Trigger $trigger `
        -Settings $settings -Principal $principal -Description $desc -Force | Out-Null
}
try {
    Start-ScheduledTask -TaskName $TaskName
} catch {
    # Interactive tasks cannot start without a logged-on desktop session (e.g. CI).
    Write-Host "Could not start the task now ($($_.Exception.Message)); it starts with the next trigger."
}

Write-Host "Installed scheduled task '$TaskName'. Running one check now:"
& powershell.exe -NoProfile -ExecutionPolicy Bypass -File $Script -Show
Write-Host ''
Write-Host "Task state:  Get-ScheduledTask -TaskName '$TaskName' | Select-Object State"
Write-Host "Log:         Get-Content -LiteralPath '$LogFile' -Wait -Tail 20"
