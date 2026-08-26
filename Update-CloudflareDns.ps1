[CmdletBinding()]
param(
    [string]$ConfigPath = (Join-Path $PSScriptRoot 'config.json'),
    [switch]$VerifyCloudflareWrite,
    [switch]$VerifyIisRestart
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$script:Config = $null

function Write-Log {
    param([string]$Message)
    $timestamp = Get-Date -Format 'yyyy-MM-dd HH:mm:ss'
    $line = "[$timestamp] $Message"
    Write-Output $line

    if ($null -ne $script:Config -and -not [string]::IsNullOrWhiteSpace([string]$script:Config.LogPath)) {
        $logDirectory = Split-Path -Parent $script:Config.LogPath
        if ($logDirectory -and -not (Test-Path $logDirectory)) {
            New-Item -ItemType Directory -Path $logDirectory -Force | Out-Null
        }
        Add-Content -Path $script:Config.LogPath -Value $line
    }
}

function Get-PublicIPv4 {
    $response = Invoke-RestMethod -Uri $script:Config.IpCheckUrl -Method Get -TimeoutSec 20
    $candidate = if ($response -is [string]) { $response.Trim() } else { [string]$response.ip }
    $parsed = $null
    if (-not [System.Net.IPAddress]::TryParse($candidate, [ref]$parsed) -or $parsed.AddressFamily -ne [System.Net.Sockets.AddressFamily]::InterNetwork) {
        throw "IP check endpoint returned an invalid IPv4 address: '$candidate'"
    }
    return $candidate
}

function Invoke-CloudflareApi {
    param(
        [ValidateSet('Get', 'Put')][string]$Method,
        [string]$Uri,
        [object]$Body
    )
    $headers = @{ Authorization = "Bearer $script:apiToken"; 'Content-Type' = 'application/json' }
    $request = @{ Method = $Method; Uri = $Uri; Headers = $headers; TimeoutSec = 30 }
    if ($null -ne $Body) {
        $request.Body = ($Body | ConvertTo-Json -Depth 10 -Compress)
    }
    Invoke-RestMethod @request
}

function Send-Notification {
    param(
        [string]$Subject,
        [string]$Body
    )

    if ($null -eq $script:Config -or -not [bool]$script:Config.EmailNotifications) { return }
    $password = [string]$script:Config.SmtpPassword
    if ([string]::IsNullOrWhiteSpace($password)) { $password = $env:CF_UPDATER_SMTP_PASSWORD }
    if ([string]::IsNullOrWhiteSpace($password)) { throw 'EmailNotifications is enabled but no SmtpPassword or CF_UPDATER_SMTP_PASSWORD is configured.' }

    $securePassword = ConvertTo-SecureString $password -AsPlainText -Force
    $credential = New-Object System.Management.Automation.PSCredential ([string]$script:Config.SmtpUsername, $securePassword)
    Send-MailMessage -SmtpServer ([string]$script:Config.SmtpServer) -Port ([int]$script:Config.SmtpPort) -UseSsl -Credential $credential -From ([string]$script:Config.EmailFrom) -To ([string]$script:Config.EmailTo) -Subject $Subject -Body $Body -ErrorAction Stop
    Write-Log "Email notification sent: $Subject"
}

function Restart-IisServiceAndVerify {
    param([string]$ServiceName)

    Restart-Service -Name $ServiceName -Force -ErrorAction Stop
    $deadline = [DateTime]::UtcNow.AddSeconds([int]$script:Config.IisRestartTimeoutSeconds)
    do {
        $service = Get-Service -Name $ServiceName -ErrorAction Stop
        if ($service.Status -eq [ServiceProcess.ServiceControllerStatus]::Running) {
            Write-Log "IIS service $ServiceName restarted successfully and is running."
            return
        }
        Start-Sleep -Seconds 1
    } while ([DateTime]::UtcNow -lt $deadline)

    throw "IIS service $ServiceName did not reach Running within $($script:Config.IisRestartTimeoutSeconds) seconds."
}

trap {
    $errorMessage = $_.Exception.Message
    try { Write-Log "ERROR: $errorMessage" } catch { }
    try { Send-Notification -Subject "Cloudflare updater error" -Body $errorMessage } catch { try { Write-Log "ERROR: email notification failed: $($_.Exception.Message)" } catch { } }
    exit 1
}

if (-not (Test-Path $ConfigPath)) {
    throw "Configuration file not found: $ConfigPath. Copy config.example.json to config.json and edit it."
}
$script:Config = Get-Content -Raw -Path $ConfigPath | ConvertFrom-Json
$configDirectory = Split-Path -Parent (Resolve-Path -LiteralPath $ConfigPath)
foreach ($pathProperty in @('StatePath', 'LogPath')) {
    if (-not [System.IO.Path]::IsPathRooted([string]$script:Config.$pathProperty)) {
        $script:Config.$pathProperty = Join-Path $configDirectory $script:Config.$pathProperty
    }
}
$script:apiToken = if (-not [string]::IsNullOrWhiteSpace([string]$script:Config.ApiToken)) { [string]$script:Config.ApiToken } else { $env:CF_API_TOKEN }
if ([string]::IsNullOrWhiteSpace($script:apiToken)) {
    throw 'Set ApiToken in config.json or CF_API_TOKEN as a user environment variable.'
}
foreach ($property in @('ZoneName', 'RecordNames', 'IpCheckUrl', 'StatePath', 'LogPath', 'IisRestartTimeoutSeconds')) {
    if ([string]::IsNullOrWhiteSpace([string]$script:Config.$property)) {
        throw "Required configuration value is missing: $property"
    }
}
if ([int]$script:Config.IisRestartTimeoutSeconds -lt 1) {
    throw 'IisRestartTimeoutSeconds must be at least 1.'
}
if ([bool]$script:Config.EmailNotifications) {
    foreach ($property in @('SmtpServer', 'SmtpPort', 'SmtpUsername', 'EmailFrom', 'EmailTo')) {
        if ([string]::IsNullOrWhiteSpace([string]$script:Config.$property)) { throw "EmailNotifications is enabled but $property is missing." }
    }
}

[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
$state = $null
if (Test-Path $script:Config.StatePath) {
    try { $state = Get-Content -Raw -Path $script:Config.StatePath | ConvertFrom-Json } catch { Write-Log 'Existing state file is unreadable; continuing without cached state.' }
}

$currentIp = Get-PublicIPv4
Write-Log "Detected public IPv4: $currentIp"
if ($state -and $state.LastKnownIp -eq $currentIp) {
    Write-Log 'Public IPv4 matches the last successful state; checking Cloudflare anyway.'
}

$zoneLookup = Invoke-CloudflareApi -Method Get -Uri "https://api.cloudflare.com/client/v4/zones?name=$([uri]::EscapeDataString($script:Config.ZoneName))&status=active&per_page=1"
if (-not $zoneLookup.success -or $zoneLookup.result.Count -ne 1) {
    throw "Could not resolve exactly one active Cloudflare zone for '$($script:Config.ZoneName)'."
}
$zoneId = $zoneLookup.result[0].id

$changed = $false
foreach ($recordName in @($script:Config.RecordNames)) {
    $recordLookup = Invoke-CloudflareApi -Method Get -Uri "https://api.cloudflare.com/client/v4/zones/$zoneId/dns_records?type=A&name=$([uri]::EscapeDataString($recordName))&per_page=100"
    if (-not $recordLookup.success -or $recordLookup.result.Count -ne 1) {
        throw "Expected exactly one A record named '$recordName', found $($recordLookup.result.Count)."
    }
    $record = $recordLookup.result[0]
    Write-Log "Cloudflare record $recordName currently points to $($record.content)"

    $isCurrent = $record.content -eq $currentIp
    if ($isCurrent -and -not $VerifyCloudflareWrite) {
        Write-Log "Cloudflare record $recordName is already current."
        continue
    }

    $body = [ordered]@{
        type = 'A'
        name = $record.name
        content = $currentIp
        ttl = [int]$record.ttl
        proxied = [bool]$record.proxied
    }
    $update = Invoke-CloudflareApi -Method Put -Uri "https://api.cloudflare.com/client/v4/zones/$zoneId/dns_records/$($record.id)" -Body $body
    if (-not $update.success) { throw "Cloudflare rejected the DNS record update for '$recordName'." }
    if ($isCurrent) {
        Write-Log "Verified Cloudflare write for $recordName at $currentIp"
    } else {
        Write-Log "Updated Cloudflare DNS record $recordName from $($record.content) to $currentIp"
        $changed = $true
    }
}

if (($changed -or $VerifyIisRestart) -and [bool]$script:Config.RestartIis) {
    if ($VerifyIisRestart -and -not $changed) {
        Write-Log 'IIS restart verification requested; DNS records are already current.'
    }
    foreach ($serviceName in @($script:Config.IisServices)) {
        Restart-IisServiceAndVerify -ServiceName $serviceName
    }
}

$result = [ordered]@{ LastKnownIp = $currentIp; LastCloudflareIp = $currentIp; LastCheckedUtc = [DateTime]::UtcNow.ToString('o'); LastChanged = $changed }

$stateDirectory = Split-Path -Parent $script:Config.StatePath
if ($stateDirectory -and -not (Test-Path $stateDirectory)) { New-Item -ItemType Directory -Path $stateDirectory -Force | Out-Null }
$result | ConvertTo-Json | Set-Content -Path $script:Config.StatePath -Encoding UTF8

if ($changed) {
    Send-Notification -Subject "Cloudflare DNS updated to $currentIp" -Body "Cloudflare DNS records were updated to $currentIp and configured IIS services were restarted and verified as running.`n`nSee the updater log for details."
}
