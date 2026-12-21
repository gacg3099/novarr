# NovaGrab autostart (optional).
# Run once from the NovaGrab folder to start NovaGrab.exe at logon:
#   powershell -ExecutionPolicy Bypass -File .\install-autostart.ps1
# Remove it again with:
#   powershell -ExecutionPolicy Bypass -File .\install-autostart.ps1 -Remove
# Pure ASCII, PowerShell 5.1. Touches nothing else.
[CmdletBinding()]
param([switch]$Remove)

$ErrorActionPreference = "Stop"
$taskName = "NovaGrab"
$exe = Join-Path (Split-Path -Parent $MyInvocation.MyCommand.Path) "NovaGrab.exe"

if ($Remove) {
    if (Get-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue) {
        Unregister-ScheduledTask -TaskName $taskName -Confirm:$false
        Write-Host "Removed scheduled task '$taskName'."
    } else {
        Write-Host "No scheduled task '$taskName' found; nothing to remove."
    }
    return
}

if (-not (Test-Path -LiteralPath $exe)) {
    Write-Host "NovaGrab.exe not found beside this script: $exe"
    Write-Host "Copy NovaGrab.exe into this folder first, then run again."
    return
}

$action = New-ScheduledTaskAction -Execute $exe -WorkingDirectory (Split-Path -Parent $exe)
$trigger = New-ScheduledTaskTrigger -AtLogOn -User $env:USERNAME
$settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -ExecutionTimeLimit (New-TimeSpan -Hours 0)
Register-ScheduledTask -TaskName $taskName -Action $action -Trigger $trigger -Settings $settings -Force | Out-Null
Write-Host "Scheduled task '$taskName' created: NovaGrab.exe starts at logon."
Write-Host "It will not open a browser unless 'Open browser on start' is ticked in the tray menu."
