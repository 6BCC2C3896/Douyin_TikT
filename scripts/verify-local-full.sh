#!/usr/bin/env bash
# ==============================================================================
# Verification Suite for 'local-full' Environment
# Asserts: Core stack + browser-rpc (/rpc/health = ok) + downloader + DTK diagnostics
# ==============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DTK_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
cd "${DTK_ROOT}"

echo "=========================================================="
echo " Running Verification Suite: [local-full]"
echo "=========================================================="

FAILED=0
pass() { echo "  [PASS] $1"; }
fail() { echo "  [FAIL] $1" >&2; FAILED=$((FAILED + 1)); }

if [[ -f "${DTK_ROOT}/.env" ]]; then
    # shellcheck disable=SC1090
    set -a; source "${DTK_ROOT}/.env"; set +a
fi

BIND_HOST="${DTK_BIND_HOST:-127.0.0.1}"
BIND_PORT="${DTK_BIND_PORT:-8000}"
BASE_URL="http://${BIND_HOST}:${BIND_PORT}"

echo "--- 1. Service Health Checks ---"
for svc in postgres redis api worker browser-rpc downloader; do
    cid=$(docker compose -p dtk ps -q "${svc}" 2>/dev/null || true)
    if [[ -z "${cid}" ]]; then
        fail "Required service '${svc}' container not found"
        continue
    fi
    health=$(docker inspect --format '{{if .State.Health}}{{.State.Health.Status}}{{else}}{{.State.Status}}{{end}}' "${cid}")
    if [[ "${health}" == "healthy" || "${health}" == "running" ]]; then
        pass "Service '${svc}' is ${health}"
    else
        fail "Service '${svc}' status is: ${health}"
    fi
done

echo "--- 2. HTTP Endpoints Verification ---"
check_http() {
    local ep="$1"
    local code
    code=$(curl -s -o /dev/null -w "%{http_code}" --connect-timeout 4 "${BASE_URL}${ep}" || echo "000")
    if [[ "${code}" == "200" ]]; then
        pass "GET ${ep} returned HTTP 200"
    else
        fail "GET ${ep} returned HTTP ${code}"
    fi
}
check_http "/healthz"
check_http "/readyz"

echo "--- 3. Browser RPC Health & CloakBrowser Pin ---"
API_CID=$(docker compose -p dtk ps -q api 2>/dev/null || true)
if [[ -n "${API_CID}" ]]; then
    RPC_RES=$(docker exec "${API_CID}" python -c '
import urllib.request, json, sys
try:
    with urllib.request.urlopen("http://browser-rpc:9000/rpc/health", timeout=5) as r:
        d = json.load(r)
        if d.get("status") == "ok":
            print("OK:" + str(d.get("backend", "cloak")))
        else:
            print("FAIL_STATUS:" + str(d.get("status")))
except Exception as e:
    print("FAIL_ERR:" + str(e))
' 2>/dev/null || echo "FAIL_EXEC")

    if [[ "${RPC_RES}" == "OK:"* ]]; then
        pass "Browser RPC reported status 'ok' (backend: ${RPC_RES#OK:})"
    else
        fail "Browser RPC probe failed: ${RPC_RES}"
    fi

    echo "--- 4. DTK Diagnostics (TikTok Platform) ---"
    if docker exec "${API_CID}" dtk diagnose --platform tiktok >/dev/null 2>&1; then
        pass "dtk diagnose --platform tiktok completed successfully"
    else
        fail "dtk diagnose reported failure"
    fi
else
    fail "API container not available for internal RPC verification"
fi

echo "--- 5. Host Port Isolation ---"
for svc in postgres redis browser-rpc downloader; do
    cid=$(docker compose -p dtk ps -q "${svc}" 2>/dev/null || true)
    if [[ -n "${cid}" ]]; then
        ports=$(docker inspect --format '{{range $p, $conf := .NetworkSettings.Ports}}{{if $conf}}{{$p}} -> {{(index $conf 0).HostPort}} {{end}}{{end}}' "${cid}")
        if [[ -z "${ports// }" ]]; then
            pass "Service '${svc}' has no published host ports"
        else
            fail "Service '${svc}' illegally published host ports: ${ports}"
        fi
    fi
done

echo "=========================================================="
if [[ ${FAILED} -eq 0 ]]; then
    echo " local-full Verification: ALL CHECKS PASSED"
    echo "=========================================================="
    exit 0
else
    echo " local-full Verification: ${FAILED} CHECKS FAILED"
    echo "=========================================================="
    exit 1
fi
