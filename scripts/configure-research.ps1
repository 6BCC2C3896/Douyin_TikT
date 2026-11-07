<#
.SYNOPSIS
    Configures DTK runtime settings for research workload.
.DESCRIPTION
    Enforces media download enablement and local storage ceilings:
      media.enabled = true
      media.max_bytes = 1073741824 (1 GB)
      media.max_file_bytes = 536870912 (512 MB)
    Prints before and after configuration states.
#>
[CmdletBinding()]
param(
    [string]$Container = "dtk-api-1"
)

$ErrorActionPreference = "Stop"

Write-Host "================================================================================" -ForegroundColor Cyan
Write-Host "             CONFIGURING DTK RESEARCH SETTINGS & STORAGE CEILINGS               " -ForegroundColor Cyan
Write-Host "================================================================================" -ForegroundColor Cyan

function Get-DtkConfig([string]$key) {
    $raw = docker exec $Container dtk config get $key 2>$null
    if ($raw) {
        $json = $raw | ConvertFrom-Json
        return $json.value
    }
    return $null
}

function Set-DtkConfig([string]$key, [string]$val) {
    docker exec $Container dtk config set $key $val | Out-Null
    if ($LASTEXITCODE -ne 0) {
        throw "Failed to set config $key = $val"
    }
}

$targets = [ordered]@{
    "media.enabled"        = "true"
    "media.max_bytes"      = "1073741824"
    "media.max_file_bytes" = "536870912"
}

Write-Host "`n[Current Configuration (Before)]" -ForegroundColor Yellow
$before = [ordered]@{}
foreach ($k in $targets.Keys) {
    $currentVal = Get-DtkConfig $k
    $before[$k] = $currentVal
    Write-Host ("  {0,-22} : {1}" -f $k, $currentVal)
}

Write-Host "`n[Applying Target Configuration]" -ForegroundColor Yellow
foreach ($k in $targets.Keys) {
    $targetVal = $targets[$k]
    $currentVal = "$($before[$k])".ToLower()
    if ($currentVal -ne $targetVal.ToLower()) {
        Write-Host "  Updating $k -> $targetVal..." -ForegroundColor Cyan
        Set-DtkConfig $k $targetVal
    } else {
        Write-Host "  $k is already $targetVal (no change)" -ForegroundColor Gray
    }
}

Write-Host "`n[Verified Configuration (After)]" -ForegroundColor Green
foreach ($k in $targets.Keys) {
    $afterVal = Get-DtkConfig $k
    $match = if ("$afterVal".ToLower() -eq $targets[$k].ToLower()) { "OK" } else { "MISMATCH" }
    $color = if ($match -eq "OK") { "Green" } else { "Red" }
    Write-Host ("  {0,-22} : {1,-15} [{2}]" -f $k, $afterVal, $match) -ForegroundColor $color
}

Write-Host ""
Write-Host "DTK research configuration successfully applied." -ForegroundColor Green
Write-Host "================================================================================" -ForegroundColor Cyan
