<#
.SYNOPSIS
    DTK Feature Readiness and Capability Status Reporter
.DESCRIPTION
    Queries DTK system, capabilities, identity pool, storage, and MCP endpoints
    to produce a comprehensive status report on deployment feature-readiness.
#>
[CmdletBinding()]
param(
    [string]$Port = $env:DTK_BIND_PORT,
    [string]$ApiKey = $env:DTK_MCP_API_KEY,
    [switch]$AsJson
)

$ErrorActionPreference = "Stop"

$ScriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$DtkRoot = Split-Path -Parent $ScriptDir
Set-Location $DtkRoot

# 1. Resolve Port
if (-not $Port) {
    if (Test-Path ".env") {
        $portLine = Get-Content ".env" | Where-Object { $_ -match '^\s*DTK_BIND_PORT\s*=\s*(.+)$' } | Select-Object -First 1
        if ($portLine -match '^\s*DTK_BIND_PORT\s*=\s*(.+)$') {
            $Port = $matches[1].Trim()
        }
    }
}
if (-not $Port) { $Port = "8008" }

# 2. Resolve API Key
if (-not $ApiKey) {
    $keysFile = Join-Path $DtkRoot "deploy/local-keys.env"
    if (Test-Path $keysFile) {
        foreach ($line in Get-Content $keysFile) {
            if ($line -match '^\s*DTK_MCP_API_KEY\s*=\s*(.+)$') {
                $ApiKey = $matches[1].Trim()
            }
        }
    }
}

$BaseUrl = "http://127.0.0.1:$Port"
$Headers = @{}
if ($ApiKey) {
    $Headers["Authorization"] = "Bearer $ApiKey"
}

Write-Host "================================================================================" -ForegroundColor Cyan
Write-Host "                 DTK FEATURE READINESS & CAPABILITY REPORT                      " -ForegroundColor Cyan
Write-Host "================================================================================" -ForegroundColor Cyan
Write-Host "Endpoint: $BaseUrl"
Write-Host "Auth Key: $(if ($ApiKey) { $ApiKey.Substring(0, [Math]::Min(12, $ApiKey.Length)) + '...' } else { 'NONE (unauthenticated)' })"
Write-Host ""

$report = [ordered]@{}

# --- Section 1: Core Infrastructure ---
Write-Host "[1/6] Querying Core Infrastructure..." -ForegroundColor Yellow
try {
    $readyz = Invoke-RestMethod -Uri "$BaseUrl/readyz" -Method Get -TimeoutSec 5
    $readyOk = ($readyz.status -eq "ok")
} catch {
    $readyOk = $false
    $readyz = @{ status = "unreachable"; error = $_.Exception.Message }
}

try {
    $sysStatusResp = Invoke-RestMethod -Uri "$BaseUrl/api/v1/system/status" -Headers $Headers -Method Get -TimeoutSec 5
    $sysStatus = $sysStatusResp.data
} catch {
    $sysStatus = $null
}

# Worker status
$workerContainers = docker ps --filter "name=dtk-worker" --format "{{.Status}}" 2>$null
$workerRunning = if ($workerContainers -match "Up") { "RUNNING" } else { "UNKNOWN" }

$comp = if ($sysStatus) { $sysStatus.components } else { $null }

$coreStatus = [ordered]@{
    "core_api"     = if ($readyOk) { "HEALTHY" } else { "DOWN" }
    "postgres"     = if ($comp.postgres.ok) { "HEALTHY ($($comp.postgres.latency_ms)ms)" } else { "DOWN" }
    "redis"        = if ($comp.redis.ok) { "HEALTHY ($($comp.redis.latency_ms)ms)" } else { "DOWN" }
    "worker"       = $workerRunning
    "browser_rpc"  = if ($comp.browser_rpc.ok) { "HEALTHY (Chromium $($comp.browser_rpc.chromium_major), $($comp.browser_rpc.warm_contexts) warm)" } else { "DISABLED/DOWN" }
    "downloader"   = if ($comp.downloader.ok) { "HEALTHY ($($comp.downloader.latency_ms)ms)" } else { "DISABLED/DOWN" }
}
$report["infrastructure"] = $coreStatus

foreach ($k in $coreStatus.Keys) {
    $val = $coreStatus[$k]
    $color = if ($val -match "HEALTHY|RUNNING") { "Green" } else { "Red" }
    Write-Host ("  {0,-15} : {1}" -f $k, $val) -ForegroundColor $color
}

# --- Section 2: Identity Pool ---
Write-Host "`n[2/6] Querying Identity Pool..." -ForegroundColor Yellow
$identitiesResp = $null
try {
    $identitiesResp = Invoke-RestMethod -Uri "$BaseUrl/api/v1/admin/identities" -Headers $Headers -Method Get -TimeoutSec 5
} catch {}

