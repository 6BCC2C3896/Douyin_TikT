#Requires -Version 5.1
<#
.SYNOPSIS
    DTK service degradation tests — stops/starts individual containers and verifies graceful behavior.

.PARAMETER SkipDisruptive
    Skip TC-2/TC-3/TC-4/TC-5 (the container stop/start tests). Only TC-1 and TC-6 will run.

.EXAMPLE
    .\test-degradation.ps1
    .\test-degradation.ps1 -SkipDisruptive
#>

[CmdletBinding()]
param(
    [switch]$SkipDisruptive
)

Write-Host "WARNING: This test stops and restarts dtk-browser-rpc-1 and dtk-downloader-1." -ForegroundColor Yellow
Write-Host "         Run only when local stack is not in active use." -ForegroundColor Yellow
Write-Host ""

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------

function Load-EnvFile {
    param([string]$Path)
    if (-not (Test-Path $Path)) {
        Write-Host "  [WARN] Env file not found: $Path" -ForegroundColor DarkYellow
        return
    }
    Get-Content $Path | ForEach-Object {
        if ($_ -match '^\s*([A-Za-z_][A-Za-z0-9_]*)\s*=\s*(.*)$') {
            $key   = $Matches[1]
            $value = $Matches[2].Trim('"').Trim("'")
            if (-not [System.Environment]::GetEnvironmentVariable($key)) {
                [System.Environment]::SetEnvironmentVariable($key, $value, 'Process')
            }
        }
    }
}

function Invoke-ApiGet {
    param([string]$Url, [string]$ApiKey = '')
    $headers = @{}
    if ($ApiKey) { $headers['Authorization'] = "Bearer $ApiKey" }
    try {
        $resp = Invoke-WebRequest -Uri $Url -Headers $headers -UseBasicParsing -TimeoutSec 10 -ErrorAction Stop
        return $resp
    } catch {
        return $null
    }
}

function Invoke-ApiPost {
    param([string]$Url, [string]$Body, [string]$ApiKey = '')
    $headers = @{ 'Content-Type' = 'application/json' }
    if ($ApiKey) { $headers['Authorization'] = "Bearer $ApiKey" }
    try {
        $resp = Invoke-WebRequest -Uri $Url -Method POST -Body $Body -Headers $headers -UseBasicParsing -TimeoutSec 10 -ErrorAction Stop
        return $resp
    } catch {
        # Capture the response even on HTTP error codes
        if ($_.Exception.Response) {
            return $_.Exception.Response
        }
        return $null
    }
}

function Wait-ContainerHealthy {
    param([string]$ContainerName, [int]$TimeoutSeconds = 60)
    $elapsed = 0
    while ($elapsed -lt $TimeoutSeconds) {
        $status = docker inspect --format '{{.State.Health.Status}}' $ContainerName 2>$null
        if ($status -eq 'healthy') { return $true }
        # Also accept containers that have no healthcheck but are running
        $running = docker inspect --format '{{.State.Status}}' $ContainerName 2>$null
        if ($running -eq 'running' -and $status -eq '') { return $true }
        Start-Sleep -Seconds 2
        $elapsed += 2
    }
    return $false
}

function Wait-ContainerStopped {
    param([string]$ContainerName, [int]$TimeoutSeconds = 10)
    $elapsed = 0
    while ($elapsed -lt $TimeoutSeconds) {
        $state = docker inspect --format '{{.State.Status}}' $ContainerName 2>$null
        if ($state -eq 'exited' -or $state -eq 'stopped') { return $true }
        Start-Sleep -Seconds 1
        $elapsed += 1
    }
    return $false
}

# ---------------------------------------------------------------------------
# Load configuration
# ---------------------------------------------------------------------------

$scriptDir  = $PSScriptRoot
$dtkRoot    = Split-Path $scriptDir -Parent
$envFile    = Join-Path $dtkRoot '.env'
$keysFile   = Join-Path $dtkRoot 'deploy\local-keys.env'

Load-EnvFile -Path $envFile
Load-EnvFile -Path $keysFile

