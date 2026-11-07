<#
.SYNOPSIS
    DTK Metadata-First Research Smoke & Metrics Extraction
.DESCRIPTION
    Traverses discovery graph on TikTok, extracts creators, posts, sounds,
    hashtags, and graph edges, calculates commercial performance metrics,
    and streams results to NDJSON files while verifying zero media downloads.
#>
[CmdletBinding()]
param(
    [string]$OutputDir = "output/research-smoke",
    [string]$Keyword = "nature",
    [int]$MaxCreators = 3,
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

# Resolve API Keys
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

$resolvedOutDir = Join-Path $DtkRoot $OutputDir
if (-not (Test-Path $resolvedOutDir)) {
    New-Item -ItemType Directory -Path $resolvedOutDir -Force | Out-Null
}

Write-Host "================================================================================" -ForegroundColor Cyan
Write-Host "             DTK METADATA RESEARCH SMOKE & METRICS PIPELINE                     " -ForegroundColor Cyan
Write-Host "================================================================================" -ForegroundColor Cyan
Write-Host "Target API : $BaseUrl"
Write-Host "Keyword    : $Keyword (Max creators: $MaxCreators)"
Write-Host "Output Dir : $resolvedOutDir"
Write-Host ""

# Check initial storage state & archive state
Write-Host "[1/5] Verifying Baseline Media Storage & Archive State..." -ForegroundColor Yellow
$reqAttempted = 0
$reqSucceeded = 0
$reqFailed = 0
$rawPostsCount = 0

$reqAttempted++
try {
    $storageBefore = Invoke-RestMethod -Uri "$BaseUrl/api/v1/downloads/storage" -Headers $MediaHeaders
    $reqSucceeded++
} catch {
    $reqFailed++
    Write-Error "Failed to get initial storage: $_"
}

$reqAttempted++
try {
    $archStatsBefore = Invoke-RestMethod -Uri "$BaseUrl/api/v1/archive/stats" -Headers $ResearchHeaders
    $reqSucceeded++
} catch {
    $reqFailed++
    $archStatsBefore = @{ data = @{ contents = 0 } }
}
$archRowsBefore = if ($archStatsBefore.data.contents) { $archStatsBefore.data.contents } else { 0 }
Write-Host "  Initial Stored Downloads : $($storageBefore.data.downloads) ($($storageBefore.data.bytes_total) bytes)" -ForegroundColor Gray
Write-Host "  Initial Archive Contents : $archRowsBefore rows" -ForegroundColor Gray

# Step 2: Search Creators
Write-Host "`n[2/5] Discovering Creators for keyword '$Keyword'..." -ForegroundColor Yellow
$reqAttempted++
try {
    $creatorsResp = Invoke-RestMethod -Uri "$BaseUrl/api/v1/tiktok/search/users?keyword=$Keyword&wait=25" -Headers $ResearchHeaders
    $reqSucceeded++
} catch {
    $reqFailed++
    Write-Error "ERROR: Failed to search creators: $_"
    exit 1
}
$allCreators = $creatorsResp.data.items

if (-not $allCreators -or $allCreators.Count -eq 0) {
    Write-Error "ERROR: No creators discovered for keyword '$Keyword'."
    exit 1
}

$selectedCreators = $allCreators | Select-Object -First $MaxCreators
Write-Host "  Discovered $($allCreators.Count) creators; selecting top $($selectedCreators.Count) for deep inspection:" -ForegroundColor Green

$creatorsDict = [ordered]@{}
$postsDict = [ordered]@{}
$soundsDict = [ordered]@{}
$hashtagsDict = [ordered]@{}
$edgesList = [System.Collections.Generic.List[object]]::new()

$now = [DateTime]::UtcNow

foreach ($c in $selectedCreators) {
    $followerCount = 0
    if ($c.stats -and $c.stats.follower_count) {
        $followerCount = [int64]$c.stats.follower_count
    }
    $cObj = [ordered]@{
        "creator_id"     = $c.uid
        "sec_uid"        = $c.sec_uid
        "unique_id"      = $c.unique_id
        "nickname"       = $c.nickname
        "follower_count" = $followerCount
        "total_likes"    = if ($c.stats) { $c.stats.total_digg } else { 0 }
        "web_url"        = $c.web_url
        "verified"       = [bool]$c.verified
    }
    $creatorsDict[$c.uid] = $cObj
    Write-Host ("    - @{0,-20} (Followers: {1,9}, ID: {2})" -f $c.unique_id, $followerCount, $c.uid) -ForegroundColor Cyan

    $edgesList.Add([ordered]@{
        "source_type" = "keyword"
        "source_id"   = $Keyword
        "relation"    = "DISCOVERED_CREATOR"
        "target_type" = "creator"
        "target_id"   = $c.uid
    })
}

# Step 3: Fetch Posts & Calculate Metrics
Write-Host "`n[3/5] Extracting Author Catalogs & Calculating Performance Metrics..." -ForegroundColor Yellow

function Calculate-PostMetrics($p, $followerCount) {
    $diggs = if ($p.stats.digg_count) { [double]$p.stats.digg_count } else { 0.0 }
    $plays = if ($p.stats.play_count) { [double]$p.stats.play_count } else { 0.0 }
    $shares = if ($p.stats.share_count) { [double]$p.stats.share_count } else { 0.0 }
    $collects = if ($p.stats.collect_count) { [double]$p.stats.collect_count } else { 0.0 }
    $comments = if ($p.stats.comment_count) { [double]$p.stats.comment_count } else { 0.0 }

    $effPlays = [Math]::Max($plays, 1.0)
    $effFollowers = [Math]::Max([double]$followerCount, 1.0)

    $ageHours = 0.0
    if ($p.created_at) {
        try {
            $createdDt = [DateTime]::Parse($p.created_at)
            $ageHours = [Math]::Round(($script:now - $createdDt.ToUniversalTime()).TotalHours, 2)
        } catch {}
    }

    $viewsPerFollower = [Math]::Round(($plays / $effFollowers), 4)
    $likeRate = [Math]::Round(($diggs / $effPlays), 4)
    $shareRate = [Math]::Round(($shares / $effPlays), 4)
    $saveRate = [Math]::Round(($collects / $effPlays), 4)
    $commentRate = [Math]::Round(($comments / $effPlays), 4)
    $interactionRate = [Math]::Round((($diggs + $shares + $collects + $comments) / $effPlays), 4)

    return [ordered]@{
        "views_per_follower" = $viewsPerFollower
        "like_rate"          = $likeRate
        "share_rate"         = $shareRate
        "save_rate"          = $saveRate
        "comment_rate"       = $commentRate
        "interaction_rate"   = $interactionRate
        "age_hours"          = $ageHours
    }
}

foreach ($cKey in $creatorsDict.Keys) {
    $c = $creatorsDict[$cKey]
    Write-Host "  Querying posts for @$($c.unique_id)..." -ForegroundColor Cyan
    $reqAttempted++
    try {
        $pResp = Invoke-RestMethod -Uri "$BaseUrl/api/v1/tiktok/user/posts?sec_user_id=$($c.sec_uid)&wait=25" -Headers $ResearchHeaders
        $reqSucceeded++
        $items = $pResp.data.items
        if ($items) {
            $rawPostsCount += $items.Count
            foreach ($p in $items) {
                $metrics = Calculate-PostMetrics $p $c.follower_count

                $postObj = [ordered]@{
                    "content_id"   = $p.content_id
                    "creator_id"   = $c.creator_id
                    "title"        = $p.title
                    "description"  = $p.description
                    "created_at"   = $p.created_at
                    "duration_ms"  = $p.duration_ms
                    "web_url"      = $p.web_url
                    "stats"        = [ordered]@{
                        "play_count"    = $p.stats.play_count
                        "digg_count"    = $p.stats.digg_count
                        "share_count"   = $p.stats.share_count
                        "collect_count" = $p.stats.collect_count
                        "comment_count" = $p.stats.comment_count
                    }
                    "metrics"      = $metrics
                }
                $postsDict[$p.content_id] = $postObj

                $edgesList.Add([ordered]@{
                    "source_type" = "creator"
                    "source_id"   = $c.creator_id
                    "relation"    = "POSTED"
                    "target_type" = "post"
                    "target_id"   = $p.content_id
                })

                # Sound extraction
                if ($p.music -and $p.music.music_id) {
                    $mId = "$($p.music.music_id)"
                    if (-not $soundsDict.Contains($mId)) {
                        $soundsDict[$mId] = [ordered]@{
                            "music_id"    = $mId
                            "title"       = $p.music.title
                            "author"      = $p.music.author
                            "duration_ms" = $p.music.duration_ms
                        }
                    }
                    $edgesList.Add([ordered]@{
                        "source_type" = "post"
                        "source_id"   = $p.content_id
                        "relation"    = "USES_SOUND"
                        "target_type" = "sound"
                        "target_id"   = $mId
                    })
                }

                # Hashtag extraction
                if ($p.tags) {
                    $tagsList = @()
                    if ($p.tags -is [System.Array]) {
                        $tagsList = $p.tags
                    } else {
                        $tagsList = "$($p.tags)".Split(" `t", [System.StringSplitOptions]::RemoveEmptyEntries)
                    }
                    foreach ($t in $tagsList) {
                        $cleanTag = "$t".TrimStart("#").ToLower()
                        if ($cleanTag) {
                            $hashtagsDict[$cleanTag] = [ordered]@{
                                "tag" = $cleanTag
                            }
                            $edgesList.Add([ordered]@{
                                "source_type" = "post"
                                "source_id"   = $p.content_id
                                "relation"    = "TAGGED_WITH"
                                "target_type" = "hashtag"
                                "target_id"   = $cleanTag
                            })
                        }
                    }
                }
            }
        }
    } catch {
        $reqFailed++
        Write-Host "    Warning: Failed to fetch posts for @$($c.unique_id): $($_.Exception.Message)" -ForegroundColor Yellow
    }
}
Write-Host "  Collected $($postsDict.Count) posts, $($soundsDict.Count) unique sounds, $($hashtagsDict.Count) unique hashtags." -ForegroundColor Green

# Step 4: Related Posts Expansion on Top Post
Write-Host "`n[4/5] Expanding Discovery Graph via Top Performing Seed Post..." -ForegroundColor Yellow
if ($postsDict.Count -gt 0) {
    # Find post with highest interaction rate or play count
    $topPost = $postsDict.Values | Sort-Object { $_.stats.play_count } -Descending | Select-Object -First 1
    Write-Host ("  Seed Post ID: {0} (Plays: {1}, Title: '{2}')" -f $topPost.content_id, $topPost.stats.play_count, $topPost.title) -ForegroundColor Cyan

    $reqAttempted++
    try {
        $relResp = Invoke-RestMethod -Uri "$BaseUrl/api/v1/tiktok/video/related?aweme_id=$($topPost.content_id)&wait=25" -Headers $ResearchHeaders
        $reqSucceeded++
        $relItems = $relResp.data.items
        if ($relItems) {
            $rawPostsCount += $relItems.Count
            foreach ($rp in $relItems) {
                if (-not $postsDict.Contains($rp.content_id)) {
                    $rpMetrics = Calculate-PostMetrics $rp 0
                    $postsDict[$rp.content_id] = [ordered]@{
                        "content_id"   = $rp.content_id
                        "creator_id"   = if ($rp.author) { $rp.author.uid } else { $null }
                        "title"        = $rp.title
                        "description"  = $rp.description
                        "created_at"   = $rp.created_at
                        "duration_ms"  = $rp.duration_ms
                        "web_url"      = $rp.web_url
                        "stats"        = [ordered]@{
                            "play_count"    = $rp.stats.play_count
                            "digg_count"    = $rp.stats.digg_count
                            "share_count"   = $rp.stats.share_count
                            "collect_count" = $rp.stats.collect_count
                            "comment_count" = $rp.stats.comment_count
                        }
                        "metrics"      = $rpMetrics
                    }
                }
                $edgesList.Add([ordered]@{
                    "source_type" = "post"
                    "source_id"   = $topPost.content_id
                    "relation"    = "RELATED_TO"
                    "target_type" = "post"
                    "target_id"   = $rp.content_id
                })
            }
            Write-Host "  Expanded graph with $($relItems.Count) related posts." -ForegroundColor Green
        }
    } catch {
        Write-Host "  Warning: Related posts query failed: $($_.Exception.Message)" -ForegroundColor Yellow
    }
}

# Step 5: Write Output NDJSON, run.json, & Summary
Write-Host "`n[5/5] Streaming Datasets to NDJSON & Verifying Zero Media Leaks..." -ForegroundColor Yellow

function Write-Ndjson($filePath, $collection) {
    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
    $writer = New-Object System.IO.StreamWriter($filePath, $false, $utf8NoBom)
    try {
        foreach ($item in $collection) {
            $line = $item | ConvertTo-Json -Compress -Depth 5
            $writer.WriteLine($line)
        }
    } finally {
        $writer.Close()
    }
}

$runFile      = Join-Path $resolvedOutDir "run.json"
$creatorsFile = Join-Path $resolvedOutDir "creators.ndjson"
$postsFile    = Join-Path $resolvedOutDir "posts.ndjson"
$soundsFile   = Join-Path $resolvedOutDir "sounds.ndjson"
$hashtagsFile = Join-Path $resolvedOutDir "hashtags.ndjson"
$edgesFile    = Join-Path $resolvedOutDir "edges.ndjson"
$summaryFile  = Join-Path $resolvedOutDir "summary.json"

Write-Ndjson $creatorsFile $creatorsDict.Values
Write-Ndjson $postsFile    $postsDict.Values
Write-Ndjson $soundsFile   $soundsDict.Values
Write-Ndjson $hashtagsFile $hashtagsDict.Values
Write-Ndjson $edgesFile    $edgesList

$storageAfter = Invoke-RestMethod -Uri "$BaseUrl/api/v1/downloads/storage" -Headers $MediaHeaders
$archStatsAfter = Invoke-RestMethod -Uri "$BaseUrl/api/v1/archive/stats" -Headers $ResearchHeaders
$archRowsAfter = if ($archStatsAfter.data.contents) { $archStatsAfter.data.contents } else { 0 }
$archRowsAdded = [Math]::Max(0, ($archRowsAfter - $archRowsBefore))

# Commercial Rankings
$topEngagement = $postsDict.Values | Sort-Object { $_.metrics.interaction_rate } -Descending | Select-Object -First 1
$topBreakout   = $postsDict.Values | Sort-Object { $_.metrics.views_per_follower } -Descending | Select-Object -First 1
$topSaveRate   = $postsDict.Values | Sort-Object { $_.metrics.save_rate } -Descending | Select-Object -First 1
$topShareRate  = $postsDict.Values | Sort-Object { $_.metrics.share_rate } -Descending | Select-Object -First 1

$rankings = [ordered]@{
    "top_engagement_post" = if ($topEngagement) { [ordered]@{ "content_id" = $topEngagement.content_id; "title" = $topEngagement.title; "interaction_rate" = $topEngagement.metrics.interaction_rate } } else { $null }
    "top_breakout_post"   = if ($topBreakout)   { [ordered]@{ "content_id" = $topBreakout.content_id; "title" = $topBreakout.title; "views_per_follower" = $topBreakout.metrics.views_per_follower } } else { $null }
    "top_save_rate_post"  = if ($topSaveRate)  { [ordered]@{ "content_id" = $topSaveRate.content_id; "title" = $topSaveRate.title; "save_rate" = $topSaveRate.metrics.save_rate } } else { $null }
    "top_share_rate_post" = if ($topShareRate) { [ordered]@{ "content_id" = $topShareRate.content_id; "title" = $topShareRate.title; "share_rate" = $topShareRate.metrics.share_rate } } else { $null }
}

$runData = [ordered]@{
    "run_id"           = [System.Guid]::NewGuid().ToString()
    "keyword"          = $Keyword
    "executed_at"      = $now.ToString("o")
    "duration_seconds" = [Math]::Round(([DateTime]::UtcNow - $now).TotalSeconds, 2)
    "rankings"         = $rankings
}
$runData | ConvertTo-Json -Depth 5 | Set-Content $runFile -Encoding utf8

$summary = [ordered]@{
    "queries"             = @($Keyword)
    "requests_attempted"  = $reqAttempted
    "requests_succeeded"  = $reqSucceeded
    "requests_failed"     = $reqFailed
    "raw_posts"           = $rawPostsCount
    "unique_posts"        = $postsDict.Count
    "unique_creators"     = $creatorsDict.Count
    "unique_hashtags"     = $hashtagsDict.Count
    "unique_sounds"       = $soundsDict.Count
    "archive_rows_before" = $archRowsBefore
    "archive_rows_after"  = $archRowsAfter
    "archive_rows_added"  = $archRowsAdded
    "media_bytes_before"  = $storageBefore.data.bytes_total
    "media_bytes_after"   = $storageAfter.data.bytes_total
    "downloads_before"    = $storageBefore.data.downloads
    "downloads_after"     = $storageAfter.data.downloads
    "media_leak_free"     = ($storageBefore.data.downloads -eq $storageAfter.data.downloads)
    "files"               = [ordered]@{
        "run"      = (Resolve-Path $runFile).Path
        "creators" = (Resolve-Path $creatorsFile).Path
        "posts"    = (Resolve-Path $postsFile).Path
        "sounds"   = (Resolve-Path $soundsFile).Path
        "hashtags" = (Resolve-Path $hashtagsFile).Path
        "edges"    = (Resolve-Path $edgesFile).Path
        "summary"  = (Resolve-Path $summaryFile).Path
    }
}
$summary | ConvertTo-Json -Depth 5 | Set-Content $summaryFile -Encoding utf8

Write-Host "  run.json        : Written (with commercial rankings)" -ForegroundColor Green
Write-Host "  creators.ndjson : $($creatorsDict.Count) records" -ForegroundColor Green
Write-Host "  posts.ndjson    : $($postsDict.Count) records (with commercial metrics)" -ForegroundColor Green
Write-Host "  sounds.ndjson   : $($soundsDict.Count) records" -ForegroundColor Green
Write-Host "  hashtags.ndjson : $($hashtagsDict.Count) records" -ForegroundColor Green
Write-Host "  edges.ndjson    : $($edgesList.Count) edges" -ForegroundColor Green
Write-Host "  summary.json    : Written" -ForegroundColor Green

if ($topEngagement) {
    Write-Host "`nTop Engagement Post : $($topEngagement.content_id) (Rate: $($topEngagement.metrics.interaction_rate)%)" -ForegroundColor Cyan
}
if ($topBreakout) {
    Write-Host "Top Breakout Post   : $($topBreakout.content_id) (Views/Follower: $($topBreakout.metrics.views_per_follower))" -ForegroundColor Cyan
}

Write-Host ""
if ($summary.media_leak_free) {
    Write-Host "VERIFIED: Zero media downloads incurred during metadata discovery pipeline." -ForegroundColor Green
} else {
    Write-Error "FAILURE: Stored downloads changed during discovery pipeline!"
    exit 1
}

Write-Host "================================================================================" -ForegroundColor Cyan
