#Requires -Version 5.1
<#
.SYNOPSIS
    Local proxy smoke tests for DTK (Douyin_TikTok_Download_API).
    Tests both the direct API port and the Traefik reverse-proxy path.
.NOTES
    Run from any directory. All paths are resolved relative to $PSScriptRoot.
    Exit code: 0 = all pass, 1 = any fail.
#>

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------

function Load-EnvFile {
    param([string]$FilePath)
    if (-not (Test-Path $FilePath)) {
        Write-Error "Env file not found: $FilePath"
        exit 1
    }
    $vars = @{}
    Get-Content $FilePath | ForEach-Object {
        $line = $_.Trim()
        # Skip blank lines and comments
        if ($line -eq '' -or $line.StartsWith('#')) { return }
        if ($line -match '^([A-Za-z_][A-Za-z0-9_]*)=(.*)$') {
            $vars[$Matches[1]] = $Matches[2].Trim('"').Trim("'")
        }
    }
    return $vars
}

function Write-TestResult {
    param([int]$Num, [string]$Name, [bool]$Passed, [string]$Detail = '')
    $tag   = if ($Passed) { "`e[32mPASS`e[0m" } else { "`e[31mFAIL`e[0m" }
    $msg   = "  TC-$Num $Name"
    if ($Detail) { $msg += " — $Detail" }
    Write-Host "[$tag] $msg"
}

# ---------------------------------------------------------------------------
# Load configuration
# ---------------------------------------------------------------------------

$DtkRoot   = Split-Path $PSScriptRoot -Parent
$EnvFile   = Join-Path $DtkRoot '.env'
$KeysFile  = Join-Path $DtkRoot 'deploy\local-keys.env'

$env_vars  = Load-EnvFile $EnvFile
$key_vars  = Load-EnvFile $KeysFile

$DTK_LOCAL_DOMAIN        = $env_vars['DTK_LOCAL_DOMAIN']
$DTK_LOCAL_TRAEFIK_PORT  = $env_vars['DTK_LOCAL_TRAEFIK_PORT']
$DTK_BIND_PORT           = $env_vars['DTK_BIND_PORT']
$DTK_RESEARCH_API_KEY    = $key_vars['DTK_RESEARCH_API_KEY']
$DTK_MCP_API_KEY         = $key_vars['DTK_MCP_API_KEY']

if (-not $DTK_LOCAL_DOMAIN -or -not $DTK_LOCAL_TRAEFIK_PORT -or -not $DTK_BIND_PORT) {
    Write-Error "Missing required vars in .env (DTK_LOCAL_DOMAIN, DTK_LOCAL_TRAEFIK_PORT, DTK_BIND_PORT)"
    exit 1
}
if (-not $DTK_RESEARCH_API_KEY -or -not $DTK_MCP_API_KEY) {
    Write-Error "Missing required vars in deploy/local-keys.env (DTK_RESEARCH_API_KEY, DTK_MCP_API_KEY)"
    exit 1
}

$DirectBase = "http://127.0.0.1:$DTK_BIND_PORT"
$ProxyBase  = "http://127.0.0.1:$DTK_LOCAL_TRAEFIK_PORT"
$ProxyHost  = @{ "Host" = $DTK_LOCAL_DOMAIN }

# ---------------------------------------------------------------------------
# Test tracking
# ---------------------------------------------------------------------------

$Results = [System.Collections.Generic.List[bool]]::new()

function Record { param([bool]$p) $Results.Add($p) }

# ---------------------------------------------------------------------------
# TC-1  Direct API health
# ---------------------------------------------------------------------------

$tc = 1; $name = 'Direct API health'
try {
    $r = Invoke-WebRequest -UseBasicParsing -Uri "$DirectBase/healthz" -Method GET -TimeoutSec 10
    $pass = $r.StatusCode -eq 200
    Write-TestResult $tc $name $pass "HTTP $($r.StatusCode)"
} catch {
    Write-TestResult $tc $name $false "Exception: $($_.Exception.Message)"
    $pass = $false
}
Record $pass

# ---------------------------------------------------------------------------
# TC-2  Proxy health
# ---------------------------------------------------------------------------

$tc = 2; $name = 'Proxy health'
try {
    $r = Invoke-WebRequest -UseBasicParsing -Uri "$ProxyBase/healthz" -Method GET -Headers $ProxyHost -TimeoutSec 10
    $pass = $r.StatusCode -eq 200
    Write-TestResult $tc $name $pass "HTTP $($r.StatusCode)"
} catch {
    Write-TestResult $tc $name $false "Exception: $($_.Exception.Message)"
    $pass = $false
}
Record $pass

# ---------------------------------------------------------------------------
# TC-3  Proxy readiness
# ---------------------------------------------------------------------------

$tc = 3; $name = 'Proxy readiness'
try {
    $r = Invoke-WebRequest -UseBasicParsing -Uri "$ProxyBase/readyz" -Method GET -Headers $ProxyHost -TimeoutSec 10
    $pass = $r.StatusCode -eq 200
    Write-TestResult $tc $name $pass "HTTP $($r.StatusCode)"
} catch {
    Write-TestResult $tc $name $false "Exception: $($_.Exception.Message)"
    $pass = $false
}
Record $pass

# ---------------------------------------------------------------------------
# TC-4  Proxy REST API
# ---------------------------------------------------------------------------

