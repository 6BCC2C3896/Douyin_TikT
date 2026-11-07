#!/usr/bin/env bash
# ==============================================================================
# Production Verification Suite for DTK (3-Layer Diagnostics)
# ==============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DTK_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
cd "${DTK_ROOT}"

echo "=========================================================="
echo " Running Verification Suite: [production]"
echo "=========================================================="

FAILED=0
pass() { echo "  [PASS] $1"; }
fail() { echo "  [FAIL] $1" >&2; FAILED=$((FAILED + 1)); }
warn() { echo "  [WARN] $1" >&2; }

if [[ -f "${DTK_ROOT}/.env" ]]; then
    # shellcheck disable=SC1090
    set -a; source "${DTK_ROOT}/.env"; set +a
fi

DOMAIN="${DTK_DOMAIN:-dtk.attentioneconomy.io}"
PROXY_NET="${DTK_PROXY_NETWORK:-proxy}"

echo "--- Layer 1: Container State & Host Port Policy ---"
for svc in postgres redis api worker browser-rpc downloader; do
    cid=$(docker compose -p dtk ps -q "${svc}" 2>/dev/null || true)
    if [[ -z "${cid}" ]]; then
        fail "Required production service '${svc}' not running"
        continue
    fi
    health=$(docker inspect --format '{{if .State.Health}}{{.State.Health.Status}}{{else}}{{.State.Status}}{{end}}' "${cid}")
    if [[ "${health}" == "healthy" || "${health}" == "running" ]]; then
        pass "Service '${svc}' is ${health}"
    else
        fail "Service '${svc}' status: ${health}"
    fi

    # Assert host port policy: NO service in production may publish host ports
    ports=$(docker inspect --format '{{range $p, $conf := .NetworkSettings.Ports}}{{if $conf}}{{$p}} -> {{(index $conf 0).HostPort}} {{end}}{{end}}' "${cid}")
    if [[ -z "${ports// }" ]]; then
        pass "Service '${svc}' publishes NO host ports (strict Traefik ingress enforced)"
    else
        fail "SECURITY VIOLATION: Service '${svc}' illegally published host ports: ${ports}"
    fi
done

echo "--- Layer 2: In-Container Health Verification ---"
API_CID=$(docker compose -p dtk ps -q api 2>/dev/null || true)
if [[ -n "${API_CID}" ]]; then
    INTERNAL_HEALTH=$(docker exec "${API_CID}" python -c '
import urllib.request, sys
try:
    with urllib.request.urlopen("http://127.0.0.1:8000/readyz", timeout=3) as r:
        sys.exit(0 if r.status == 200 else 1)
except Exception:
    sys.exit(1)
' 2>/dev/null && echo "200" || echo "FAIL")

    if [[ "${INTERNAL_HEALTH}" == "200" ]]; then
        pass "Internal container /readyz probe returned HTTP 200"
    else
        fail "Internal container /readyz probe failed"
    fi
else
    fail "API container not available for internal probe"
fi

echo "--- Layer 3: Public Traefik Ingress (HTTPS) ---"
HTTPS_CODE=$(curl -s -o /dev/null -w "%{http_code}" --connect-timeout 8 "https://${DOMAIN}/readyz" || echo "000")
if [[ "${HTTPS_CODE}" == "200" ]]; then
    pass "Public HTTPS GET /readyz via Traefik returned HTTP 200"
else
    warn "Public HTTPS GET /readyz returned HTTP ${HTTPS_CODE} (May be unresolvable off the production VPS)"
fi

echo "--- Proxy Network Topology & Isolation ---"
if [[ -n "${API_CID}" ]]; then
    API_NETS=$(docker inspect --format '{{range $k, $v := .NetworkSettings.Networks}}{{$k}} {{end}}' "${API_CID}")
    if echo "${API_NETS}" | grep -qw "${PROXY_NET}"; then
        pass "API container successfully joined '${PROXY_NET}'"
    else
        fail "API container missing '${PROXY_NET}' network"
    fi
fi

for svc in postgres redis browser-rpc downloader; do
    cid=$(docker compose -p dtk ps -q "${svc}" 2>/dev/null || true)
    if [[ -n "${cid}" ]]; then
        nets=$(docker inspect --format '{{range $k, $v := .NetworkSettings.Networks}}{{$k}} {{end}}' "${cid}")
        if echo "${nets}" | grep -qw "${PROXY_NET}"; then
            fail "CRITICAL VIOLATION: Service '${svc}' joined '${PROXY_NET}'!"
        else
            pass "Service '${svc}' isolated from '${PROXY_NET}'"
        fi
    fi
done

echo "=========================================================="
if [[ ${FAILED} -eq 0 ]]; then
    echo " production Verification: ALL APPLICABLE CHECKS PASSED"
    echo "=========================================================="
    exit 0
else
    echo " production Verification: ${FAILED} CHECKS FAILED"
    echo "=========================================================="
    exit 1
fi
