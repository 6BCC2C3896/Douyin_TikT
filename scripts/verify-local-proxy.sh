#!/usr/bin/env bash
# ==============================================================================
# Verification Suite for 'local-proxy' Environment
# Asserts: Direct loopback + Traefik reverse proxying via dtk.localhost:8080
# ==============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DTK_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
cd "${DTK_ROOT}"

echo "=========================================================="
echo " Running Verification Suite: [local-proxy]"
echo "=========================================================="

FAILED=0
pass() { echo "  [PASS] $1"; }
fail() { echo "  [FAIL] $1" >&2; FAILED=$((FAILED + 1)); }

if [[ -f "${DTK_ROOT}/.env" ]]; then
    # shellcheck disable=SC1090
    set -a; source "${DTK_ROOT}/.env"; set +a
fi

DIRECT_URL="http://127.0.0.1:${DTK_BIND_PORT:-8000}"
PROXY_URL="http://127.0.0.1:${DTK_LOCAL_TRAEFIK_PORT:-8088}"
LOCAL_DOMAIN="${DTK_LOCAL_DOMAIN:-dtk.localhost}"

echo "--- 1. Direct Diagnostic Loopback Ingress ---"
CODE=$(curl -s -o /dev/null -w "%{http_code}" --connect-timeout 4 "${DIRECT_URL}/readyz" || echo "000")
if [[ "${CODE}" == "200" ]]; then
    pass "Direct loopback GET /readyz returned HTTP 200"
else
    fail "Direct loopback GET /readyz returned HTTP ${CODE}"
fi

echo "--- 2. Proxied Traefik Ingress (dtk.localhost) ---"
PROXY_CODE=$(curl -s -o /dev/null -w "%{http_code}" -H "Host: ${LOCAL_DOMAIN}" --connect-timeout 5 "${PROXY_URL}/readyz" || echo "000")
if [[ "${PROXY_CODE}" == "200" ]]; then
    pass "Proxied GET /readyz via Traefik (Host: ${LOCAL_DOMAIN}) returned HTTP 200"
else
    fail "Proxied GET /readyz via Traefik returned HTTP ${PROXY_CODE} (expected 200)"
fi

echo "--- 3. Local Traefik Network Isolation ---"
API_CID=$(docker compose -p dtk ps -q api 2>/dev/null || true)
if [[ -n "${API_CID}" ]]; then
    NETS=$(docker inspect --format '{{range $k, $v := .NetworkSettings.Networks}}{{$k}} {{end}}' "${API_CID}")
    if echo "${NETS}" | grep -qw "dtk-proxy-local"; then
        pass "API container attached to 'dtk-proxy-local'"
    else
        fail "API container missing 'dtk-proxy-local' network"
    fi
fi

for svc in postgres redis browser-rpc downloader; do
    cid=$(docker compose -p dtk ps -q "${svc}" 2>/dev/null || true)
    if [[ -n "${cid}" ]]; then
        nets=$(docker inspect --format '{{range $k, $v := .NetworkSettings.Networks}}{{$k}} {{end}}' "${cid}")
        if echo "${nets}" | grep -qw "dtk-proxy-local"; then
            fail "CRITICAL ISOLATION FAILURE: Service '${svc}' attached to 'dtk-proxy-local'!"
        else
            pass "Service '${svc}' isolated from local proxy network"
        fi
    fi
done

echo "=========================================================="
if [[ ${FAILED} -eq 0 ]]; then
    echo " local-proxy Verification: ALL CHECKS PASSED"
    echo "=========================================================="
    exit 0
else
    echo " local-proxy Verification: ${FAILED} CHECKS FAILED"
    echo "=========================================================="
    exit 1
fi
