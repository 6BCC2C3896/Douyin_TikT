<#
.SYNOPSIS
    Unified Docker Compose Wrapper for DTK (Douyin_TikTok_Download_API)
.PARAMETER Environment
    'local-core', 'local-full', 'local-proxy', or 'production'
.PARAMETER Command
    config, pull, build, migrate, up, down, restart, ps, logs, verify, diagnose, version, backup-app, backup-db, backup-all, restore-drill
#>
[CmdletBinding()]
param(
    [Parameter(Position=0, Mandatory=$true)]
    [ValidateSet("local-core", "local-full", "local-proxy", "production")]
    [string]$Environment,

    [Parameter(Position=1, Mandatory=$true)]
    [ValidateSet("config", "pull", "build", "migrate", "up", "down", "restart", "ps", "logs", "verify", "diagnose", "version", "backup-app", "backup-db", "backup-all", "restore-drill", "feature-status", "configure-research", "import-identity", "research-smoke", "local-release-candidate")]
    [string]$Command,

    [Parameter(Position=2, ValueFromRemainingArguments=$true)]
    [string[]]$ExtraArgs
)

$ErrorActionPreference = "Stop"

$ScriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$DtkRoot = Split-Path -Parent $ScriptDir
Set-Location $DtkRoot

# Load canonical release tuple
$VersionEnv = Join-Path $DtkRoot "deploy/version.env"
if (Test-Path $VersionEnv) {
    foreach ($line in Get-Content $VersionEnv) {
        if ($line -match '^\s*([^#=]+)=(.*)$') {
            [System.Environment]::SetEnvironmentVariable($matches[1].Trim(), $matches[2].Trim())
        }
    }
}

$EnvFile = Join-Path $DtkRoot ".env"
if (-not (Test-Path $EnvFile)) {
    Write-Error "ERROR: $EnvFile not found. Run 'pwsh scripts/init-secrets.ps1' to initialize secrets."
    exit 1
}

$env:COMPOSE_ENV_FILES = ".env"

$composeFiles = @("-f", "docker/compose.yml")

$hostOverride = if ($env:DTK_HOST_OVERRIDE) { $env:DTK_HOST_OVERRIDE } else { "compose.host.yml" }
if (Test-Path (Join-Path $DtkRoot $hostOverride)) {
    $composeFiles += @("-f", $hostOverride)
}

switch ($Environment) {
    "local-core" {
        $env:COMPOSE_PROFILES = ""
    }
    "local-full" {
        $env:COMPOSE_PROFILES = "browser,downloader"
    }
    "local-proxy" {
        $env:COMPOSE_PROFILES = "browser,downloader"
        $composeFiles += @("-f", "compose.local-proxy.yml")
    }
    "production" {
        $env:COMPOSE_PROFILES = "browser,downloader"
        $composeFiles += @("-f", "compose.production.yml")
    }
}

function Invoke-DtkCompose([string[]]$argsList) {
    $baseArgs = @("compose", "-p", "dtk", "--env-file", ".env") + $composeFiles + $argsList
    & docker @baseArgs
    if ($LASTEXITCODE -ne 0) {
        exit $LASTEXITCODE
    }
}

function Ensure-Network([string]$netName) {
    docker network inspect $netName 2>$null
    if ($LASTEXITCODE -ne 0) {
        Write-Host "Creating external network '$netName'..." -ForegroundColor Cyan
        docker network create $netName | Out-Null
    }
}

switch ($Command) {
    "config" {
        Invoke-DtkCompose (@("config") + $ExtraArgs)
    }
    "pull" {
        Write-Host "Pulling published images ($($env:DTK_IMAGE_TAG))..." -ForegroundColor Cyan
        Invoke-DtkCompose (@("pull", "api", "worker", "migrate", "downloader") + $ExtraArgs)
    }
    "build" {
        Write-Host "Building repository images (browser-rpc)..." -ForegroundColor Cyan
        Invoke-DtkCompose (@("build", "browser-rpc") + $ExtraArgs)
    }
    "migrate" {
        Write-Host "Ensuring postgres is healthy before migrations..." -ForegroundColor Cyan
        Invoke-DtkCompose (@("up", "-d", "postgres"))
        Invoke-DtkCompose (@("up", "migrate") + $ExtraArgs)
    }
    "up" {
        if ($Environment -eq "local-proxy") {
            Ensure-Network "dtk-proxy-local"
            docker compose -f deploy/local-traefik/compose.yml up -d
        }
        Write-Host "Starting DTK [Environment: $Environment]..." -ForegroundColor Cyan
        Invoke-DtkCompose (@("up", "-d") + $ExtraArgs)
    }
    "down" {
        Write-Host "Stopping DTK [Environment: $Environment]..." -ForegroundColor Cyan
        Invoke-DtkCompose (@("down") + $ExtraArgs)
        if ($Environment -eq "local-proxy") {
            docker compose -f deploy/local-traefik/compose.yml down 2>$null
        }
    }
    "restart" {
        Invoke-DtkCompose (@("restart") + $ExtraArgs)
    }
    "ps" {
        Invoke-DtkCompose (@("ps") + $ExtraArgs)
    }
    "logs" {
        Invoke-DtkCompose (@("logs") + $ExtraArgs)
    }
    "verify" {
        switch ($Environment) {
            "local-core" { & (Join-Path $ScriptDir "verify-local-core.ps1") @ExtraArgs }
            "local-full" { & (Join-Path $ScriptDir "verify-local-full.ps1") @ExtraArgs }
            "local-proxy" { & (Join-Path $ScriptDir "verify-local-proxy.ps1") @ExtraArgs }
            "production" { & (Join-Path $ScriptDir "verify-production.ps1") @ExtraArgs }
        }
    }
    "diagnose" {
        Invoke-DtkCompose (@("exec", "api", "dtk", "diagnose") + $ExtraArgs)
    }
    "version" {
        Write-Host "Canonical Release Definition:" -ForegroundColor Cyan
        Get-Content $VersionEnv
        Write-Host ""
        Write-Host "Container Application Version:" -ForegroundColor Cyan
        Invoke-DtkCompose (@("exec", "api", "dtk", "--version"))
    }
    "backup-app" {
        Write-Host "Creating DTK logical application backup..." -ForegroundColor Cyan
        Invoke-DtkCompose (@("exec", "api", "dtk", "backup", "create") + $ExtraArgs)
    }
    "backup-db" {
        & (Join-Path $ScriptDir "backup-db.ps1") @ExtraArgs
    }
    "backup-all" {
        Write-Host "--- 1. Creating logical app backup ---" -ForegroundColor Cyan
        Invoke-DtkCompose (@("exec", "api", "dtk", "backup", "create") + $ExtraArgs)
        Write-Host "--- 2. Creating database dump & recovery manifest ---" -ForegroundColor Cyan
        & (Join-Path $ScriptDir "backup-db.ps1") @ExtraArgs
    }
    "restore-drill" {
        & (Join-Path $ScriptDir "restore-drill.ps1") @ExtraArgs
    }
    "feature-status" {
        & (Join-Path $ScriptDir "feature-status.ps1") @ExtraArgs
    }
    "configure-research" {
        & (Join-Path $ScriptDir "configure-research.ps1") @ExtraArgs
    }
    "import-identity" {
        & (Join-Path $ScriptDir "import-identity.ps1") @ExtraArgs
    }
    "research-smoke" {
        & (Join-Path $ScriptDir "research-smoke.ps1") @ExtraArgs
    }
    "local-release-candidate" {
        & (Join-Path $ScriptDir "local-release-candidate.ps1") @ExtraArgs
    }
}
