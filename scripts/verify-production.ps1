<#
.SYNOPSIS
    Production Verification Suite for DTK (PowerShell)
#>
[CmdletBinding()]
param()

$ScriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$DtkRoot = Split-Path -Parent $ScriptDir
Set-Location $DtkRoot

Write-Host "==========================================================" -ForegroundColor Cyan
Write-Host " Running Verification Suite: [production] (PowerShell)" -ForegroundColor Cyan
Write-Host "==========================================================" -ForegroundColor Cyan

$failed = 0
function Pass([string]$msg) { Write-Host "  [PASS] $msg" -ForegroundColor Green }
function Fail([string]$msg) { Write-Host "  [FAIL] $msg" -ForegroundColor Red; $script:failed++ }
function Warn([string]$msg) { Write-Host "  [WARN] $msg" -ForegroundColor Yellow }

$envFile = Join-Path $DtkRoot ".env"
$envMap = @{}
if (Test-Path $envFile) {
    foreach ($line in Get-Content $envFile) {
        if ($line -match '^\s*([^#=]+)=(.*)$') {
            $envMap[$matches[1].Trim()] = $matches[2].Trim()
        }
    }
}

$domain = if ($envMap["DTK_DOMAIN"]) { $envMap["DTK_DOMAIN"] } else { "dtk.attentioneconomy.io" }
$proxyNet = if ($envMap["DTK_PROXY_NETWORK"]) { $envMap["DTK_PROXY_NETWORK"] } else { "proxy" }

Write-Host "--- Layer 1: Container State & Host Port Policy ---"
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
            Fail "Service '$svc' status: $health"
        }

        # Assert no published host ports in production
        $ports = $raw[0].NetworkSettings.Ports
        $hasHostPort = $false
        if ($ports) {
            foreach ($p in $ports.PSObject.Properties) {
                if ($p.Value) { $hasHostPort = $true; break }
            }
        }
        if (-not $hasHostPort) {
            Pass "Service '$svc' publishes NO host ports (strict Traefik ingress enforced)"
        } else {
            Fail "SECURITY VIOLATION: Service '$svc' illegally published host ports!"
        }
    } else {
        Fail "Required production service '$svc' not running"
    }
}

Write-Host "--- Layer 2: In-Container Health Verification ---"
$apiCid = docker compose -p dtk ps -q api 2>$null
if ($apiCid) {
    $probePy = @"
import urllib.request, sys
try:
    with urllib.request.urlopen("http://127.0.0.1:8000/readyz", timeout=3) as r:
        sys.exit(0 if r.status == 200 else 1)
except Exception:
    sys.exit(1)
"@
    & docker exec $apiCid python -c $probePy 2>$null
    if ($LASTEXITCODE -eq 0) {
        Pass "Internal container /readyz probe returned HTTP 200"
    } else {
        Fail "Internal container /readyz probe failed"
    }
} else {
    Fail "API container not available for internal probe"
}

Write-Host "--- Layer 3: Public Traefik Ingress (HTTPS) ---"
try {
    $resp = Invoke-WebRequest -Uri "https://$domain/readyz" -UseBasicParsing -TimeoutSec 8 -ErrorAction SilentlyContinue
    if ($resp.StatusCode -eq 200) {
        Pass "Public HTTPS GET /readyz via Traefik returned HTTP 200"
    } else {
        Warn "Public HTTPS GET /readyz returned HTTP $($resp.StatusCode)"
    }
} catch {
    Warn "Public HTTPS GET /readyz failed (May be unresolvable off the production VPS): $_"
}

Write-Host "--- Proxy Network Topology & Isolation ---"
if ($apiCid) {
    $raw = docker inspect $apiCid | ConvertFrom-Json
    $nets = $raw[0].NetworkSettings.Networks.PSObject.Properties.Name
    if ($nets -contains $proxyNet) {
        Pass "API container joined external proxy network '$proxyNet'"
    } else {
        Fail "API container missing '$proxyNet' network"
    }
}

foreach ($svc in @("postgres", "redis", "browser-rpc", "downloader")) {
    $cid = docker compose -p dtk ps -q $svc 2>$null
    if ($cid) {
        $raw = docker inspect $cid | ConvertFrom-Json
        $nets = $raw[0].NetworkSettings.Networks.PSObject.Properties.Name
        if ($nets -contains $proxyNet) {
            Fail "CRITICAL VIOLATION: Service '$svc' joined '$proxyNet'!"
        } else {
            Pass "Service '$svc' isolated from '$proxyNet'"
        }
    }
}

Write-Host "==========================================================" -ForegroundColor Cyan
if ($failed -eq 0) {
    Write-Host " production Verification: ALL APPLICABLE CHECKS PASSED" -ForegroundColor Green
    exit 0
} else {
    Write-Host " production Verification: $failed CHECKS FAILED" -ForegroundColor Red
    exit 1
}
