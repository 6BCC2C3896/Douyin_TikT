<#
.SYNOPSIS
    Database & TimescaleDB Dump with Metadata Manifest (PowerShell)
#>
[CmdletBinding()]
param()

$ErrorActionPreference = "Stop"

$ScriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$DtkRoot = Split-Path -Parent $ScriptDir
Set-Location $DtkRoot

$VersionEnv = Join-Path $DtkRoot "deploy/version.env"
$versionMap = @{}
if (Test-Path $VersionEnv) {
    foreach ($line in Get-Content $VersionEnv) {
        if ($line -match '^\s*([^#=]+)=(.*)$') {
            $versionMap[$matches[1].Trim()] = $matches[2].Trim()
        }
    }
}

$backupDir = Join-Path $DtkRoot "backups/db"
if (-not (Test-Path $backupDir)) {
    New-Item -ItemType Directory -Path $backupDir -Force | Out-Null
}

$timestamp = (Get-Date).ToUniversalTime().ToString("yyyyMMdd_HHmmssZ")
$dumpFile = Join-Path $backupDir "dtk_db_${timestamp}.dump"
$manifestFile = Join-Path $backupDir "dtk_db_${timestamp}.json"

$pgCid = docker compose -p dtk ps -q postgres 2>$null
if (-not $pgCid) {
    Write-Error "ERROR: PostgreSQL container is not running."
    exit 1
}

$apiCid = docker compose -p dtk ps -q api 2>$null

Write-Host "Executing PostgreSQL custom-format dump into $dumpFile..." -ForegroundColor Cyan
& docker exec $pgCid pg_dump -U dtk -d dtk -Fc -f /tmp/dtk_backup.dump
& docker cp "${pgCid}:/tmp/dtk_backup.dump" $dumpFile
& docker exec $pgCid rm -f /tmp/dtk_backup.dump

Write-Host "Querying database metadata..." -ForegroundColor Cyan
$pgVer = (& docker exec $pgCid psql -U dtk -d dtk -t -A -c "SELECT version();" 2>$null) -join " "
$tsVer = (& docker exec $pgCid psql -U dtk -d dtk -t -A -c "SELECT extversion FROM pg_extension WHERE extname = 'timescaledb';" 2>$null) -join " "

$migRev = "unknown"
if ($apiCid) {
    $migOut = (& docker exec $apiCid dtk migrate --show 2>$null) -join " "
    if ($migOut -match '([a-f0-9]{12,})') {
        $migRev = $matches[1]
    }
}

$fileInfo = Get-Item $dumpFile
$manifest = [PSCustomObject]@{
    timestamp          = $timestamp
    dtk_release_tag    = $versionMap["DTK_RELEASE_TAG"]
    dtk_release_commit = $versionMap["DTK_RELEASE_COMMIT"]
    dtk_image_tag      = $versionMap["DTK_IMAGE_TAG"]
    migration_revision = $migRev
    postgres_version   = $pgVer
    timescaledb_version= $tsVer
    dump_file          = (Split-Path -Leaf $dumpFile)
    dump_size_bytes    = $fileInfo.Length
}

$manifestJson = $manifest | ConvertTo-Json -Depth 4
[System.IO.File]::WriteAllText($manifestFile, $manifestJson, (New-Object System.Text.UTF8Encoding($false)))

Write-Host "Database dump complete:" -ForegroundColor Green
Write-Host "  Dump:     $dumpFile"
Write-Host "  Manifest: $manifestFile"
