<#
.SYNOPSIS
    Secure Identity Importer for DTK.
.DESCRIPTION
    Imports cookie jars into DTK's identity pool via file or standard input.
    Validates session markers, tests live connectivity, and verifies rotation.
    Never prints cookie values to standard output or logs.
#>
[CmdletBinding()]
param(
    [Parameter(Position=0)]
    [ValidateSet("tiktok", "douyin", "bilibili")]
    [string]$Platform = "tiktok",

    [Parameter(ParameterSetName="File")]
    [string]$CookieFile,

    [Parameter(ParameterSetName="Stdin")]
    [switch]$FromStdin,

    [string]$UserAgent,
    [string]$Note,
    [switch]$DryRun,
    [switch]$Reserved,
    [string]$Port = $env:DTK_BIND_PORT,
    [string]$ApiKey = $env:DTK_MCP_API_KEY
)

$ErrorActionPreference = "Stop"

$ScriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$DtkRoot = Split-Path -Parent $ScriptDir
Set-Location $DtkRoot

# Resolve Port
if (-not $Port) {
    if (Test-Path ".env") {
        $portLine = Get-Content ".env" | Where-Object { $_ -match '^\s*DTK_BIND_PORT\s*=\s*(.+)$' } | Select-Object -First 1
        if ($portLine -match '^\s*DTK_BIND_PORT\s*=\s*(.+)$') {
            $Port = $matches[1].Trim()
        }
    }
}
if (-not $Port) { $Port = "8008" }

# Resolve Identity Operator API Key (with fallback to MCP/Admin key)
if (-not $ApiKey) {
    $keysFile = Join-Path $DtkRoot "deploy/local-keys.env"
    if (Test-Path $keysFile) {
        foreach ($line in Get-Content $keysFile) {
            if ($line -match '^\s*DTK_IDENTITY_API_KEY\s*=\s*(.+)$') {
                $ApiKey = $matches[1].Trim()
            }
        }
        if (-not $ApiKey) {
            foreach ($line in Get-Content $keysFile) {
                if ($line -match '^\s*DTK_MCP_API_KEY\s*=\s*(.+)$') {
                    $ApiKey = $matches[1].Trim()
                }
            }
        }
    }
}
if (-not $ApiKey) {
    Write-Error "ERROR: Identity API key not found in deploy/local-keys.env or environment (DTK_IDENTITY_API_KEY or DTK_MCP_API_KEY)."
    exit 1
}

# Read Cookie Data safely
$cookieData = $null
if ($CookieFile) {
    if (-not (Test-Path $CookieFile)) {
        Write-Error "ERROR: Cookie file not found: $CookieFile"
        exit 1
    }
    $cookieData = [System.IO.File]::ReadAllText((Resolve-Path $CookieFile).Path)
} elseif ($FromStdin) {
    Write-Host "Reading cookies from stdin (Ctrl+Z and Enter when done)..." -ForegroundColor Yellow
    $cookieData = [Console]::In.ReadToEnd()
} else {
    Write-Error "ERROR: Must provide either -CookieFile <path> or -FromStdin."
    exit 1
}

if ([string]::IsNullOrWhiteSpace($cookieData)) {
    Write-Error "ERROR: Empty cookie data provided."
    exit 1
}

Write-Host "================================================================================" -ForegroundColor Cyan
Write-Host "                       DTK SECURE IDENTITY IMPORTER                             " -ForegroundColor Cyan
Write-Host "================================================================================" -ForegroundColor Cyan
Write-Host "Platform : $Platform"
Write-Host "DryRun   : $(if ($DryRun) { 'YES' } else { 'NO' })"
Write-Host "Reserved : $(if ($Reserved) { 'YES' } else { 'NO' })"
Write-Host "Payload  : $($cookieData.Length) characters received (values hidden)"

# Detect known session markers
$sessionMarkers = @("sessionid", "sessionid_ss", "sid_tt", "sid_guard", "uid_tt", "sid_ucp_v1")
$foundMarkers = @()
foreach ($marker in $sessionMarkers) {
    if ($cookieData -match "(?i)\b$marker\b") {
        $foundMarkers += $marker
    }
}

if ($foundMarkers.Count -gt 0) {
    Write-Host "Detected Session Markers: $($foundMarkers -join ', ')" -ForegroundColor Green
    if (-not $UserAgent) {
        if ($DryRun) {
            Write-Host "WARNING: No User-Agent provided for authenticated cookie jar. Emulated browser session will use default." -ForegroundColor Yellow
            $UserAgent = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/146.0.0.0 Safari/537.36"
        } else {
            Write-Error "ABORT: Authenticated cookie jar requires an explicit -UserAgent matching the originating browser session to prevent account flag. Please specify -UserAgent '<browser UA>'."
            exit 1
        }
    }
} else {
    Write-Host "Notice: No authenticated session markers detected (guest/testing cookie jar)." -ForegroundColor Yellow
    if (-not $UserAgent) {
        $UserAgent = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/146.0.0.0 Safari/537.36"
    }
}

