<#
.SYNOPSIS
    DTK v5.1.10 — Local Release Candidate master test runner.
.DESCRIPTION
    Runs all test suites in sequence and prints a colour-coded summary table.
.PARAMETER SkipDisruptive
    Passes --skip-disruptive through to test-degradation (skips stop/start tests).
.PARAMETER SkipProxy
    Skips the test-local-proxy suite (useful if the local-proxy environment is not running).
#>
[CmdletBinding()]
param(
    [switch]$SkipDisruptive,
    [switch]$SkipProxy
)

$ErrorActionPreference = "Stop"

$ScriptDir  = Split-Path -Parent $MyInvocation.MyCommand.Path
$TestsDir   = Join-Path (Split-Path -Parent $ScriptDir) "tests"

# ---------------------------------------------------------------------------
# Banner
# ---------------------------------------------------------------------------
Write-Host ""
Write-Host "============================================================" -ForegroundColor Cyan
Write-Host "  DTK v5.1.10 — LOCAL RELEASE CANDIDATE CHECK" -ForegroundColor Cyan
Write-Host "============================================================" -ForegroundColor Cyan
Write-Host ""

# ---------------------------------------------------------------------------
# Stage definitions: label, script basename, extra args, skip flag
# ---------------------------------------------------------------------------
$stages = @(
    [PSCustomObject]@{ Stage = 1; Label = "STATIC";               Script = "test-compose-merge.ps1";    ExtraArgs = @();                               Skip = $false }
    [PSCustomObject]@{ Stage = 2; Label = "LOCAL-DISCOVERY";      Script = "test-tiktok-discovery.ps1"; ExtraArgs = @();                               Skip = $false }
    [PSCustomObject]@{ Stage = 3; Label = "LOCAL-DOWNLOADER-E2E"; Script = "test-selective-download.ps1"; ExtraArgs = @();                             Skip = $false }
    [PSCustomObject]@{ Stage = 4; Label = "LOCAL-MCP";            Script = "test-mcp.ps1";              ExtraArgs = @();                               Skip = $false }
    [PSCustomObject]@{ Stage = 5; Label = "LOCAL-PROXY";          Script = "test-local-proxy.ps1";      ExtraArgs = @();                               Skip = $SkipProxy.IsPresent }
    [PSCustomObject]@{ Stage = 6; Label = "LOCAL-DEGRADATION";    Script = "test-degradation.ps1";      ExtraArgs = $(if ($SkipDisruptive) { @("-SkipDisruptive") } else { @() }); Skip = $false }
)

# ---------------------------------------------------------------------------
# Results accumulator
# ---------------------------------------------------------------------------
$results = [ordered]@{}

# ---------------------------------------------------------------------------
# Run stages
# ---------------------------------------------------------------------------
foreach ($s in $stages) {
    $label  = $s.Label
    $n      = $s.Stage
    $script = Join-Path $TestsDir $s.Script

    if ($s.Skip) {
        Write-Host ""
        Write-Host "[SKIPPED] Stage ${n}: ${label}" -ForegroundColor Yellow
        $results[$label] = "SKIP"
        continue
    }

    Write-Host ""
    Write-Host "[RUNNING] Stage ${n}: ${label}..." -ForegroundColor Cyan

    if (-not (Test-Path $script)) {
        Write-Host "  WARNING: $script not found — marking as FAIL" -ForegroundColor Red
        $results[$label] = "FAIL"
        continue
    }

    # Run the script in a child process so exit codes are reliable
    & pwsh -NoProfile -File $script @($s.ExtraArgs)
    $ec = $LASTEXITCODE

    if ($ec -eq 0) {
        $results[$label] = "PASS"
    } else {
        $results[$label] = "FAIL"
    }
}

# ---------------------------------------------------------------------------
# Summary table
# ---------------------------------------------------------------------------
Write-Host ""
Write-Host "============================================================" -ForegroundColor Cyan
Write-Host "LOCAL RELEASE CANDIDATE SUMMARY" -ForegroundColor Cyan
Write-Host "============================================================" -ForegroundColor Cyan

$passCount = 0
$failCount = 0
$skipCount = 0
$totalNonSkip = 0

foreach ($label in $results.Keys) {
    $status = $results[$label]
    $padded = $label.PadRight(22)

    switch ($status) {
        "PASS" {
            Write-Host "${padded}: " -NoNewline
            Write-Host "PASS" -ForegroundColor Green
            $passCount++
            $totalNonSkip++
        }
        "SKIP" {
            Write-Host "${padded}: " -NoNewline
            Write-Host "SKIP" -ForegroundColor Yellow
            $skipCount++
        }
        "FAIL" {
            Write-Host "${padded}: " -NoNewline
            Write-Host "FAIL" -ForegroundColor Red
            $failCount++
            $totalNonSkip++
        }
    }
}

Write-Host "============================================================" -ForegroundColor Cyan

$overallColor = if ($failCount -eq 0) { "Green" } else { "Red" }
$overallWord  = if ($failCount -eq 0) { "PASS" } else { "FAIL" }
$skippedNote  = if ($skipCount -gt 0) { " ($skipCount skipped)" } else { "" }

Write-Host "OVERALL: " -NoNewline
Write-Host "${overallWord}  (${passCount}/${totalNonSkip} stages passed${skippedNote})" -ForegroundColor $overallColor
Write-Host "============================================================" -ForegroundColor Cyan
Write-Host ""

# ---------------------------------------------------------------------------
# Exit code
# ---------------------------------------------------------------------------
if ($failCount -gt 0) {
    exit 1
} else {
    exit 0
}
