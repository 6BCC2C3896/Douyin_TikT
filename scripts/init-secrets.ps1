<#
.SYNOPSIS
    Generates secure bootstrap secrets for DTK deployment (Idempotent).
.PARAMETER Force
    Overwrites existing .env if already present.
#>
[CmdletBinding()]
param(
    [switch]$Force
)

$ErrorActionPreference = "Stop"

$ScriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$DtkRoot = Split-Path -Parent $ScriptDir
$EnvFile = Join-Path $DtkRoot ".env"
$ExampleFile = Join-Path $DtkRoot ".env.deploy.example"
$VersionEnv = Join-Path $DtkRoot "deploy/version.env"

if ((Test-Path $EnvFile) -and -not $Force) {
    Write-Error "ERROR: $EnvFile already exists. Refusing to overwrite existing secrets. Pass -Force to regenerate. WARNING: Rotating DTK_SECRET_KEY invalidates stored identity credentials!"
    exit 1
}

if (-not (Test-Path $ExampleFile)) {
    Write-Error "ERROR: Template file $ExampleFile not found."
    exit 1
}

$imageTag = $null
if (Test-Path $VersionEnv) {
    foreach ($line in Get-Content $VersionEnv) {
        if ($line -match '^\s*DTK_IMAGE_TAG=(.*)$') {
            $imageTag = $matches[1].Trim()
        }
    }
}

Write-Host "Generating cryptographic secrets for DTK deployment..." -ForegroundColor Cyan

function New-SecureBytes([int]$count) {
    $bytes = New-Object byte[] $count
    $rng = [System.Security.Cryptography.RandomNumberGenerator]::Create()
    $rng.GetBytes($bytes)
    return $bytes
}

$secretKey = [Convert]::ToBase64String((New-SecureBytes 48))
$pgPass = -join ((New-SecureBytes 24) | ForEach-Object { "{0:x2}" -f $_ })
$redisPass = -join ((New-SecureBytes 24) | ForEach-Object { "{0:x2}" -f $_ })
$dlToken = -join ((New-SecureBytes 24) | ForEach-Object { "{0:x2}" -f $_ })

$content = Get-Content -Raw -Path $ExampleFile -Encoding UTF8

$content = $content -replace '(?m)^DTK_SECRET_KEY=.*', "DTK_SECRET_KEY=$secretKey"
$content = $content -replace '(?m)^POSTGRES_PASSWORD=.*', "POSTGRES_PASSWORD=$pgPass"
$content = $content -replace '(?m)^REDIS_PASSWORD=.*', "REDIS_PASSWORD=$redisPass"
$content = $content -replace '(?m)^DTK_DOWNLOADER_TOKEN=.*', "DTK_DOWNLOADER_TOKEN=$dlToken"
$content = $content -replace '(?m)^DTK_DATABASE_URL=.*', "DTK_DATABASE_URL=postgresql+asyncpg://dtk:$($pgPass)@postgres:5432/dtk"
$content = $content -replace '(?m)^DTK_REDIS_URL=.*', "DTK_REDIS_URL=redis://:$($redisPass)@redis:6379/0"

if ($imageTag) {
    $content = $content -replace '(?m)^DTK_IMAGE_TAG=.*', "DTK_IMAGE_TAG=$imageTag"
}

$utf8NoBom = New-Object System.Text.UTF8Encoding($false)
[System.IO.File]::WriteAllText($EnvFile, $content, $utf8NoBom)

Write-Host "Successfully materialized secrets into $EnvFile." -ForegroundColor Green
Write-Host "Keep $EnvFile safe and never commit to version control." -ForegroundColor Yellow
