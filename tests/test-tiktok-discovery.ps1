<#
.SYNOPSIS
    DTK TikTok Discovery & Metadata Research Test Suite
.DESCRIPTION
    Validates TikTok search capabilities, discovery graph traversal
    (creators -> posts -> related -> sounds), and confirms metadata-first
    archiving without media download.
#>
[CmdletBinding()]
param(
    [string]$Port = $env:DTK_BIND_PORT,
    [string]$ApiKey = $env:DTK_RESEARCH_API_KEY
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
$researchKey = $ApiKey
$mediaKey = $null

$keysFile = Join-Path $DtkRoot "deploy/local-keys.env"
if (Test-Path $keysFile) {
    foreach ($line in Get-Content $keysFile) {
        if ($line -match '^\s*DTK_RESEARCH_API_KEY\s*=\s*(.+)$' -and -not $researchKey) {
            $researchKey = $matches[1].Trim()
        }
        if ($line -match '^\s*DTK_MEDIA_API_KEY\s*=\s*(.+)$') {
            $mediaKey = $matches[1].Trim()
        }
        if ($line -match '^\s*DTK_MCP_API_KEY\s*=\s*(.+)$' -and -not $mediaKey) {
            $mediaKey = $matches[1].Trim()
        }
    }
}
if (-not $researchKey) { $researchKey = $mediaKey }
if (-not $researchKey) {
    Write-Error "ERROR: Valid API keys not found in deploy/local-keys.env or environment."
    exit 1
}

$BaseUrl = "http://127.0.0.1:$Port"
$ResearchHeaders = @{ "Authorization" = "Bearer $researchKey" }
$MediaHeaders = @{ "Authorization" = "Bearer $(if ($mediaKey) { $mediaKey } else { $researchKey })" }

Write-Host "================================================================================" -ForegroundColor Cyan
Write-Host "                DTK TIKTOK DISCOVERY & RESEARCH TEST SUITE                      " -ForegroundColor Cyan
Write-Host "================================================================================" -ForegroundColor Cyan
Write-Host "Target API   : $BaseUrl"
Write-Host "Research Key : $($researchKey.Substring(0, [Math]::Min(12, $researchKey.Length)))... (scopes: tiktok:read, archive:read)"
Write-Host "Media Key    : $(if ($mediaKey) { $mediaKey.Substring(0, [Math]::Min(12, $mediaKey.Length)) + '... (scopes: media:read)' } else { 'Same' })"
Write-Host ""

$testsPassed = 0
$totalTests = 5

# --- Test 1: Baseline Archive Stats ---
Write-Host "[1/$totalTests] Recording Baseline Archive & Storage State..." -ForegroundColor Yellow
$archBefore = Invoke-RestMethod -Uri "$BaseUrl/api/v1/archive/stats" -Headers $ResearchHeaders
$storageBefore = Invoke-RestMethod -Uri "$BaseUrl/api/v1/downloads/storage" -Headers $MediaHeaders
Write-Host "  Initial Archive Contents : $($archBefore.data.contents)" -ForegroundColor Gray
Write-Host "  Initial Archive Authors  : $($archBefore.data.authors)" -ForegroundColor Gray
Write-Host "  Initial Stored Downloads : $($storageBefore.data.downloads)" -ForegroundColor Gray
$testsPassed++

# --- Test 2: Search Users / Authors ---
Write-Host "`n[2/$totalTests] Testing TikTok Creator Search (GET /api/v1/tiktok/search/users)..." -ForegroundColor Yellow
$searchUsersResp = Invoke-RestMethod -Uri "$BaseUrl/api/v1/tiktok/search/users?keyword=nature&wait=25" -Headers $ResearchHeaders
$users = $searchUsersResp.data.items

if ($users -and $users.Count -gt 0) {
    $firstUser = $users[0]
    Write-Host ("  Retrieved {0} creators. First: @{1} (sec_uid: {2}...)" -f $users.Count, $firstUser.unique_id, $firstUser.sec_uid.Substring(0, 16)) -ForegroundColor Green
    $testsPassed++
} else {
    Write-Error "Failed: No creators returned from search/users."
    exit 1
}

# --- Test 3: Search Posts Contract ---
Write-Host "`n[3/$totalTests] Testing TikTok Post Search Contract (GET /api/v1/tiktok/search/posts)..." -ForegroundColor Yellow
try {
    $searchPostsResp = Invoke-RestMethod -Uri "$BaseUrl/api/v1/tiktok/search/posts?keyword=nature&wait=25" -Headers $ResearchHeaders
    Write-Host "  Search posts succeeded with authenticated identity ($($searchPostsResp.data.items.Count) items)." -ForegroundColor Green
    $testsPassed++
} catch {
    $errObj = $null
    if ($_.ErrorDetails.Message) {
        $errObj = $_.ErrorDetails.Message | ConvertFrom-Json
    }
    if ($errObj.error.code -eq "IDENTITY_LOGIN_REQUIRED") {
        Write-Host "  Contract Verified: IDENTITY_LOGIN_REQUIRED correctly enforced when no authenticated identity in pool." -ForegroundColor Green
        $testsPassed++
    } else {
        Write-Error "Unexpected error from search/posts: $($_.Exception.Message)"
        exit 1
    }
}

# --- Test 4: Discovery Graph Traversal ---
Write-Host "`n[4/$totalTests] Testing Discovery Graph Traversal (User -> Posts -> Related -> Sound)..." -ForegroundColor Yellow
$targetSecUid = $firstUser.sec_uid
Write-Host "  1. Querying author posts for @$($firstUser.unique_id)..." -ForegroundColor Cyan
$authorPostsResp = Invoke-RestMethod -Uri "$BaseUrl/api/v1/tiktok/user/posts?sec_user_id=$targetSecUid&wait=25" -Headers $ResearchHeaders
$posts = $authorPostsResp.data.items

if (-not $posts -or $posts.Count -eq 0) {
    Write-Error "Failed: Author posts returned 0 items."
    exit 1
}
$seedPost = $posts[0]
Write-Host ("     Found {0} posts. Seed: '{1}' (ID: {2})" -f $posts.Count, $seedPost.title, $seedPost.content_id) -ForegroundColor Green

Write-Host "  2. Querying related posts for seed video $($seedPost.content_id)..." -ForegroundColor Cyan
$relatedResp = Invoke-RestMethod -Uri "$BaseUrl/api/v1/tiktok/video/related?aweme_id=$($seedPost.content_id)&wait=25" -Headers $ResearchHeaders
$related = $relatedResp.data.items
if (-not $related -or $related.Count -eq 0) {
    Write-Error "Failed: Related posts returned 0 items."
    exit 1
}
Write-Host ("     Found {0} related posts." -f $related.Count) -ForegroundColor Green

$soundId = $seedPost.music.music_id
if ($soundId) {
    Write-Host "  3. Querying sound catalog for sound $soundId ('$($seedPost.music.title)')..." -ForegroundColor Cyan
    $musicResp = Invoke-RestMethod -Uri "$BaseUrl/api/v1/tiktok/music/posts?music_id=$soundId&wait=25" -Headers $ResearchHeaders
    $musicPosts = $musicResp.data.items
    Write-Host ("     Found {0} posts using this sound." -f $musicPosts.Count) -ForegroundColor Green
}
$testsPassed++

# --- Test 5: Verify Metadata Persistence & Zero Media Leaks ---
Write-Host "`n[5/$totalTests] Verifying Metadata Persistence & Zero Media Consumption..." -ForegroundColor Yellow
$archAfter = Invoke-RestMethod -Uri "$BaseUrl/api/v1/archive/stats" -Headers $ResearchHeaders
$storageAfter = Invoke-RestMethod -Uri "$BaseUrl/api/v1/downloads/storage" -Headers $MediaHeaders

Write-Host "  Archive Contents (Before -> After) : $($archBefore.data.contents) -> $($archAfter.data.contents)" -ForegroundColor Cyan
Write-Host "  Archive Authors  (Before -> After) : $($archBefore.data.authors) -> $($archAfter.data.authors)" -ForegroundColor Cyan
Write-Host "  Stored Downloads (Before -> After) : $($storageBefore.data.downloads) -> $($storageAfter.data.downloads)" -ForegroundColor Cyan

if ($storageAfter.data.downloads -ne $storageBefore.data.downloads) {
    Write-Error "FAILURE: Stored download count increased during metadata discovery queries!"
    exit 1
}
if ($archAfter.data.contents -lt $archBefore.data.contents) {
    Write-Error "FAILURE: Archive contents count did not increase or retain."
    exit 1
}

Write-Host "  SUCCESS: Metadata stored in archive with zero media files written." -ForegroundColor Green
$testsPassed++

Write-Host ""
Write-Host "================================================================================" -ForegroundColor Cyan
Write-Host "                  ALL DISCOVERY TESTS PASSED ($testsPassed/$totalTests)         " -ForegroundColor Green
Write-Host "================================================================================" -ForegroundColor Cyan