$importPayload = [ordered]@{
    "platform"   = $Platform
    "cookies"    = $cookieData
    "user_agent" = $UserAgent
    "dry_run"    = [bool]$DryRun
    "reserved"   = [bool]$Reserved
}
if ($Note) { $importPayload["note"] = $Note }

$jsonBody = $importPayload | ConvertTo-Json -Depth 4

$BaseUrl = "http://127.0.0.1:$Port"
# Transport security rule: reject non-loopback HTTP
if ($BaseUrl -match '^http://' -and $BaseUrl -notmatch '^http://(127\.0\.0\.1|localhost)(:\d+)?/?$') {
    Write-Error "TRANSPORT ERROR: Non-loopback base URL ($BaseUrl) must use HTTPS."
    exit 1
}
$Headers = @{
    "Authorization" = "Bearer $ApiKey"
    "Content-Type"  = "application/json"
}

Write-Host "`nSubmitting import request to DTK API ($BaseUrl)..." -ForegroundColor Yellow
try {
    $resp = Invoke-RestMethod -Uri "$BaseUrl/api/v1/admin/identities/import" -Method Post -Headers $Headers -Body $jsonBody
} catch {
    Write-Host "`nImport Failed:" -ForegroundColor Red
    if ($_.ErrorDetails.Message) {
        Write-Host $_.ErrorDetails.Message -ForegroundColor Red
    } else {
        Write-Host $_.Exception.Message -ForegroundColor Red
    }
    exit 1
}

$report = $resp.data.report
Write-Host "`n--- Import Report ---" -ForegroundColor Cyan
$storedColor = if ($resp.data.stored) { "Green" } else { "Yellow" }
$usableColor = if ($report.usable) { "Green" } else { "Red" }
$authColor = if ($report.authenticated) { "Green" } else { "Yellow" }

Write-Host "Stored               : $($resp.data.stored)" -ForegroundColor $storedColor
if ($resp.data.identity_id) {
    Write-Host "Identity ID          : $($resp.data.identity_id)" -ForegroundColor Green
}
Write-Host "Platform Detected    : $($report.platform)"
Write-Host "Format Detected      : $($report.detected_format)"
Write-Host "Usable               : $($report.usable)" -ForegroundColor $usableColor
Write-Host "Authenticated (Login): $($report.authenticated)" -ForegroundColor $authColor
Write-Host "Parsed Cookie Names  : $($report.cookie_names -join ', ')"

if ($report.warnings -and $report.warnings.Count -gt 0) {
    Write-Host "`nWarnings:" -ForegroundColor Yellow
    foreach ($w in $report.warnings) {
        Write-Host "  - $w" -ForegroundColor Yellow
    }
}

if ($DryRun) {
    Write-Host "`n[Dry run complete - no identity was stored]" -ForegroundColor Cyan
    Write-Host "================================================================================" -ForegroundColor Cyan
    exit 0
}

if (-not $resp.data.stored -or -not $resp.data.identity_id) {
    Write-Error "Identity was not stored by DTK."
    exit 1
}

$id = $resp.data.identity_id

# Probe newly imported identity
Write-Host "`n--- Probing Identity with Live Request ---" -ForegroundColor Yellow
$probeOutput = docker exec dtk-api-1 dtk identity test $id 2>&1
$probeOutput | Out-String | Write-Host

if ($probeOutput -match "ok\s+identity answered") {
    Write-Host "`nSUCCESS: Identity probed and verified healthy." -ForegroundColor Green
} else {
    Write-Host "`nWARNING: Identity probe did not report success. Check probe output above." -ForegroundColor Yellow
}

# Verify appearance in pool
Write-Host "`n--- Pool Verification ---" -ForegroundColor Cyan
$poolOutput = docker exec dtk-api-1 dtk identity list 2>&1 | Select-String $id.Substring(0, 8)
if ($poolOutput) {
    Write-Host "Identity is active in pool: $poolOutput" -ForegroundColor Green
} else {
    Write-Host "Identity ID prefix $($id.Substring(0, 8)) not found in pool listing." -ForegroundColor Yellow
}

Write-Host "================================================================================" -ForegroundColor Cyan
