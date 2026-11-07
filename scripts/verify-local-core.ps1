<#
.SYNOPSIS
    Verification Suite for 'local-core' Environment (PowerShell)
#>
[CmdletBinding()]
param()

$ScriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$DtkRoot = Split-Path -Parent $ScriptDir
Set-Location $DtkRoot

Write-Host "==========================================================" -ForegroundColor Cyan
Write-Host " Running Verification Suite: [local-core] (PowerShell)" -ForegroundColor Cyan
Write-Host "==========================================================" -ForegroundColor Cyan

$failed = 0
function Pass([string]$msg) { Write-Host "  [PASS] $msg" -ForegroundColor Green }
function Fail([string]$msg) { Write-Host "  [FAIL] $msg" -ForegroundColor Red; $script:failed++ }

$envFile = Join-Path $DtkRoot ".env"
$envMap = @{}
if (Test-Path $envFile) {
    foreach ($line in Get-Content $envFile) {
        if ($line -match '^\s*([^#=]+)=(.*)$') {
            $envMap[$matches[1].Trim()] = $matches[2].Trim()
        }
    }
}

$bindHost = if ($envMap["DTK_BIND_HOST"]) { $envMap["DTK_BIND_HOST"] } else { "127.0.0.1" }
$bindPort = if ($envMap["DTK_BIND_PORT"]) { $envMap["DTK_BIND_PORT"] } else { "8000" }
$baseUrl = "http://${bindHost}:${bindPort}"

Write-Host "--- 1. Core Container Status Checks ---"
$services = @("postgres", "redis", "api", "worker")
foreach ($svc in $services) {
    $cid = docker compose -p dtk ps -q $svc 2>$null
    if ($cid) {
        $raw = docker inspect $cid | ConvertFrom-Json
        $state = $raw[0].State
        $health = if ($state.Health) { $state.Health.Status } else { $state.Status }
        if ($health -eq "healthy" -or $health -eq "running") {
            Pass "Service '$svc' is $health"
        } else {
            Fail "Service '$svc' is in unexpected state: $health"
        }
    } else {
        Fail "Core service '$svc' container not found"
    }
}

Write-Host "--- 2. Database & TimescaleDB Verification ---"
$pgCid = docker compose -p dtk ps -q postgres 2>$null
if ($pgCid) {
    $tsExt = (& docker exec $pgCid psql -U dtk -d dtk -t -A -c "SELECT extname FROM pg_extension WHERE extname = 'timescaledb';" 2>$null) -join ""
    if ($tsExt.Trim() -eq "timescaledb") {
        Pass "TimescaleDB extension is active in database 'dtk'"
    } else {
        Fail "TimescaleDB extension missing in database 'dtk'"
    }

    $migCount = (& docker exec $pgCid psql -U dtk -d dtk -t -A -c "SELECT count(*) FROM alembic_version;" 2>$null) -join ""
    if ([int]$migCount.Trim() -ge 1) {
        Pass "Alembic migrations table verified ($($migCount.Trim()) records)"
    } else {
        Fail "Alembic migration revision missing"
    }
} else {
    Fail "Postgres container not found"
}

Write-Host "--- 3. Redis Authentication Verification ---"
$redisCid = docker compose -p dtk ps -q redis 2>$null
if ($redisCid) {
    $pong = & docker exec $redisCid sh -c 'REDISCLI_AUTH="$REDIS_PASSWORD" redis-cli ping' 2>$null
    if ($pong -match "PONG") {
        Pass "Redis authenticated ping succeeded"
    } else {
        Fail "Redis authenticated ping failed"
    }
}

Write-Host "--- 4. HTTP Endpoints Verification ---"
$eps = @(
    @{ Path = "/healthz"; Code = 200 },
    @{ Path = "/readyz"; Code = 200 },
    @{ Path = "/"; Code = 200 },
    @{ Path = "/api/setup/status"; Code = 200 }
)
foreach ($e in $eps) {
    try {
        $resp = Invoke-WebRequest -Uri "$baseUrl$($e.Path)" -UseBasicParsing -TimeoutSec 4 -ErrorAction SilentlyContinue
        if ($resp.StatusCode -eq $e.Code) {
            Pass "GET $($e.Path) returned HTTP $($e.Code)"
        } else {
            Fail "GET $($e.Path) returned HTTP $($resp.StatusCode)"
        }
    } catch {
        Fail "GET $($e.Path) failed: $_"
    }
}

Write-Host "--- 5. Network & Host Port Isolation ---"
foreach ($net in @("data", "compute")) {
    $netJson = docker network inspect "dtk_$net" 2>$null | ConvertFrom-Json
    if ($netJson -and $netJson[0].Internal -eq $true) {
        Pass "Network 'dtk_$net' is internal"
    } else {
        Fail "Network 'dtk_$net' is not internal"
    }
}

foreach ($svc in @("browser-rpc", "downloader")) {
    $cid = docker compose -p dtk ps -q $svc 2>$null
    if (-not $cid) {
        Pass "Optional service '$svc' correctly absent in local-core"
    } else {
        Fail "Service '$svc' unexpectedly present in local-core"
    }
}

Write-Host "==========================================================" -ForegroundColor Cyan
if ($failed -eq 0) {
    Write-Host " local-core Verification: ALL CHECKS PASSED" -ForegroundColor Green
    exit 0
} else {
    Write-Host " local-core Verification: $failed CHECKS FAILED" -ForegroundColor Red
    exit 1
}