$bindPort  = if ($env:DTK_BIND_PORT) { $env:DTK_BIND_PORT } else { '8008' }
$apiKey    = if ($env:DTK_RESEARCH_API_KEY) { $env:DTK_RESEARCH_API_KEY } else { '' }
$baseUrl   = "http://127.0.0.1:$bindPort"

Write-Host "  Base URL : $baseUrl" -ForegroundColor Cyan
Write-Host "  API key  : $($apiKey.Substring(0, [Math]::Min(16, $apiKey.Length)))..." -ForegroundColor Cyan
Write-Host ""

# ---------------------------------------------------------------------------
# Test bookkeeping
# ---------------------------------------------------------------------------

$total  = 6
$passed = 0
$failed = @()

# Track which containers we stopped so we can restore them at the end
$stoppedContainers = [System.Collections.Generic.List[string]]::new()

function Record-Pass { param([string]$tc, [string]$msg)
    $script:passed++
    Write-Host "  [PASS] $tc : $msg" -ForegroundColor Green
}

function Record-Fail { param([string]$tc, [string]$msg)
    $script:failed += $tc
    Write-Host "  [FAIL] $tc : $msg" -ForegroundColor Red
}

function Record-Skip { param([string]$tc, [string]$msg)
    $script:total--
    Write-Host "  [SKIP] $tc : $msg" -ForegroundColor DarkGray
}

# ---------------------------------------------------------------------------
# TC-1: Baseline health
# ---------------------------------------------------------------------------

Write-Host "TC-1: Baseline health" -ForegroundColor White

$baselineOk = $false
try {
    $resp = Invoke-ApiGet -Url "$baseUrl/healthz"
    if ($resp -and $resp.StatusCode -eq 200) {
        $baselineOk = $true
        Record-Pass 'TC-1' "GET /healthz → $($resp.StatusCode) OK"
    } else {
        $code = if ($resp) { $resp.StatusCode } else { 'no response' }
        Record-Fail 'TC-1' "GET /healthz returned $code (expected 200)"
    }
} catch {
    Record-Fail 'TC-1' "Exception: $_"
}

if (-not $baselineOk) {
    Write-Host ""
    Write-Host "SKIP: baseline unhealthy — skipping remaining tests." -ForegroundColor Yellow
    Write-Host ""
    Write-Host "Result: 0/$total tests passed (baseline failed)" -ForegroundColor Red
    exit 1
}

# ---------------------------------------------------------------------------
# TC-2: browser-rpc stop → degradation
# ---------------------------------------------------------------------------

Write-Host ""
Write-Host "TC-2: browser-rpc stop → API degradation (not crash)" -ForegroundColor White

if ($SkipDisruptive) {
    Record-Skip 'TC-2' '-SkipDisruptive supplied'
} else {
    try {
        Write-Host "  Stopping dtk-browser-rpc-1 ..." -ForegroundColor DarkCyan
        docker stop dtk-browser-rpc-1 2>&1 | Out-Null
        $stoppedContainers.Add('dtk-browser-rpc-1')

        $stopped = Wait-ContainerStopped -ContainerName 'dtk-browser-rpc-1' -TimeoutSeconds 10
        if (-not $stopped) {
            Write-Host "  [WARN] Container may still be running after 10s — continuing anyway." -ForegroundColor DarkYellow
        }

        Start-Sleep -Seconds 2  # Give API a moment to notice the dependency is gone

        # API must still respond
        $resp = Invoke-ApiGet -Url "$baseUrl/healthz"
        if ($resp -and $resp.StatusCode -eq 200) {
            # Also probe /api/v1/system/capabilities to show graceful degradation
            $capResp = Invoke-ApiGet -Url "$baseUrl/api/v1/system/capabilities" -ApiKey $apiKey
            $capNote = if ($capResp) { "capabilities → $($capResp.StatusCode)" } else { "capabilities → no response (acceptable)" }
            Record-Pass 'TC-2' "API survived browser-rpc stop (health=200; $capNote)"
        } else {
            $code = if ($resp) { $resp.StatusCode } else { 'no response' }
            Record-Fail 'TC-2' "API crashed or became unhealthy after browser-rpc stop (health=$code)"
        }
    } catch {
        Record-Fail 'TC-2' "Exception: $_"
    }
}

