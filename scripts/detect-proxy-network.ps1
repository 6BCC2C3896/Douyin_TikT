<#
.SYNOPSIS
    Detect Docker proxy network topology and calculate trust parameters (PowerShell)
.PARAMETER NetworkName
    Name of the proxy network (defaults to 'proxy')
#>
[CmdletBinding()]
param(
    [string]$NetworkName = "proxy"
)

$ErrorActionPreference = "Stop"

if ($env:DTK_PROXY_NETWORK) {
    $NetworkName = $env:DTK_PROXY_NETWORK
}

Write-Host "==========================================================" -ForegroundColor Cyan
Write-Host " Docker Proxy Network Inspection: '$NetworkName'" -ForegroundColor Cyan
Write-Host "==========================================================" -ForegroundColor Cyan

try {
    $raw = docker network inspect $NetworkName 2>$null
    if ($LASTEXITCODE -ne 0) {
        Write-Error "ERROR: Docker network '$NetworkName' does not exist."
        exit 1
    }
    $netJson = ($raw | ConvertFrom-Json)[0]
} catch {
    Write-Error "Failed to inspect network '$NetworkName': $_"
    exit 1
}

$subnet = $netJson.IPAM.Config[0].Subnet
$gateway = $netJson.IPAM.Config[0].Gateway

Write-Host "Network Name:       $NetworkName"
Write-Host "Subnet CIDR:        $subnet"
Write-Host "Gateway:            $gateway"
Write-Host ""

$traefikId = docker ps -q -f "name=traefik" | Select-Object -First 1
if ($traefikId) {
    $traefikRaw = docker inspect $traefikId | ConvertFrom-Json
    $traefikIp = $traefikRaw[0].NetworkSettings.Networks.$NetworkName.IPAddress
    Write-Host "Traefik Container:  $traefikId"
    Write-Host "Traefik Proxy IP:   $traefikIp"
} else {
    Write-Host "Traefik Container:  (not running)"
}

Write-Host ""
Write-Host "Attached Containers:"
if ($netJson.Containers) {
    foreach ($prop in $netJson.Containers.PSObject.Properties) {
        $c = $prop.Value
        Write-Host "  - $($c.Name) ($($c.IPv4Address))"
    }
} else {
    Write-Host "  (none)"
}

Write-Host ""
Write-Host "==========================================================" -ForegroundColor Cyan
Write-Host " RECOMMENDED CONFIGURATION:" -ForegroundColor Cyan
Write-Host "==========================================================" -ForegroundColor Cyan
Write-Host "In .env, set DTK_FORWARDED_ALLOW_IPS to the proxy subnet:"
Write-Host ""
Write-Host "    DTK_FORWARDED_ALLOW_IPS=$subnet" -ForegroundColor Green
Write-Host ""
Write-Host "Security Notes:"
Write-Host "1. Setting this to the proxy subnet trusts X-Forwarded-For headers from Traefik."
Write-Host "2. Shared-network trust boundary: Any container sharing '$NetworkName' can connect"
Write-Host "   directly to api:8000. If other untrusted containers share this network, consider"
Write-Host "   isolating DTK on a dedicated 'dtk-proxy' network with Traefik."
Write-Host "3. NEVER set DTK_FORWARDED_ALLOW_IPS=*."
Write-Host "==========================================================" -ForegroundColor Cyan
