<#
.SYNOPSIS
    Local Verification Suite for DTK (PowerShell)
#>
[CmdletBinding()]
param()

$ScriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$DtkRoot = Split-Path -Parent $ScriptDir
Set-Location $DtkRoot

Write-Host "==========================================================" -ForegroundColor Cyan
Write-Host " Running DTK Local Verification Suite (PowerShell)" -ForegroundColor Cyan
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

Write-Host "--- 1. Container Health Checks ---"
$services = @("postgres", "redis", "api", "worker", "browser-rpc", "downloader")
foreach ($svc in $services) {
    $cid = docker compose -p dtk ps -q $svc 2>$null
    if ($cid) {
        $raw = docker inspect $cid | ConvertFrom-Json
        $state = $raw[0].State
        $health = if ($state.Health) { $state.Health.Status } else { $state.Status }
        if ($health -eq "healthy" -or $health -eq "running") {
            Pass "Container '$svc' is $health"
        } else {
            Fail "Container '$svc' status is: $health"
        }
    } else {
        Fail "Service '$svc' has no running container"
    }
}

Write-Host "--- 2. HTTP Endpoint Verification ---"
$endpoints = @("/healthz", "/readyz")
foreach ($ep in $endpoints) {
    $url = "${baseUrl}${ep}"
    try {
        $resp = Invoke-WebRequest -Uri $url -UseBasicParsing -TimeoutSec 5 -ErrorAction SilentlyContinue
        if ($resp.StatusCode -eq 200) {
            Pass "GET $ep returned HTTP 200"
        } else {
            Fail "GET $ep returned HTTP $($resp.StatusCode)"
        }
    } catch {
        Fail "GET $ep failed to connect: $_"
    }
}

Write-Host "--- 3. DTK CLI In-Container Verification ---"
$apiCid = docker compose -p dtk ps -q api 2>$null
if ($apiCid) {
    & docker exec $apiCid dtk --version 2>$null
    if ($LASTEXITCODE -eq 0) { Pass "dtk --version succeeded" } else { Fail "dtk --version failed" }

    & docker exec $apiCid dtk migrate --show 2>$null
    if ($LASTEXITCODE -eq 0) { Pass "dtk migrate --show succeeded" } else { Fail "dtk migrate --show failed" }

    & docker exec $apiCid dtk diagnose 2>$null
    if ($LASTEXITCODE -eq 0) { Pass "dtk diagnose succeeded" } else { Fail "dtk diagnose reported warnings or failure" }

    Write-Host "--- 4. Browser RPC Health Check ---"
    $rpcPy = @"
import urllib.request, json, sys
try:
    with urllib.request.urlopen('http://browser-rpc:9000/rpc/health', timeout=5) as r:
        data = json.load(r)
        if data.get('status') == 'ok':
            print('OK')
            sys.exit(0)
        else:
            print('ERR_STATUS:' + str(data.get('status')))
            sys.exit(1)
except Exception as e:
    print('ERR_CONN:' + str(e))
    sys.exit(1)
"@
    $rpcOut = & docker exec $apiCid python -c $rpcPy 2>$null
    if ($rpcOut -eq "OK") {
        Pass "Browser RPC reported status 'ok' from inside API container"
    } else {
        Fail "Browser RPC health check failed: $rpcOut"
    }
} else {
    Fail "API container not found; skipping CLI & RPC checks"
}

Write-Host "--- 5. Network Isolation Assertions ---"
$internalNets = @("data", "compute")
foreach ($net in $internalNets) {
    $rawNet = docker network inspect "dtk_$net" 2>$null | ConvertFrom-Json
    if ($rawNet -and $rawNet[0].Internal -eq $true) {
        Pass "Network 'dtk_$net' is strictly internal (Internal=true)"
    } else {
        Fail "Network 'dtk_$net' is not internal"
    }
}

$isolatedSvcs = @("postgres", "redis", "browser-rpc", "downloader")
foreach ($svc in $isolatedSvcs) {
    $cid = docker compose -p dtk ps -q $svc 2>$null
    if ($cid) {
        $raw = docker inspect $cid | ConvertFrom-Json
        $ports = $raw[0].NetworkSettings.Ports
        $hasHostPort = $false
        if ($ports) {
            foreach ($p in $ports.PSObject.Properties) {
                if ($p.Value) { $hasHostPort = $true; break }
            }
        }
        if (-not $hasHostPort) {
            Pass "Service '$svc' has no published host ports"
        } else {
            Fail "Service '$svc' illegally published host ports!"
        }
    }
}

Write-Host "==========================================================" -ForegroundColor Cyan
if ($failed -eq 0) {
    Write-Host " Local Verification: ALL TESTS PASSED" -ForegroundColor Green
    exit 0
} else {
    Write-Host " Local Verification: $failed CHECKS FAILED" -ForegroundColor Red
    exit 1
}
