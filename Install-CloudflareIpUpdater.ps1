[CmdletBinding()]
param(
    [string]$TaskName = 'Cloudflare IPv4 DNS Updater',
    [int]$IntervalMinutes = 15
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$principal = [Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()
if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    throw 'Run this installer from an elevated PowerShell window (Run as administrator).'
}

$scriptPath = Join-Path $PSScriptRoot 'Update-CloudflareDns.ps1'
$configPath = Join-Path $PSScriptRoot 'config.json'
if (-not (Test-Path $scriptPath) -or -not (Test-Path $configPath)) {
    throw 'Create config.json before installing the scheduled task.'
}
$powershellPath = Join-Path $env:WINDIR 'System32\WindowsPowerShell\v1.0\powershell.exe'
if (-not (Test-Path $powershellPath)) {
    throw "Windows PowerShell executable not found: $powershellPath"
}
$action = New-ScheduledTaskAction -Execute $powershellPath -Argument "-NoLogo -NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File `"$scriptPath`" -ConfigPath `"$configPath`""
$trigger = New-ScheduledTaskTrigger -Once -At (Get-Date).AddMinutes(1) -RepetitionInterval (New-TimeSpan -Minutes $IntervalMinutes)
$principal = New-ScheduledTaskPrincipal -UserId 'SYSTEM' -LogonType ServiceAccount -RunLevel Highest
$settings = New-ScheduledTaskSettingsSet -Hidden -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries
Register-ScheduledTask -TaskName $TaskName -Action $action -Trigger $trigger -Principal $principal -Settings $settings -Description 'Keeps Cloudflare A records synchronized with the current public IPv4 address.' -Force | Out-Null
Write-Output "Installed '$TaskName' to run every $IntervalMinutes minutes as SYSTEM."
Write-Output 'Run the task manually once from Task Scheduler to verify permissions and configuration.'
