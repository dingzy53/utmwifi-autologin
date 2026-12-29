<#
.SYNOPSIS
    Install/uninstall test for windows/install-windows.ps1 (run on a Windows CI machine).

.DESCRIPTION
    Pre-creates the DPAPI credential file so the installer does not prompt, installs,
    checks the scheduled task and the stored credentials, then uninstalls and checks
    that everything is gone. Changes the current user's scheduled tasks: meant for
    disposable CI machines.
#>
$ErrorActionPreference = 'Stop'
$TaskName  = 'UTMWiFi Auto-Login'
$AppDir    = Join-Path $env:LOCALAPPDATA 'utmwifi-autologin'
$CredFile  = Join-Path $AppDir 'credential.xml'
# The installer and scheduled task both invoke the copied script. Neither
# should make live requests on the runner.
$source = Join-Path ([IO.Path]::GetTempPath()) ([guid]::NewGuid().ToString())
New-Item -ItemType Directory -Path $source | Out-Null
$Installer = Join-Path $source 'install-windows.ps1'
Copy-Item -LiteralPath (Join-Path (Split-Path -Parent $PSScriptRoot) 'windows\install-windows.ps1') -Destination $Installer
Set-Content -LiteralPath (Join-Path $source 'utmwifi-login.ps1') -Value 'exit 0' -Encoding ASCII
$script:Failed = 0
function Check([bool]$Ok, [string]$Name) {
    if ($Ok) { Write-Host "PASS  $Name" } else { Write-Host "FAIL  $Name"; $script:Failed++ }
}

# Credentials as the installer would save them.
New-Item -ItemType Directory -Force -Path $AppDir | Out-Null
$secure = ConvertTo-SecureString 'ci-secret' -AsPlainText -Force
New-Object System.Management.Automation.PSCredential ('ciuser', $secure) | Export-Clixml $CredFile

& $Installer
$task = Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
Check ($null -ne $task) 'task registered'
if ($task) {
    $a = $task.Actions[0]
    Check ($a.Execute -eq 'conhost.exe' -and $a.Arguments -like '--headless powershell.exe*-Loop') 'task runs the script hidden, in -Loop mode'
    Check ($task.Settings.MultipleInstances -eq 'IgnoreNew') 'task ignores new instances while running'
    Check ($task.Settings.ExecutionTimeLimit -eq 'PT0S') 'task has no time limit'
    Check ($task.Principal.RunLevel -eq 'Limited') 'task runs without admin rights'
    Write-Host "      triggers: $(($task.Triggers | ForEach-Object { $_.CimClass.CimClassName }) -join ', ')"
}
Check ((Get-Content -LiteralPath (Join-Path $AppDir 'utmwifi-login.ps1')) -eq 'exit 0') 'offline stub copied'
$c = Import-Clixml $CredFile
Check ($c.UserName -eq 'ciuser' -and $c.GetNetworkCredential().Password -eq 'ci-secret') 'credentials decrypt (DPAPI)'
Check ((Get-Content $CredFile -Raw) -notmatch 'ci-secret') 'password not stored in plain text'

$keep = Join-Path $AppDir 'keep'
New-Item -ItemType File -Path $keep | Out-Null
. $Installer -Uninstall
Check (Test-LoginProcess @{ Name = 'powershell.exe'; CommandLine = "powershell.exe -File `"$Script`" -Loop" }) 'find the scheduled loop'
Check (-not (Test-LoginProcess @{ Name = 'notepad.exe'; CommandLine = "notepad.exe `"$Script`"" })) 'ignore an editor with the script open'
Check (-not (Test-LoginProcess @{ Name = 'powershell.exe'; CommandLine = "powershell.exe -File `"$Script.bak`" -Loop" })) 'ignore similar script names'
Check ($null -eq (Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue)) 'uninstall removes the task'
Check (Test-Path $keep) 'uninstall leaves unrelated files alone'
Check (-not (Test-Path $CredFile)) 'uninstall removes credentials'
Check (-not (Test-Path (Join-Path $AppDir 'utmwifi-login.ps1'))) 'uninstall removes the script'
Remove-Item -LiteralPath $keep -ErrorAction SilentlyContinue
& $Installer -Uninstall
Check (-not (Test-Path $AppDir)) 'uninstall removes the empty directory'
Remove-Item -LiteralPath $source -Recurse -Force

Write-Host ''
if ($script:Failed -eq 0) { Write-Host 'All install tests passed.' } else { Write-Host "$($script:Failed) install test(s) failed." }
exit $script:Failed
