<#
.SYNOPSIS
    Verification Suite for 'local-proxy' Environment (PowerShell)
#>
[CmdletBinding()]
param()

$ScriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$DtkRoot = Split-Path -Parent $ScriptDir
Set-Location $DtkRoot

Write-Host "==========================================================" -ForegroundColor Cyan
Write-Host " Running Verification Suite: [local-proxy] (PowerShell)" -ForegroundColor Cyan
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
$directUrl = "http://${bindHost}:${bindPort}"
$proxyPort = if ($envMap["DTK_LOCAL_TRAEFIK_PORT"]) { $envMap["DTK_LOCAL_TRAEFIK_PORT"] } elseif ($env:DTK_LOCAL_TRAEFIK_PORT) { $env:DTK_LOCAL_TRAEFIK_PORT } else { "8088" }
$proxyUrl = "http://127.0.0.1:${proxyPort}"
$localDomain = if ($envMap["DTK_LOCAL_DOMAIN"]) { $envMap["DTK_LOCAL_DOMAIN"] } elseif ($env:DTK_LOCAL_DOMAIN) { $env:DTK_LOCAL_DOMAIN } else { "dtk.localhost" }

Write-Host "--- 1. Direct Diagnostic Loopback Ingress ---"
try {
    $resp = Invoke-WebRequest -Uri "$directUrl/readyz" -UseBasicParsing -TimeoutSec 4 -ErrorAction SilentlyContinue
    if ($resp.StatusCode -eq 200) { Pass "Direct loopback GET /readyz returned HTTP 200" } else { Fail "Direct loopback GET /readyz returned HTTP $($resp.StatusCode)" }
} catch {
    Fail "Direct loopback GET /readyz failed: $_"
}

Write-Host "--- 2. Proxied Traefik Ingress ($localDomain) ---"
try {
    $resp = Invoke-WebRequest -Uri "$proxyUrl/readyz" -Headers @{ Host = $localDomain } -UseBasicParsing -TimeoutSec 5 -ErrorAction SilentlyContinue
    if ($resp.StatusCode -eq 200) { Pass "Proxied GET /readyz via Traefik (Host: $localDomain) returned HTTP 200" } else { Fail "Proxied GET /readyz via Traefik returned HTTP $($resp.StatusCode)" }
} catch {
    Fail "Proxied GET /readyz failed: $_"
}

Write-Host "--- 3. Local Traefik Network Isolation ---"
$apiCid = docker compose -p dtk ps -q api 2>$null
if ($apiCid) {
    $raw = docker inspect $apiCid | ConvertFrom-Json
    $nets = $raw[0].NetworkSettings.Networks.PSObject.Properties.Name
    if ($nets -contains "dtk-proxy-local") {
        Pass "API container attached to 'dtk-proxy-local'"
    } else {
        Fail "API container missing 'dtk-proxy-local' network"
    }
}

foreach ($svc in @("postgres", "redis", "browser-rpc", "downloader")) {
    $cid = docker compose -p dtk ps -q $svc 2>$null
    if ($cid) {
        $raw = docker inspect $cid | ConvertFrom-Json
        $nets = $raw[0].NetworkSettings.Networks.PSObject.Properties.Name
        if ($nets -contains "dtk-proxy-local") {
            Fail "CRITICAL ISOLATION FAILURE: Service '$svc' attached to 'dtk-proxy-local'!"
        } else {
            Pass "Service '$svc' isolated from local proxy network"
        }
    }
}

Write-Host "==========================================================" -ForegroundColor Cyan
if ($failed -eq 0) {
    Write-Host " local-proxy Verification: ALL CHECKS PASSED" -ForegroundColor Green
    exit 0
} else {
    Write-Host " local-proxy Verification: $failed CHECKS FAILED" -ForegroundColor Red
    exit 1
}
