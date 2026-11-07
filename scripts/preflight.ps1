<#
.SYNOPSIS
    Preflight verification for DTK Deployment (PowerShell)
.PARAMETER Environment
    'local-core', 'local-full', 'local-proxy', or 'production'
#>
[CmdletBinding()]
param(
    [ValidateSet("local-core", "local-full", "local-proxy", "production")]
    [string]$Environment = "production"
)

$ScriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$DtkRoot = Split-Path -Parent $ScriptDir
Set-Location $DtkRoot

Write-Host "==========================================================" -ForegroundColor Cyan
Write-Host " Running DTK Preflight Checks [Environment: $Environment]" -ForegroundColor Cyan
Write-Host "==========================================================" -ForegroundColor Cyan

$failed = 0
function Pass([string]$msg) { Write-Host "  [PASS] $msg" -ForegroundColor Green }
function Fail([string]$msg) { Write-Host "  [FAIL] $msg" -ForegroundColor Red; $script:failed++ }
function Warn([string]$msg) { Write-Host "  [WARN] $msg" -ForegroundColor Yellow }

# 1. Release tuple
$versionEnv = Join-Path $DtkRoot "deploy/version.env"
$versionMap = @{}
if (Test-Path $versionEnv) {
    foreach ($line in Get-Content $versionEnv) {
        if ($line -match '^\s*([^#=]+)=(.*)$') {
            $versionMap[$matches[1].Trim()] = $matches[2].Trim()
        }
    }
    Pass "Loaded canonical release definition ($($versionMap['DTK_RELEASE_TAG']))"
} else {
    Fail "deploy/version.env missing!"
}

# 2. Docker daemon & Compose
try {
    $info = docker info 2>$null
    if ($LASTEXITCODE -eq 0) { Pass "Docker daemon is reachable" } else { Fail "Docker daemon is not running" }
} catch {
    Fail "Docker CLI failed"
}

try {
    $compVer = docker compose version 2>$null
    if ($LASTEXITCODE -eq 0) { Pass "Docker Compose is installed ($compVer)" } else { Fail "Docker Compose v2 not available" }
} catch {
    Fail "Docker Compose failed"
}

# 3. Git tag & commit assertions
if (Test-Path ".git") {
    $tag = (& git describe --tags --exact-match 2>$null) -join ""
    if (-not $tag) { $tag = (& git describe --tags 2>$null) -join "" }
    $head = (& git rev-parse HEAD 2>$null) -join ""

    if ($tag -and $tag.StartsWith($versionMap["DTK_RELEASE_TAG"])) {
        Pass "Git tag matches release definition: $tag"
    } else {
        Fail "Git tag mismatch: current='$tag', expected='$($versionMap['DTK_RELEASE_TAG'])'"
    }

    if ($head -and $head.StartsWith($versionMap["DTK_RELEASE_COMMIT"])) {
        Pass "Git HEAD commit matches canonical release: $($head.Substring(0, 12))"
    } else {
        Fail "Git commit mismatch: current='$head', expected='$($versionMap['DTK_RELEASE_COMMIT'])'"
    }
}

