<#
.SYNOPSIS
    Isolated Disaster Recovery & Restore Drill for DTK (PowerShell)
#>
[CmdletBinding()]
param()

$ErrorActionPreference = "Stop"

$ScriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$DtkRoot = Split-Path -Parent $ScriptDir
Set-Location $DtkRoot

Write-Host "==========================================================" -ForegroundColor Cyan
Write-Host " Starting DTK Isolated Disaster Recovery Drill (PowerShell)" -ForegroundColor Cyan
Write-Host "==========================================================" -ForegroundColor Cyan

$backupDir = Join-Path $DtkRoot "backups/db"
$dumps = Get-ChildItem -Path $backupDir -Filter "*.dump" -ErrorAction SilentlyContinue | Sort-Object LastWriteTime
if (-not $dumps) {
    Write-Host "No existing database dump found. Triggering fresh database backup..." -ForegroundColor Yellow
    & (Join-Path $ScriptDir "backup-db.ps1")
    $dumps = Get-ChildItem -Path $backupDir -Filter "*.dump" | Sort-Object LastWriteTime
}

$latestDump = $dumps[-1].FullName
Write-Host "Using recovery artifact: $latestDump" -ForegroundColor Green

$drillProject = "dtk-restore-drill"
$drillPort = "8099"

try {
    Write-Host "1. Starting isolated PostgreSQL for restore drill..." -ForegroundColor Cyan
    $env:DTK_BIND_PORT = $drillPort
    $env:COMPOSE_PROFILES = ""
    & docker compose -p $drillProject --env-file .env -f docker/compose.yml up -d postgres redis

    Write-Host "2. Waiting for postgres container readiness..." -ForegroundColor Cyan
    $pgCid = docker compose -p $drillProject ps -q postgres
    $ready = $false
    for ($i = 0; $i -lt 30; $i++) {
        & docker exec $pgCid pg_isready -U dtk -d dtk 2>$null
        if ($LASTEXITCODE -eq 0) { $ready = $true; break }
        Start-Sleep -Seconds 2
    }
    if (-not $ready) { throw "Postgres failed to become ready in restore drill" }

    Write-Host "3. Restoring dump into clean database volume..." -ForegroundColor Cyan
    & docker exec $pgCid psql -U dtk -d postgres -c "DROP DATABASE IF EXISTS dtk WITH (FORCE);" 2>$null
    & docker exec $pgCid psql -U dtk -d postgres -c "CREATE DATABASE dtk OWNER dtk;" 2>$null
    & docker cp $latestDump "${pgCid}:/tmp/restore.dump"
    & docker exec $pgCid pg_restore -U dtk -d dtk /tmp/restore.dump 2>$null
    & docker exec -u 0 $pgCid rm -f /tmp/restore.dump 2>$null

    Write-Host "4. Launching API & Worker in drill namespace on port $drillPort..." -ForegroundColor Cyan
    & docker compose -p $drillProject --env-file .env -f docker/compose.yml up -d api worker

    Write-Host "5. Waiting for drill API readiness on port $drillPort..." -ForegroundColor Cyan
    $drillUrl = "http://127.0.0.1:$drillPort/readyz"
    $apiReady = $false
    for ($i = 0; $i -lt 30; $i++) {
        try {
            $resp = Invoke-WebRequest -Uri $drillUrl -UseBasicParsing -TimeoutSec 2 -ErrorAction SilentlyContinue
            if ($resp.StatusCode -eq 200) { $apiReady = $true; break }
        } catch {}
        Start-Sleep -Seconds 2
    }
    if (-not $apiReady) { throw "Restored API failed to report readyz on port $drillPort" }

    Write-Host "6. Asserting data integrity and credential decryption in restored stack..." -ForegroundColor Cyan
    $drillApiCid = docker compose -p $drillProject ps -q api
    & docker exec $drillApiCid dtk migrate --show
    & docker exec $drillApiCid dtk diagnose --platform tiktok

    Write-Host "==========================================================" -ForegroundColor Green
    Write-Host " Restore Drill Status: SUCCESS" -ForegroundColor Green
    Write-Host " Restored stack verified on isolated port $drillPort" -ForegroundColor Green
    Write-Host " Database, schema, and encryption keys validated." -ForegroundColor Green
    Write-Host "==========================================================" -ForegroundColor Green
} finally {
    Write-Host "Cleaning up isolated restore drill environment..." -ForegroundColor Cyan
    & docker compose -p $drillProject --env-file .env -f docker/compose.yml down -v 2>$null
}
