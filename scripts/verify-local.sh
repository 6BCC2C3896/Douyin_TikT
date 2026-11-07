#!/usr/bin/env bash
# ==============================================================================
# Local Verification Suite for DTK (Douyin_TikTok_Download_API)
# ==============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DTK_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
cd "${DTK_ROOT}"

echo "=========================================================="
echo " Running DTK Local Verification Suite"
echo "=========================================================="

FAILED=0
pass() { echo "  [PASS] $1"; }
fail() { echo "  [FAIL] $1" >&2; FAILED=$((FAILED + 1)); }

# Load .env if present
if [[ -f "${DTK_ROOT}/.env" ]]; then
    # shellcheck disable=SC1090
    set -a; source "${DTK_ROOT}/.env"; set +a
fi

BIND_HOST="${DTK_BIND_HOST:-127.0.0.1}"
BIND_PORT="${DTK_BIND_PORT:-8000}"
BASE_URL="http://${BIND_HOST}:${BIND_PORT}"

echo "--- 1. Container Health Checks ---"
check_health() {
    local svc="$1"
    local cid
    cid=$(docker compose -p dtk ps -q "${svc}" 2>/dev/null || true)
    if [[ -z "${cid}" ]]; then
        fail "Service '${svc}' has no running container"
        return
    fi
    local health
    health=$(docker inspect --format '{{if .State.Health}}{{.State.Health.Status}}{{else}}{{.State.Status}}{{end}}' "${cid}")
    if [[ "${health}" == "healthy" || "${health}" == "running" ]]; then
        pass "Container '${svc}' is ${health}"
    else
        fail "Container '${svc}' status is: ${health}"
    fi
}

for svc in postgres redis api worker browser-rpc downloader; do
    check_health "${svc}"
done

echo "--- 2. HTTP Endpoint Verification ---"
check_http() {
    local endpoint="$1"
    local url="${BASE_URL}${endpoint}"
    local code
    code=$(curl -s -o /dev/null -w "%{http_code}" --connect-timeout 5 "${url}" || echo "000")
    if [[ "${code}" == "200" ]]; then
        pass "GET ${endpoint} returned HTTP 200"
    else
        fail "GET ${endpoint} returned HTTP ${code} (expected 200)"
    fi
}

check_http "/healthz"
check_http "/readyz"

echo "--- 3. DTK CLI In-Container Verification ---"
API_CID=$(docker compose -p dtk ps -q api 2>/dev/null || true)
if [[ -n "${API_CID}" ]]; then
    if docker exec "${API_CID}" dtk --version >/dev/null 2>&1; then
        pass "dtk --version succeeded"
    else
        fail "dtk --version failed"
    fi

    if docker exec "${API_CID}" dtk migrate --show >/dev/null 2>&1; then
        pass "dtk migrate --show succeeded"
    else
        fail "dtk migrate --show failed"
    fi

    if docker exec "${API_CID}" dtk diagnose >/dev/null 2>&1; then
        pass "dtk diagnose succeeded"
    else
        fail "dtk diagnose reported warnings or failure"
    fi

    # Check Browser RPC health from API container
    echo "--- 4. Browser RPC Health Check ---"
    RPC_CHECK=$(docker exec "${API_CID}" python -c '
import urllib.request, json, sys
try:
    with urllib.request.urlopen("http://browser-rpc:9000/rpc/health", timeout=5) as r:
        data = json.load(r)
        if data.get("status") == "ok":
            print("OK")
            sys.exit(0)
        else:
            print("ERR_STATUS:" + str(data.get("status")))
            sys.exit(1)
except Exception as e:
    print("ERR_CONN:" + str(e))
    sys.exit(1)
' 2>/dev/null || echo "FAILED")

    if [[ "${RPC_CHECK}" == "OK" ]]; then
        pass "Browser RPC reported status 'ok' from inside API container"
    else
        fail "Browser RPC health check failed: ${RPC_CHECK}"
    fi
else
    fail "API container not found; skipping CLI & RPC checks"
fi

echo "--- 5. Network Isolation Assertions ---"
check_internal_net() {
    local net="$1"
    local internal
    internal=$(docker network inspect "dtk_${net}" --format '{{.Internal}}' 2>/dev/null || true)
    if [[ "${internal}" == "true" ]]; then
        pass "Network 'dtk_${net}' is strictly internal (Internal=true)"
    else
        fail "Network 'dtk_${net}' Internal status is '${internal}', expected true"
    fi
}

check_internal_net "data"
check_internal_net "compute"

check_no_published_ports() {
    local svc="$1"
    local cid
    cid=$(docker compose -p dtk ps -q "${svc}" 2>/dev/null || true)
    if [[ -n "${cid}" ]]; then
        local ports
        ports=$(docker inspect --format '{{range $p, $conf := .NetworkSettings.Ports}}{{if $conf}}{{$p}} -> {{(index $conf 0).HostPort}} {{end}}{{end}}' "${cid}")
        if [[ -z "${ports// }" ]]; then
            pass "Service '${svc}' has no published host ports"
        else
            fail "Service '${svc}' illegally published host ports: ${ports}"
        fi
    fi
}

for svc in postgres redis browser-rpc downloader; do
    check_no_published_ports "${svc}"
done

echo "=========================================================="
if [[ ${FAILED} -eq 0 ]]; then
    echo " Local Verification: ALL TESTS PASSED"
    echo "=========================================================="
    exit 0
else
    echo " Local Verification: ${FAILED} CHECKS FAILED"
    echo "=========================================================="
    exit 1
fi