if ($identitiesResp -and $identitiesResp.data) {
    $allId = $identitiesResp.data
    $ttAll = $allId | Where-Object { $_.platform -eq "tiktok" }
    $ttGuest = ($ttAll | Where-Object { -not $_.authenticated }).Count
    $ttAuth = ($ttAll | Where-Object { $_.authenticated }).Count
    $poolSize = $allId.Count

    $states = ($ttAll | Group-Object state | ForEach-Object { "$($_.Name): $($_.Count)" }) -join ", "

    $idReport = [ordered]@{
        "tiktok_guest_identities"     = $ttGuest
        "tiktok_logged_in_identities" = $ttAuth
        "tiktok_identity_states"      = if ($states) { $states } else { "none" }
        "total_pool_size"             = $poolSize
    }
} else {
    $idReport = [ordered]@{
        "tiktok_guest_identities"     = "N/A (unauthorized)"
        "tiktok_logged_in_identities" = "N/A (unauthorized)"
        "tiktok_identity_states"      = "N/A"
        "total_pool_size"             = if ($sysStatus.pool.total_active) { $sysStatus.pool.total_active } else { "N/A" }
    }
}
$report["identities"] = $idReport

Write-Host ("  {0,-30} : {1}" -f "TikTok Guest Identities", $idReport.tiktok_guest_identities) -ForegroundColor Cyan
$authColor = if ($idReport.tiktok_logged_in_identities -gt 0) { "Green" } else { "Yellow" }
Write-Host ("  {0,-30} : {1}" -f "TikTok Logged-in Identities", $idReport.tiktok_logged_in_identities) -ForegroundColor $authColor
Write-Host ("  {0,-30} : {1}" -f "Identity States", $idReport.tiktok_identity_states)
Write-Host ("  {0,-30} : {1}" -f "Total Pool Size (All Platforms)", $idReport.total_pool_size)

# --- Section 3: TikTok Capabilities ---
Write-Host "`n[3/6] Querying Platform Capabilities..." -ForegroundColor Yellow
try {
    $capResp = Invoke-RestMethod -Uri "$BaseUrl/api/v1/system/capabilities" -Headers $Headers -Method Get -TimeoutSec 5
    $ttCap = $capResp.data.tiktok
} catch {
    $ttCap = $null
}

$capMap = [ordered]@{}
$targetCaps = @("search_posts", "search_authors", "hashtag_posts", "music_posts", "related_posts", "author_posts")
if ($ttCap) {
    foreach ($c in $targetCaps) {
        $entry = $ttCap | Where-Object { $_.operation -eq $c }
        if ($entry) {
            $capMap[$c] = "login: $($entry.login), paging_login: $(if ($entry.paging_login) { $entry.paging_login } else { 'none' })"
        } else {
            $capMap[$c] = "UNAVAILABLE"
        }
    }
} else {
    foreach ($c in $targetCaps) { $capMap[$c] = "N/A" }
}
$report["tiktok_capabilities"] = $capMap

foreach ($k in $capMap.Keys) {
    $val = $capMap[$k]
    $color = if ($val -match "required") { "Yellow" } else { "Green" }
    Write-Host ("  {0,-20} : {1}" -f $k, $val) -ForegroundColor $color
}

# --- Section 4: Media Storage ---
Write-Host "`n[4/6] Querying Media Storage & Ceilings..." -ForegroundColor Yellow
try {
    $storageResp = Invoke-RestMethod -Uri "$BaseUrl/api/v1/downloads/storage" -Headers $Headers -Method Get -TimeoutSec 5
    $storage = $storageResp.data
} catch {
    $storage = $null
}

$mediaReport = [ordered]@{
    "media.enabled"        = if ($storage) { $storage.enabled } else { "N/A" }
    "media.max_bytes"      = if ($storage) { "$($storage.max_bytes) ($([Math]::Round($storage.max_bytes / 1MB, 1)) MB)" } else { "N/A" }
    "media.max_file_bytes" = if ($storage) { "$($storage.max_file_bytes) ($([Math]::Round($storage.max_file_bytes / 1MB, 1)) MB)" } else { "N/A" }
    "disk_usage_media"     = if ($storage) { "$($storage.bytes_total) bytes ($([Math]::Round($storage.bytes_total / 1KB, 2)) KB)" } else { "N/A" }
    "disk_usage_db"        = if ($sysStatus.storage.db_size_bytes) { "$($sysStatus.storage.db_size_bytes) bytes ($([Math]::Round($sysStatus.storage.db_size_bytes / 1MB, 2)) MB)" } else { "N/A" }
}
$report["media_storage"] = $mediaReport