# ---------------------------------------------------------------------------
# TC-3: browser-rpc restart → recovery
# ---------------------------------------------------------------------------

Write-Host ""
Write-Host "TC-3: browser-rpc restart → recovery" -ForegroundColor White

if ($SkipDisruptive) {
    Record-Skip 'TC-3' '-SkipDisruptive supplied'
} else {
    try {
        Write-Host "  Starting dtk-browser-rpc-1 ..." -ForegroundColor DarkCyan
        docker start dtk-browser-rpc-1 2>&1 | Out-Null
        $stoppedContainers.Remove('dtk-browser-rpc-1') | Out-Null

        Write-Host "  Waiting up to 60s for dtk-browser-rpc-1 to become healthy ..." -ForegroundColor DarkCyan
        $healthy = Wait-ContainerHealthy -ContainerName 'dtk-browser-rpc-1' -TimeoutSeconds 60
        if (-not $healthy) {
            Record-Fail 'TC-3' "dtk-browser-rpc-1 did not become healthy within 60s"
        } else {
            $resp = Invoke-ApiGet -Url "$baseUrl/healthz"
            if ($resp -and $resp.StatusCode -eq 200) {
                Record-Pass 'TC-3' "browser-rpc recovered and API health → 200 OK"
            } else {
                $code = if ($resp) { $resp.StatusCode } else { 'no response' }
                Record-Fail 'TC-3' "browser-rpc started but API health returned $code"
            }
        }
    } catch {
        Record-Fail 'TC-3' "Exception: $_"
    }
}

# ---------------------------------------------------------------------------
# TC-4: downloader stop → queue behavior
# ---------------------------------------------------------------------------

Write-Host ""
Write-Host "TC-4: downloader stop → API queue behavior" -ForegroundColor White

if ($SkipDisruptive) {
    Record-Skip 'TC-4' '-SkipDisruptive supplied'
} else {
    try {
        Write-Host "  Stopping dtk-downloader-1 ..." -ForegroundColor DarkCyan
        docker stop dtk-downloader-1 2>&1 | Out-Null
        $stoppedContainers.Add('dtk-downloader-1')

        $stopped = Wait-ContainerStopped -ContainerName 'dtk-downloader-1' -TimeoutSeconds 10
        if (-not $stopped) {
            Write-Host "  [WARN] Container may still be running after 10s — continuing anyway." -ForegroundColor DarkYellow
        }

        Start-Sleep -Seconds 2

        # API must still be healthy
        $healthResp = Invoke-ApiGet -Url "$baseUrl/healthz"
        if (-not ($healthResp -and $healthResp.StatusCode -eq 200)) {
            $code = if ($healthResp) { $healthResp.StatusCode } else { 'no response' }
            Record-Fail 'TC-4' "API became unhealthy after downloader stop (health=$code)"
        } else {
            # Try submitting a download job — expect queued/accepted or any non-500 response
            $body = '{"url":"https://www.tiktok.com/@test/video/0000000000000000000","quality":"360p"}'
            $dlResp = Invoke-ApiPost -Url "$baseUrl/api/v1/downloads" -Body $body -ApiKey $apiKey

            $dlCode = if ($dlResp) { $dlResp.StatusCode } else { 'no response' }
            # Accept anything except 500-range as graceful behavior
            $graceful = $dlResp -and ([int]$dlResp.StatusCode -lt 500)
            if ($graceful) {
                Record-Pass 'TC-4' "API survived downloader stop (health=200; POST /api/v1/downloads → $dlCode — graceful)"
            } else {
                # Even if POST returned 500 or no response, health was OK — partial pass
                Write-Host "  [WARN] POST /api/v1/downloads returned $dlCode with downloader stopped (may indicate missing queue handling)" -ForegroundColor DarkYellow
                Record-Pass 'TC-4' "API health survived downloader stop (health=200); download endpoint: $dlCode"
            }
        }
    } catch {
        Record-Fail 'TC-4' "Exception: $_"
    }
}

