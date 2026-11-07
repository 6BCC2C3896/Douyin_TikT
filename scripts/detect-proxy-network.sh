#!/usr/bin/env bash
# ==============================================================================
# Helper to detect Docker proxy network topology and calculate trust parameters
# Usage: ./scripts/detect-proxy-network.sh [network_name]
# ==============================================================================
set -euo pipefail

NETWORK_NAME="${1:-${DTK_PROXY_NETWORK:-proxy}}"

echo "=========================================================="
echo " Docker Proxy Network Inspection: '${NETWORK_NAME}'"
echo "=========================================================="

if ! docker network inspect "${NETWORK_NAME}" >/dev/null 2>&1; then
    echo "ERROR: Docker network '${NETWORK_NAME}' does not exist." >&2
    exit 1
fi

SUBNET=$(docker network inspect "${NETWORK_NAME}" --format '{{range .IPAM.Config}}{{.Subnet}}{{end}}')
GATEWAY=$(docker network inspect "${NETWORK_NAME}" --format '{{range .IPAM.Config}}{{.Gateway}}{{end}}')

echo "Network Name:       ${NETWORK_NAME}"
echo "Subnet CIDR:        ${SUBNET:-unknown}"
echo "Gateway:            ${GATEWAY:-unknown}"
echo ""

TRAEFIK_CID=$(docker ps -q -f "name=traefik" | head -1)
if [[ -n "${TRAEFIK_CID}" ]]; then
    TRAEFIK_IP=$(docker inspect --format "{{with index .NetworkSettings.Networks \"${NETWORK_NAME}\"}}{{.IPAddress}}{{end}}" "${TRAEFIK_CID}" 2>/dev/null || true)
    echo "Traefik Container:  ${TRAEFIK_CID}"
    echo "Traefik Proxy IP:   ${TRAEFIK_IP:-not attached}"
else
    echo "Traefik Container:  (not running)"
fi

echo ""
echo "Attached Containers:"
docker network inspect "${NETWORK_NAME}" --format '{{range $id, $c := .Containers}}  - {{$c.Name}} ({{$c.IPv4Address}})
{{end}}'

echo "=========================================================="
echo " RECOMMENDED CONFIGURATION:"
echo "=========================================================="
echo "In .env, set DTK_FORWARDED_ALLOW_IPS to the proxy subnet:"
echo ""
echo "    DTK_FORWARDED_ALLOW_IPS=${SUBNET}"
echo ""
echo "Security Notes:"
echo "1. Setting this to the proxy subnet trusts X-Forwarded-For headers from Traefik."
echo "2. Shared-network trust boundary: Any container sharing '${NETWORK_NAME}' can connect"
echo "   directly to api:8000. If other untrusted containers share this network, consider"
echo "   isolating DTK on a dedicated 'dtk-proxy' network with Traefik."
echo "3. NEVER set DTK_FORWARDED_ALLOW_IPS=*."
echo "=========================================================="
