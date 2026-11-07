<#
.SYNOPSIS
    DTK Streamable-HTTP MCP Tool Surface Test Suite
.DESCRIPTION
    Validates MCP protocol initialization, tool listing, and live invocations
    over the streamable-HTTP transport (2024-11-05 spec).
#>
[CmdletBinding()]
param(
    [string]$Port = $env:DTK_BIND_PORT,
    [string]$ApiKey = $env:DTK_MCP_API_KEY
)

$ErrorActionPreference = "Stop"

$ScriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$DtkRoot = Split-Path -Parent $ScriptDir
Set-Location $DtkRoot

# Resolve Port
if (-not $Port) {
    if (Test-Path ".env") {
        $portLine = Get-Content ".env" | Where-Object { $_ -match '^\s*DTK_BIND_PORT\s*=\s*(.+)$' } | Select-Object -First 1
        if ($portLine -match '^\s*DTK_BIND_PORT\s*=\s*(.+)$') {
            $Port = $matches[1].Trim()
        }
    }
}
if (-not $Port) { $Port = "8008" }

# Resolve Key
if (-not $ApiKey) {
    $keysFile = Join-Path $DtkRoot "deploy/local-keys.env"
    if (Test-Path $keysFile) {
        foreach ($line in Get-Content $keysFile) {
            if ($line -match '^\s*DTK_MCP_API_KEY\s*=\s*(.+)$') {
                $ApiKey = $matches[1].Trim()
            }
        }
    }
}
if (-not $ApiKey) {
    Write-Error "ERROR: MCP API key not found in deploy/local-keys.env."
    exit 1
}

$BaseUrl = "http://127.0.0.1:$Port"
$Headers = @{
    "Authorization" = "Bearer $ApiKey"
    "Content-Type"  = "application/json"
    "Accept"        = "application/json, text/event-stream"
}

Write-Host "================================================================================" -ForegroundColor Cyan
Write-Host "              DTK MCP STREAMABLE-HTTP PROTOCOL TEST SUITE                       " -ForegroundColor Cyan
Write-Host "================================================================================" -ForegroundColor Cyan
Write-Host "Endpoint: $BaseUrl/mcp/"
Write-Host "Auth Key: $($ApiKey.Substring(0, [Math]::Min(12, $ApiKey.Length)))..."
Write-Host ""

$testsPassed = 0
$totalTests = 6

function Invoke-McpRpc([int]$id, [string]$method, [object]$params) {
    $bodyObj = [ordered]@{
        "jsonrpc" = "2.0"
        "id"      = $id
        "method"  = $method
        "params"  = $params
    }
    $bodyJson = $bodyObj | ConvertTo-Json -Depth 6
    $rawResp = Invoke-RestMethod -Uri "$BaseUrl/mcp/" -Method Post -Headers $Headers -Body $bodyJson

    # Strip SSE packaging if returned as event: message\ndata: {...}
    if ($rawResp -match '(?s)data:\s*(\{.*\})') {
        $jsonStr = $matches[1]
        return ($jsonStr | ConvertFrom-Json)
    } elseif ($rawResp -is [string]) {
        return ($rawResp | ConvertFrom-Json)
    }
    return $rawResp
}

# --- Test 1: MCP Initialize ---
Write-Host "[1/$totalTests] Testing MCP Handshake (method: initialize)..." -ForegroundColor Yellow
$initParams = @{
    protocolVersion = "2024-11-05"
    capabilities    = @{}
    clientInfo      = @{ name = "dtk-mcp-test"; version = "1.0" }
}
$initRes = Invoke-McpRpc 1 "initialize" $initParams
if ($initRes.result.serverInfo.name -eq "dtk") {
    Write-Host ("  Handshake Successful: Server={0}, Version={1}, Protocol={2}" -f $initRes.result.serverInfo.name, $initRes.result.serverInfo.version, $initRes.result.protocolVersion) -ForegroundColor Green
    $testsPassed++
} else {
    Write-Error "MCP initialize failed."
    exit 1
}

# --- Test 2: Tools List ---
Write-Host "`n[2/$totalTests] Testing MCP Tool Discovery (method: tools/list)..." -ForegroundColor Yellow
$listRes = Invoke-McpRpc 2 "tools/list" @{}
$tools = $listRes.result.tools
if ($tools -and $tools.Count -ge 7) {
    $toolNames = ($tools | ForEach-Object { $_.name }) -join ", "
    Write-Host ("  Discovered {0} tools: {1}" -f $tools.Count, $toolNames) -ForegroundColor Green
    $testsPassed++
} else {
    Write-Error "MCP tools/list returned insufficient tools."
    exit 1
}

# --- Test 3: Tool Call pool_status ---
Write-Host "`n[3/$totalTests] Calling Tool 'pool_status'..." -ForegroundColor Yellow
$callPool = Invoke-McpRpc 3 "tools/call" @{ name = "pool_status"; arguments = @{} }
$poolText = $callPool.result.content[0].text
if ($poolText -match '"status":\s*"ok"') {
    Write-Host "  pool_status succeeded and verified pool health." -ForegroundColor Green
    $testsPassed++
} else {
    Write-Error "Tool pool_status call failed: $poolText"
    exit 1
}

# --- Test 4: Tool Call parse_url ---
Write-Host "`n[4/$totalTests] Calling Tool 'parse_url' with TikTok Video URL..." -ForegroundColor Yellow
$callParse = Invoke-McpRpc 4 "tools/call" @{
    name      = "parse_url"
    arguments = @{ url = "https://www.tiktok.com/@naturetiv/video/7702180383441358132" }
}
$parseText = $callParse.result.content[0].text
if ($parseText -match '"status":\s*"ok"') {
    Write-Host "  parse_url succeeded: URL resolved and parsed." -ForegroundColor Green
    $testsPassed++
} else {
    Write-Error "Tool parse_url call failed: $parseText"
    exit 1
}

# --- Test 5: Tool Call get_video ---
Write-Host "`n[5/$totalTests] Calling Tool 'get_video'..." -ForegroundColor Yellow
$callVid = Invoke-McpRpc 5 "tools/call" @{
    name      = "get_video"
    arguments = @{ platform = "tiktok"; content_id = "7702180383441358132" }
}
$vidText = $callVid.result.content[0].text
if ($vidText -match '"status":\s*"ok"') {
    Write-Host "  get_video succeeded: Video details returned." -ForegroundColor Green
    $testsPassed++
} else {
    Write-Error "Tool get_video call failed: $vidText"
    exit 1
}

# --- Test 6: Tool Call get_user ---
Write-Host "`n[6/$totalTests] Calling Tool 'get_user'..." -ForegroundColor Yellow
$callUser = Invoke-McpRpc 6 "tools/call" @{
    name      = "get_user"
    arguments = @{ platform = "tiktok"; uid = "naturetiv" }
}
$userText = $callUser.result.content[0].text
if ($userText -match '"status":\s*"ok"') {
    Write-Host "  get_user succeeded: Author profile returned." -ForegroundColor Green
    $testsPassed++
} else {
    Write-Error "Tool get_user call failed: $userText"
    exit 1
}

Write-Host ""
Write-Host "================================================================================" -ForegroundColor Cyan
Write-Host "                ALL MCP TESTS PASSED ($testsPassed/$totalTests)                 " -ForegroundColor Green
Write-Host "================================================================================" -ForegroundColor Cyan