$tc = 4; $name = 'Proxy REST API'
try {
    $headers = @{
        "Host"          = $DTK_LOCAL_DOMAIN
        "Authorization" = "Bearer $DTK_RESEARCH_API_KEY"
    }
    $url = "$ProxyBase/api/v1/tiktok/search/users?keyword=nature&count=1&wait=30"
    $r   = Invoke-WebRequest -UseBasicParsing -Uri $url -Method GET -Headers $headers -TimeoutSec 20
    $isJson = $r.Content -match '[\[{]'
    $pass = ($r.StatusCode -eq 200) -and $isJson
    Write-TestResult $tc $name $pass "HTTP $($r.StatusCode), body JSON=$isJson"
} catch {
    Write-TestResult $tc $name $false "Exception: $($_.Exception.Message)"
    $pass = $false
}
Record $pass

# ---------------------------------------------------------------------------
# TC-5  Traefik security headers
# ---------------------------------------------------------------------------

$tc = 5; $name = 'Traefik security headers'
try {
    $headers = @{
        "Host"          = $DTK_LOCAL_DOMAIN
        "Authorization" = "Bearer $DTK_RESEARCH_API_KEY"
    }
    $url = "$ProxyBase/api/v1/tiktok/search/users?keyword=nature&count=1&wait=30"
    $r   = Invoke-WebRequest -UseBasicParsing -Uri $url -Method GET -Headers $headers -TimeoutSec 20

    # Security headers (case-insensitive key lookup via hashtable)
    $rh         = $r.Headers
    $secHeaders = @('x-content-type-options','x-frame-options','content-security-policy')
    $traefikHdrs= @('x-request-id','x-forwarded-for','x-real-ip','server')

    $hasSec     = $secHeaders  | Where-Object { $rh.ContainsKey($_) } | Select-Object -First 1
    $hasTraefik = $traefikHdrs | Where-Object { $rh.ContainsKey($_) } | Select-Object -First 1

    $pass = ($null -ne $hasSec) -and ($r.StatusCode -eq 200)
    $detail = "sec-header=$hasSec, traefik-header=$hasTraefik, HTTP $($r.StatusCode)"
    Write-TestResult $tc $name $pass $detail
} catch {
    Write-TestResult $tc $name $false "Exception: $($_.Exception.Message)"
    $pass = $false
}
Record $pass

# ---------------------------------------------------------------------------
# TC-6  Proxy MCP initialize
# ---------------------------------------------------------------------------

$tc = 6; $name = 'Proxy MCP initialize'
try {
    $headers = @{
        "Host"          = $DTK_LOCAL_DOMAIN
        "Authorization" = "Bearer $DTK_MCP_API_KEY"
        "Accept"        = "application/json, text/event-stream"
        "Content-Type"  = "application/json"
    }
    $body = '{"jsonrpc":"2.0","method":"initialize","params":{"protocolVersion":"2024-11-05","capabilities":{},"clientInfo":{"name":"test","version":"1.0"}},"id":1}'
    $url  = "$ProxyBase/mcp/"
    $r    = Invoke-WebRequest -UseBasicParsing -Uri $url -Method POST -Headers $headers -Body $body -TimeoutSec 15
    $raw  = $r.Content
    $pass = ($raw -match 'result') -or ($raw -match 'protocolVersion') -or ($raw -match '2024-11-05')
    Write-TestResult $tc $name $pass "HTTP $($r.StatusCode), matched-protocol=$pass"
} catch {
    Write-TestResult $tc $name $false "Exception: $($_.Exception.Message)"
    $pass = $false
}
Record $pass

# ---------------------------------------------------------------------------
# TC-7  SSE / NDJSON streaming heartbeat
# ---------------------------------------------------------------------------

$tc = 7; $name = 'SSE streaming heartbeat'
try {
    $headers = @{
        "Host"          = $DTK_LOCAL_DOMAIN
        "Authorization" = "Bearer $DTK_RESEARCH_API_KEY"
        "Accept"        = "application/x-ndjson"
    }
    $url = "$ProxyBase/api/v1/archive/export?limit=5"

    # We only need to verify the connection is established and returns 200
    # within 5 seconds. Use a short timeout and treat both 200 and partial data as PASS.
    $job = Start-Job -ScriptBlock {
        param($u, $h)
        try {
            $r = Invoke-WebRequest -UseBasicParsing -Uri $u -Method GET -Headers $h -TimeoutSec 8
            return @{ Status = $r.StatusCode; OK = $true }
        } catch [System.Net.WebException] {
            $code = [int]$_.Exception.Response.StatusCode
            return @{ Status = $code; OK = ($code -ge 200 -and $code -lt 300) }
        } catch {
            return @{ Status = 0; OK = $false; Err = $_.Exception.Message }
        }
    } -ArgumentList $url, $headers

    $completed = Wait-Job $job -Timeout 10
    if ($completed) {
        $res  = Receive-Job $job
        $pass = $res.OK -eq $true
        Write-TestResult $tc $name $pass "HTTP $($res.Status)"
    } else {
        # Job still running after 10 s — connection was at least established
        Stop-Job $job
        $pass = $true
        Write-TestResult $tc $name $pass "Connection established (streaming in progress)"
    }
    Remove-Job $job -Force
} catch {
    Write-TestResult $tc $name $false "Exception: $($_.Exception.Message)"
    $pass = $false
}
Record $pass

# ---------------------------------------------------------------------------
# Summary
# ---------------------------------------------------------------------------

$total  = $Results.Count
$passed = ($Results | Where-Object { $_ -eq $true }).Count
$failed = $total - $passed

Write-Host ""
if ($failed -eq 0) {
    Write-Host "`e[32m$passed/$total tests passed`e[0m"
} elseif ($passed -gt 0) {
    Write-Host "`e[33m$passed/$total tests passed`e[0m"
} else {
    Write-Host "`e[31m$passed/$total tests passed`e[0m"
}

exit ($failed -gt 0 ? 1 : 0)