Write-Host ("  {0,-22} : {1}" -f "media.enabled", $mediaReport["media.enabled"]) -ForegroundColor Green
Write-Host ("  {0,-22} : {1}" -f "media.max_bytes", $mediaReport["media.max_bytes"])
Write-Host ("  {0,-22} : {1}" -f "media.max_file_bytes", $mediaReport["media.max_file_bytes"])
Write-Host ("  {0,-22} : {1}" -f "Disk Usage (Media)", $mediaReport["disk_usage_media"])
Write-Host ("  {0,-22} : {1}" -f "Disk Usage (DB)", $mediaReport["disk_usage_db"])

# --- Section 5: API Key & MCP Availability ---
Write-Host "`n[5/6] Probing API Key & MCP Surface..." -ForegroundColor Yellow
$apiKeyAvailable = [bool]$ApiKey
$mcpAvailable = $false
$mcpToolsCount = 0

# List API keys with name, prefix, scopes, status only (never secret)
try {
    $keysResp = Invoke-RestMethod -Uri "$BaseUrl/api/v1/admin/api-keys" -Headers @{ "X-API-Key" = $ApiKey } -Method Get -TimeoutSec 5
    if ($keysResp.success -and $keysResp.data) {
        Write-Host "  Registered API Keys:" -ForegroundColor Cyan
        foreach ($k in $keysResp.data) {
            $sc = if ($k.scopes) { ($k.scopes -join ', ') } else { 'none' }
            $statusCol = if ($k.status -eq 'active') { "Green" } else { "Yellow" }
            Write-Host ("    - {0,-20} (prefix: {1,12}) [{2}] status: {3}" -f $k.name, $k.prefix, $sc, $k.status) -ForegroundColor $statusCol
        }
    }
} catch {
    # If key does not have admin scope, skip key listing gracefully
}

if ($ApiKey) {
    try {
        $mcpBody = @'
{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2024-11-05","capabilities":{},"clientInfo":{"name":"feature-status-probe","version":"1.0"}}}
'@
        $mcpResp = Invoke-RestMethod -Uri "$BaseUrl/mcp/" -Method Post -Headers @{
            "Authorization" = "Bearer $ApiKey"
            "Content-Type"  = "application/json"
            "Accept"        = "application/json, text/event-stream"
        } -Body $mcpBody -TimeoutSec 5

        if ($mcpResp -match '"serverInfo":\{"name":"dtk"') {
            $mcpAvailable = $true
        }
    } catch {
        $mcpAvailable = $false
    }
}

$mcpReport = [ordered]@{
    "api_key_available" = if ($apiKeyAvailable) { "YES" } else { "NO" }
    "mcp_streamable_http" = if ($mcpAvailable) { "AVAILABLE (2024-11-05 spec)" } else { "UNAVAILABLE" }
}
$report["mcp"] = $mcpReport

$akColor = if ($apiKeyAvailable) { "Green" } else { "Yellow" }
$mcpColor = if ($mcpAvailable) { "Green" } else { "Red" }
Write-Host ("  {0,-22} : {1}" -f "API Key Available", $mcpReport.api_key_available) -ForegroundColor $akColor
Write-Host ("  {0,-22} : {1}" -f "MCP Streamable-HTTP", $mcpReport.mcp_streamable_http) -ForegroundColor $mcpColor

# --- Section 6: Archive & Downloads ---
Write-Host "`n[6/6] Querying Archive & Downloads Data..." -ForegroundColor Yellow
try {
    $archResp = Invoke-RestMethod -Uri "$BaseUrl/api/v1/archive/stats" -Headers $Headers -Method Get -TimeoutSec 5
    $archStats = $archResp.data
} catch {
    $archStats = $null
}

$archiveReport = [ordered]@{
    "archive_contents" = if ($archStats) { $archStats.contents } else { "N/A" }
    "archive_authors"  = if ($archStats) { $archStats.authors } else { "N/A" }
    "stored_downloads" = if ($storage) { $storage.downloads } else { "N/A" }
}
$report["archive_and_downloads"] = $archiveReport

Write-Host ("  {0,-22} : {1}" -f "Archive Contents", $archiveReport.archive_contents)
Write-Host ("  {0,-22} : {1}" -f "Archive Authors", $archiveReport.archive_authors)
Write-Host ("  {0,-22} : {1}" -f "Stored Downloads", $archiveReport.stored_downloads)

Write-Host ""
Write-Host "================================================================================" -ForegroundColor Cyan

if ($AsJson) {
    return ($report | ConvertTo-Json -Depth 5)
}