# 4. .env checks
$envFile = Join-Path $DtkRoot ".env"
$envMap = @{}
if (Test-Path $envFile) {
    Pass ".env file exists"
    foreach ($line in Get-Content $envFile) {
        if ($line -match '^\s*([^#=]+)=(.*)$') {
            $envMap[$matches[1].Trim()] = $matches[2].Trim()
        }
    }

    $secretKey = $envMap["DTK_SECRET_KEY"]
    if ($secretKey -and $secretKey.Length -ge 32) {
        Pass "DTK_SECRET_KEY is configured (length $($secretKey.Length))"
    } else {
        Fail "DTK_SECRET_KEY is missing or shorter than 32 characters"
    }

    if ($envMap["POSTGRES_PASSWORD"]) { Pass "POSTGRES_PASSWORD is set" } else { Fail "POSTGRES_PASSWORD is missing" }
    if ($envMap["REDIS_PASSWORD"]) { Pass "REDIS_PASSWORD is set" } else { Fail "REDIS_PASSWORD is missing" }
    if ($envMap["DTK_DOWNLOADER_TOKEN"]) { Pass "DTK_DOWNLOADER_TOKEN is set" } else { Fail "DTK_DOWNLOADER_TOKEN is missing" }

    $tag = $envMap["DTK_IMAGE_TAG"]
    if ($tag -and ($tag.StartsWith("sha-$($versionMap['DTK_RELEASE_COMMIT'])") -or $tag.StartsWith($versionMap['DTK_RELEASE_COMMIT']))) {
        Pass "DTK_IMAGE_TAG is pinned to immutable commit SHA: $tag"
    } else {
        Fail "DTK_IMAGE_TAG is '$tag', expected immutable SHA 'sha-$($versionMap['DTK_RELEASE_COMMIT'])'"
    }
} else {
    Fail ".env file is missing. Run 'pwsh scripts/init-secrets.ps1' first."
}

# 5. Diagnostic Port (local modes)
if ($Environment -ne "production") {
    $bindPort = if ($envMap["DTK_BIND_PORT"]) { [int]$envMap["DTK_BIND_PORT"] } else { 8000 }
    $bindHost = if ($envMap["DTK_BIND_HOST"]) { $envMap["DTK_BIND_HOST"] } else { "127.0.0.1" }
    try {
        $tcp = New-Object System.Net.Sockets.TcpClient
        $iar = $tcp.BeginConnect($bindHost, $bindPort, $null, $null)
        $success = $iar.AsyncWaitHandle.WaitOne(300, $false)
        if ($success -and $tcp.Connected) {
            $tcp.EndConnect($iar)
            $tcp.Close()
            Warn "Diagnostic port $bindHost`:$bindPort is currently in use"
        } else {
            Pass "Diagnostic port $bindHost`:$bindPort is free"
        }
    } catch {
        Pass "Diagnostic port $bindHost`:$bindPort is free"
    }
}

# 6. Proxy Preflight
if ($Environment -eq "local-proxy") {
    $netCheck = docker network inspect "dtk-proxy-local" 2>$null
    if ($LASTEXITCODE -eq 0) {
        Pass "Local proxy network 'dtk-proxy-local' exists"
    } else {
        Warn "Local proxy network 'dtk-proxy-local' will be created on start"
    }
} elseif ($Environment -eq "production") {
    $proxyNet = if ($envMap["DTK_PROXY_NETWORK"]) { $envMap["DTK_PROXY_NETWORK"] } else { "proxy" }
    $netCheck = docker network inspect $proxyNet 2>$null
    if ($LASTEXITCODE -eq 0) {
        Pass "External Traefik network '$proxyNet' exists"
    } else {
        Fail "External network '$proxyNet' does not exist"
    }

    $domain = $envMap["DTK_DOMAIN"]
    if ($domain -and $domain -ne "dtk.example.com") {
        Pass "DTK_DOMAIN is configured: $domain"
    } else {
        Fail "DTK_DOMAIN is empty or placeholder: '$domain'"
    }

    $allowIps = $envMap["DTK_FORWARDED_ALLOW_IPS"]
    if (-not $allowIps) {
        Fail "DTK_FORWARDED_ALLOW_IPS is unset"
    } elseif ($allowIps -eq "*") {
        Fail "SECURITY FAILURE: DTK_FORWARDED_ALLOW_IPS is wildcard '*'! Rejecting insecure configuration."
    } else {
        Pass "DTK_FORWARDED_ALLOW_IPS is restricted: $allowIps"
    }
}

Write-Host "==========================================================" -ForegroundColor Cyan
if ($failed -eq 0) {
    Write-Host " Preflight Status: ALL CHECKS PASSED" -ForegroundColor Green
    exit 0
} else {
    Write-Host " Preflight Status: $failed CHECKS FAILED" -ForegroundColor Red
    exit 1
}
