<#
.SYNOPSIS
    Verification Suite for 'local-full' Environment (PowerShell)
#>
[CmdletBinding()]
param()

$ScriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$DtkRoot = Split-Path -Parent $ScriptDir
Set-Location $DtkRoot

Write-Host "==========================================================" -ForegroundColor Cyan
Write-Host " Running Verification Suite: [local-full] (PowerShell)" -ForegroundColor Cyan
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

Write-Host "--- 1. Service Health Checks ---"
$services = @("postgres", "redis", "api", "worker", "browser-rpc", "downloader")
foreach ($svc in $services) {
    $cid = docker compose -p dtk ps -q $svc 2>$null
    if ($cid) {
        $raw = docker inspect $cid | ConvertFrom-Json
        $state = $raw[0].State
        $health = if ($state.Health) { $state.Health.Status } else { $state.Status }
        if ($health -eq "healthy" -or $health -eq "running") {
            Pass "Service '$svc' is $health"
        } else {
            Fail "Service '$svc' status is: $health"
        }
    } else {
        Fail "Required service '$svc' container not found"
    }
}

Write-Host "--- 2. HTTP Endpoints Verification ---"
$endpoints = @("/healthz", "/readyz")
foreach ($ep in $endpoints) {
    try {
        $resp = Invoke-WebRequest -Uri "$baseUrl$ep" -UseBasicParsing -TimeoutSec 4 -ErrorAction SilentlyContinue
        if ($resp.StatusCode -eq 200) { Pass "GET $ep returned HTTP 200" } else { Fail "GET $ep returned HTTP $($resp.StatusCode)" }
    } catch {
        Fail "GET $ep failed: $_"
    }
}

Write-Host "--- 3. Browser RPC Health & CloakBrowser Pin ---"
$apiCid = docker compose -p dtk ps -q api 2>$null
if ($apiCid) {
    $pyCheck = @"
import urllib.request, json, sys
try:
    with urllib.request.urlopen("http://browser-rpc:9000/rpc/health", timeout=5) as r:
        d = json.load(r)
        if d.get("status") == "ok":
            print("OK:" + str(d.get("backend", "cloak")))
        else:
            print("FAIL_STATUS:" + str(d.get("status")))
except Exception as e:
    print("FAIL_ERR:" + str(e))
"@
    $rpcOut = (& docker exec $apiCid python -c $pyCheck 2>$null) -join ""
    if ($rpcOut -match "^OK:") {
        Pass "Browser RPC reported status 'ok' (backend: $($rpcOut.Substring(3)))"
    } else {
        Fail "Browser RPC probe failed: $rpcOut"
    }

    Write-Host "--- 4. DTK Diagnostics (TikTok Platform) ---"
    & docker exec $apiCid dtk diagnose --platform tiktok 2>$null
    if ($LASTEXITCODE -eq 0) {
        Pass "dtk diagnose --platform tiktok completed successfully"
    } else {
        Fail "dtk diagnose reported failure"
    }
} else {
    Fail "API container not available for internal RPC verification"
}

Write-Host "--- 5. Host Port Isolation ---"
foreach ($svc in @("postgres", "redis", "browser-rpc", "downloader")) {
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
    Write-Host " local-full Verification: ALL CHECKS PASSED" -ForegroundColor Green
    exit 0
} else {
    Write-Host " local-full Verification: $failed CHECKS FAILED" -ForegroundColor Red
    exit 1
}
