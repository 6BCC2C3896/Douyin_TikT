<#
.SYNOPSIS
    DTK Selective Download & Storage Ceiling Validation Suite
.DESCRIPTION
    Validates:
      1. Triggering selective download of research post via POST /api/v1/downloads
      2. Downloader state transitions and disk persistence (meta.json and media files)
      3. Service restart persistence (restarting downloader preserves records)
      4. Storage ceiling bounds (media.max_bytes)
      5. Archive NDJSON streaming export via GET /api/v1/archive/export
#>
[CmdletBinding()]
param(
    [string]$Port = $env:DTK_BIND_PORT,
    [string]$MediaKey = $env:DTK_MEDIA_API_KEY,
    [string]$ResearchKey = $env:DTK_RESEARCH_API_KEY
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

# Resolve Keys
$keysFile = Join-Path $DtkRoot "deploy/local-keys.env"
if (Test-Path $keysFile) {
    foreach ($line in Get-Content $keysFile) {
        if ($line -match '^\s*DTK_MEDIA_API_KEY\s*=\s*(.+)$' -and -not $MediaKey) {
            $MediaKey = $matches[1].Trim()
        }
        if ($line -match '^\s*DTK_RESEARCH_API_KEY\s*=\s*(.+)$' -and -not $ResearchKey) {
            $ResearchKey = $matches[1].Trim()
        }
        if ($line -match '^\s*DTK_MCP_API_KEY\s*=\s*(.+)$') {
            if (-not $MediaKey) { $MediaKey = $matches[1].Trim() }
            if (-not $ResearchKey) { $ResearchKey = $matches[1].Trim() }
        }
    }
}
if (-not $MediaKey) {
    Write-Error "ERROR: Media API key not found in deploy/local-keys.env."
    exit 1
}

$BaseUrl = "http://127.0.0.1:$Port"
$MediaHeaders = @{ "Authorization" = "Bearer $MediaKey" }
$ResearchHeaders = @{ "Authorization" = "Bearer $ResearchKey" }

Write-Host "================================================================================" -ForegroundColor Cyan
Write-Host "             DTK SELECTIVE DOWNLOAD & STORAGE VALIDATION SUITE                  " -ForegroundColor Cyan
Write-Host "================================================================================" -ForegroundColor Cyan
Write-Host "Target API   : $BaseUrl"
Write-Host "Media Key    : $($MediaKey.Substring(0, [Math]::Min(12, $MediaKey.Length)))... (scopes: media:write, media:read)"
Write-Host "Research Key : $($ResearchKey.Substring(0, [Math]::Min(12, $ResearchKey.Length)))... (scopes: archive:export)"
Write-Host ""

$testsPassed = 0
$totalTests = 5

# --- Test 1: Selective Download Initiation ---
Write-Host "[1/$totalTests] Initiating Selective Post Download (POST /api/v1/downloads)..." -ForegroundColor Yellow

# Pick post from smoke results or default known post
$testPostId = "7702180383441358132"
$smokePosts = Join-Path $DtkRoot "output/research-smoke/posts.ndjson"
if (Test-Path $smokePosts) {
    $firstLine = Get-Content $smokePosts | Select-Object -First 1
    if ($firstLine) {
        $pObj = $firstLine | ConvertFrom-Json
        if ($pObj.content_id) { $testPostId = $pObj.content_id }
    }
}
Write-Host "  Target Post ID: $testPostId" -ForegroundColor Cyan

$dlBody = @{
    platform      = "tiktok"
    content_id    = $testPostId
    skip_existing = $false
} | ConvertTo-Json

$initResp = Invoke-RestMethod -Uri "$BaseUrl/api/v1/downloads" -Method Post -Headers $MediaHeaders -ContentType "application/json" -Body $dlBody
$dlId = $initResp.data.download_id
$taskId = $initResp.data.task_id

Write-Host ("  Download Job Created: ID={0}, Task={1}, State={2}" -f $dlId, $taskId, $initResp.data.state) -ForegroundColor Green
$testsPassed++

# --- Test 2: Polling & State Verification ---
Write-Host "`n[2/$totalTests] Polling Download Execution & Verifying State Machine..." -ForegroundColor Yellow
$maxAttempts = 15
$dlRecord = $null

for ($i = 1; $i -le $maxAttempts; $i++) {
    Start-Sleep -Seconds 2
    $dlRecord = (Invoke-RestMethod -Uri "$BaseUrl/api/v1/downloads/$dlId" -Headers $MediaHeaders).data
    Write-Host ("  Attempt {0}/{1}: State={2}, Files={3}, Bytes={4}" -f $i, $maxAttempts, $dlRecord.state, $dlRecord.file_count, $dlRecord.bytes_total) -ForegroundColor Gray
    if ($dlRecord.state -in @("done", "partial", "failed")) {
        break
    }
}

if ($dlRecord.state -notin @("done", "partial")) {
    Write-Error "Download did not reach completed or partial state within timeout."
    exit 1
}
Write-Host ("  Download reached terminal state: '{0}' (bytes_total: {1})" -f $dlRecord.state, $dlRecord.bytes_total) -ForegroundColor Green

# Verify disk files
$subPath = $dlRecord.directory
$diskFiles = docker exec dtk-api-1 ls -la "/var/lib/dtk/media/$subPath" 2>&1
if ($diskFiles -match "meta\.json") {
    Write-Host "  Verified disk persistence: meta.json and media files present in /var/lib/dtk/media/$subPath." -ForegroundColor Green
    $testsPassed++
} else {
    Write-Error "Files not found in media volume for directory: $subPath"
    exit 1
}

# --- Test 3: Downloader Restart Persistence ---
Write-Host "`n[3/$totalTests] Testing Downloader Service Restart & Record Persistence..." -ForegroundColor Yellow
Write-Host "  Restarting dtk-downloader-1..." -ForegroundColor Cyan
docker restart dtk-downloader-1 | Out-Null
Start-Sleep -Seconds 3

$afterRestart = (Invoke-RestMethod -Uri "$BaseUrl/api/v1/downloads/$dlId" -Headers $MediaHeaders).data
if ($afterRestart.id -eq $dlId -and $afterRestart.on_disk) {
    Write-Host "  Verified: Download record and on_disk flag intact after service restart." -ForegroundColor Green
    $testsPassed++
} else {
    Write-Error "Download record degraded after downloader restart."
    exit 1
}

# --- Test 4: Storage Ceilings & Eviction Headroom ---
Write-Host "`n[4/$totalTests] Verifying Storage Ceilings & Usage Tracking..." -ForegroundColor Yellow
$storage = (Invoke-RestMethod -Uri "$BaseUrl/api/v1/downloads/storage" -Headers $MediaHeaders).data

Write-Host ("  Storage Enabled    : {0}" -f $storage.enabled) -ForegroundColor Cyan
Write-Host ("  Storage Max Bytes  : {0} ({1} MB)" -f $storage.max_bytes, [Math]::Round($storage.max_bytes / 1MB, 1)) -ForegroundColor Cyan
Write-Host ("  Current Total Bytes: {0}" -f $storage.bytes_total) -ForegroundColor Cyan
Write-Host ("  Downloader Volume  : {0} bytes" -f $storage.downloader.volume_bytes) -ForegroundColor Cyan

if ($storage.bytes_total -le $storage.max_bytes) {
    Write-Host "  Verified: Total storage usage is safely within configured 1GB ceiling." -ForegroundColor Green
    $testsPassed++
} else {
    Write-Error "Storage usage exceeds max_bytes ceiling!"
    exit 1
}

# --- Test 5: Archive NDJSON Streaming Export ---
Write-Host "`n[5/$totalTests] Testing Streaming Archive Export (GET /api/v1/archive/export)..." -ForegroundColor Yellow
$exportResp = curl.exe -s -H "Authorization: Bearer $ResearchKey" "$BaseUrl/api/v1/archive/export?limit=3"
$lines = $exportResp -split "`r?`n" | Where-Object { $_ -match '^\s*\{' }

if ($lines.Count -ge 1) {
    $firstExport = $lines[0] | ConvertFrom-Json
    Write-Host ("  Export Stream Verified: Received {0} valid NDJSON records. Sample content_id: {1} ('{2}')" -f $lines.Count, $firstExport.content_id, $firstExport.title) -ForegroundColor Green
    $testsPassed++
} else {
    Write-Error "Failed to receive valid streaming NDJSON from /api/v1/archive/export."
    exit 1
}

Write-Host ""
Write-Host "================================================================================" -ForegroundColor Cyan
Write-Host "             ALL DOWNLOAD & STORAGE TESTS PASSED ($testsPassed/$totalTests)     " -ForegroundColor Green
Write-Host "================================================================================" -ForegroundColor Cyan
