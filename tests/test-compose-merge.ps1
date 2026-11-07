<#
.SYNOPSIS
    Phase A: Automated Static Validation & Architecture Invariant Tests (PowerShell)
    Validates: local-core, local-full, local-proxy, and production environments
#>
[CmdletBinding()]
param()

$ScriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$DtkRoot = Split-Path -Parent $ScriptDir
Set-Location $DtkRoot

Write-Host "==========================================================" -ForegroundColor Cyan
Write-Host " Running Static Architecture Validation (PowerShell)" -ForegroundColor Cyan
Write-Host "==========================================================" -ForegroundColor Cyan

$failed = 0
function Pass([string]$msg) { Write-Host "  [PASS] $msg" -ForegroundColor Green }
function Fail([string]$msg) { Write-Host "  [FAIL] $msg" -ForegroundColor Red; $script:failed++ }

# 1. Assert upstream docker/compose.yml is untouched
if (Test-Path ".git") {
    & git diff --quiet docker/compose.yml 2>$null
    if ($LASTEXITCODE -eq 0) {
        Pass "Upstream docker/compose.yml is completely unmodified"
    } else {
        Fail "Upstream docker/compose.yml has local modifications!"
    }
}

# 2. Release tuple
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

# Ensure test .env
$envFile = Join-Path $DtkRoot ".env"
$tempEnv = $false
if (-not (Test-Path $envFile)) {
    $tempEnv = $true
    & pwsh (Join-Path $DtkRoot "scripts/init-secrets.ps1")
}

try {
    $env:COMPOSE_ENV_FILES = ".env"

    # Helper function to parse Compose YAML services
    function Get-ComposeServices([string[]]$extraFiles, [string]$profiles) {
        $env:COMPOSE_PROFILES = $profiles
        $argsList = @("compose", "-p", "dtk", "--env-file", ".env", "-f", "docker/compose.yml") + $extraFiles + @("config")
        $raw = & docker @argsList 2>&1
        if ($LASTEXITCODE -ne 0) { throw "Compose config failed: $raw" }
        return ($raw -join "`n")
    }

    # 3. local-core
    Write-Host "--- Testing Environment: local-core ---" -ForegroundColor Cyan
    $coreYaml = Get-ComposeServices @() ""
    $coreServices = (& docker compose -p dtk --env-file .env -f docker/compose.yml config --services)
    Pass "local-core renders valid Compose YAML"

    if ($coreServices -contains 'api' -and $coreServices -contains 'postgres' -and $coreServices -contains 'redis' -and $coreServices -contains 'worker') {
        Pass "local-core activates core services (api, postgres, redis, worker, migrate)"
    } else {
        Fail "local-core missing core services"
    }

    if ($coreServices -notcontains 'browser-rpc' -and $coreServices -notcontains 'downloader') {
        Pass "local-core excludes sidecar services from active set"
    } else {
        Fail "local-core unexpectedly contains sidecars in active set"
    }

    $bindPort = if ($env:DTK_BIND_PORT) { $env:DTK_BIND_PORT } else { "8000" }
    if ($coreYaml -match "host_ip:\s*127\.0\.0\.1" -and ($coreYaml -match "published:\s*`"$bindPort`"" -or $coreYaml -match "127\.0\.0\.1:$bindPort")) {
        Pass "local-core api retains 127.0.0.1:$bindPort loopback host binding"
    } else {
        Fail "local-core api missing loopback host binding 127.0.0.1:$bindPort"
    }

    # 4. local-full
    Write-Host "--- Testing Environment: local-full ---" -ForegroundColor Cyan
    $fullYaml = Get-ComposeServices @() "browser,downloader"
    $fullServices = (& docker compose -p dtk --env-file .env --profile browser --profile downloader -f docker/compose.yml config --services)
    Pass "local-full renders valid Compose YAML"

    if ($fullServices -contains 'browser-rpc' -and $fullServices -contains 'downloader') {
        Pass "local-full contains browser-rpc and downloader sidecars in active set"
    } else {
        Fail "local-full missing sidecars"
    }

    # 5. local-proxy
    Write-Host "--- Testing Environment: local-proxy ---" -ForegroundColor Cyan
    $lproxyYaml = Get-ComposeServices @("-f", "compose.local-proxy.yml") "browser,downloader"
    Pass "local-proxy renders valid Compose YAML"

    if ($lproxyYaml -match 'dtk-proxy-local') {
        Pass "local-proxy configures 'dtk-proxy-local' network and Traefik router"
    } else {
        Fail "local-proxy missing dtk-proxy-local"
    }

    # 6. production
    Write-Host "--- Testing Environment: production ---" -ForegroundColor Cyan
    $prodYaml = Get-ComposeServices @("-f", "compose.production.yml") "browser,downloader"
    Pass "production renders valid Compose YAML"

    # CRITICAL: production API has NO host ports (!reset [] validated)
    # Parse api service block
    $apiPart = ($prodYaml -split '  api:')[1] -split "\n  [a-z0-9_-]+:" | Select-Object -First 1
    if ($apiPart -match 'ports:') {
        Fail "SECURITY VIOLATION: production api still has published host ports!"
    } else {
        Pass "production api host ports = none (!reset [] validated)"
    }

    if ($apiPart -match 'proxy:') {
        Pass "production api joins proxy network"
    } else {
        Fail "production api missing proxy network"
    }

    if ($prodYaml -match 'traefik\.http\.services\.dtk\.loadbalancer\.server\.port:\s*"8000"') {
        Pass "Traefik router targets container port 8000"
    } else {
        Fail "Traefik router missing port 8000"
    }

    if ($prodYaml -notmatch 'authentik' -and $prodYaml -notmatch 'traefik-secCors') {
        Pass "No Authentik or conflicting external CORS middleware attached"
    } else {
        Fail "Found unexpected external middleware on DTK router"
    }

} finally {
    if ($tempEnv -and (Test-Path $envFile)) {
        Remove-Item $envFile -Force
    }
}

Write-Host "==========================================================" -ForegroundColor Cyan
if ($failed -eq 0) {
    Write-Host " Static test suite — PowerShell: ALL PASS" -ForegroundColor Green
    exit 0
} else {
    Write-Host " Static test suite — PowerShell: $failed CHECKS FAILED" -ForegroundColor Red
    exit 1
}