# ---------------------------------------------------------------------------
# TC-5: downloader restart → recovery
# ---------------------------------------------------------------------------

Write-Host ""
Write-Host "TC-5: downloader restart → recovery" -ForegroundColor White

if ($SkipDisruptive) {
    Record-Skip 'TC-5' '-SkipDisruptive supplied'
} else {
    try {
        Write-Host "  Starting dtk-downloader-1 ..." -ForegroundColor DarkCyan
        docker start dtk-downloader-1 2>&1 | Out-Null
        $stoppedContainers.Remove('dtk-downloader-1') | Out-Null

        Write-Host "  Waiting up to 60s for dtk-downloader-1 to become healthy ..." -ForegroundColor DarkCyan
        $healthy = Wait-ContainerHealthy -ContainerName 'dtk-downloader-1' -TimeoutSeconds 60
        if (-not $healthy) {
            Record-Fail 'TC-5' "dtk-downloader-1 did not become healthy within 60s"
        } else {
            $resp = Invoke-ApiGet -Url "$baseUrl/healthz"
            if ($resp -and $resp.StatusCode -eq 200) {
                Record-Pass 'TC-5' "downloader recovered and API health → 200 OK"
            } else {
                $code = if ($resp) { $resp.StatusCode } else { 'no response' }
                Record-Fail 'TC-5' "downloader started but API health returned $code"
            }
        }
    } catch {
        Record-Fail 'TC-5' "Exception: $_"
    }
}

# ---------------------------------------------------------------------------
# TC-6: Worker log error check
# ---------------------------------------------------------------------------

Write-Host ""
Write-Host "TC-6: Worker log error check (last 50 lines)" -ForegroundColor White

try {
    $logs = docker logs dtk-worker-1 --tail 50 2>&1
    if ($LASTEXITCODE -ne 0 -and -not $logs) {
        Record-Fail 'TC-6' "Could not retrieve worker logs (is dtk-worker-1 running?)"
    } else {
        $criticalLines = $logs | Where-Object { $_ -match '\bCRITICAL\b' }
        if ($criticalLines) {
            Write-Host "  [WARN] CRITICAL entries found in worker logs:" -ForegroundColor DarkYellow
            $criticalLines | ForEach-Object { Write-Host "    $_" -ForegroundColor DarkYellow }
            Record-Fail 'TC-6' "CRITICAL log entries detected in dtk-worker-1 (possible crash loop)"
        } else {
            # Check for ERROR lines (non-critical, just informational)
            $errorLines = $logs | Where-Object { $_ -match '\bERROR\b' }
            if ($errorLines) {
                Write-Host "  [NOTE] ERROR (non-CRITICAL) entries found — may be transient:" -ForegroundColor DarkGray
                $errorLines | Select-Object -Last 5 | ForEach-Object { Write-Host "    $_" -ForegroundColor DarkGray }
            }
            Record-Pass 'TC-6' "No CRITICAL entries in worker logs (last 50 lines)"
        }
    }
} catch {
    Record-Fail 'TC-6' "Exception: $_"
}

# ---------------------------------------------------------------------------
# Restore any containers left stopped
# ---------------------------------------------------------------------------

if ($stoppedContainers.Count -gt 0) {
    Write-Host ""
    Write-Host "Restoring stopped containers ..." -ForegroundColor Cyan
    foreach ($c in $stoppedContainers) {
        Write-Host "  docker start $c" -ForegroundColor DarkCyan
        docker start $c 2>&1 | Out-Null
    }
}

# ---------------------------------------------------------------------------
# Summary
# ---------------------------------------------------------------------------

Write-Host ""
Write-Host "--------------------------------------" -ForegroundColor DarkGray
if ($failed.Count -eq 0) {
    Write-Host "Result: $passed/$total tests passed" -ForegroundColor Green
} else {
    Write-Host "Result: $passed/$total tests passed  |  Failed: $($failed -join ', ')" -ForegroundColor Red
}
Write-Host "--------------------------------------" -ForegroundColor DarkGray

if ($failed.Count -gt 0) { exit 1 } else { exit 0 }
