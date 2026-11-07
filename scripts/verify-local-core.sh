#!/usr/bin/env bash
# ==============================================================================
# Verification Suite for 'local-core' Environment
# Asserts: postgres, redis, migrate, api, worker, TimescaleDB, authenticated Redis, HTTP /readyz
# ==============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DTK_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
cd "${DTK_ROOT}"

echo "=========================================================="
echo " Running Verification Suite: [local-core]"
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

echo "--- 1. Core Container Status Checks ---"
check_service() {
    local svc="$1"
    local cid
    cid=$(docker compose -p dtk ps -q "${svc}" 2>/dev/null || true)
    if [[ -z "${cid}" ]]; then
        fail "Core service '${svc}' container not found"
        return
    fi
    local health
    health=$(docker inspect --format '{{if .State.Health}}{{.State.Health.Status}}{{else}}{{.State.Status}}{{end}}' "${cid}")
    if [[ "${health}" == "healthy" || "${health}" == "running" ]]; then
        pass "Service '${svc}' is ${health}"
    elif [[ "${svc}" == "migrate" && "${health}" == "exited" ]]; then
        local code
        code=$(docker inspect --format '{{.State.ExitCode}}' "${cid}")
        if [[ "${code}" == "0" ]]; then
            pass "Service 'migrate' exited with code 0 (completed successfully)"
        else
            fail "Service 'migrate' exited with code ${code}"
        fi
    else
        fail "Service '${svc}' is in unexpected state: ${health}"
    fi
}

for svc in postgres redis api worker; do
    check_service "${svc}"
done

echo "--- 2. Database & TimescaleDB Verification ---"
PG_CID=$(docker compose -p dtk ps -q postgres 2>/dev/null || true)
if [[ -n "${PG_CID}" ]]; then
    TS_EXT=$(docker exec "${PG_CID}" psql -U dtk -d dtk -t -A -c "SELECT extname FROM pg_extension WHERE extname = 'timescaledb';" 2>/dev/null || echo "")
    if [[ "${TS_EXT}" == "timescaledb" ]]; then
        pass "TimescaleDB extension is active in database 'dtk'"
    else
        fail "TimescaleDB extension missing in database 'dtk'"
    fi

    MIG_TABLE=$(docker exec "${PG_CID}" psql -U dtk -d dtk -t -A -c "SELECT count(*) FROM alembic_version;" 2>/dev/null || echo "0")
    if [[ "${MIG_TABLE}" -ge 1 ]]; then
        pass "Alembic migrations table verified (${MIG_TABLE} revision records)"
    else
        fail "Alembic migration revision missing in database"
    fi
else
    fail "Postgres container not found"
fi

echo "--- 3. Redis Authentication Verification ---"
REDIS_CID=$(docker compose -p dtk ps -q redis 2>/dev/null || true)
if [[ -n "${REDIS_CID}" ]]; then
    PONG=$(docker exec "${REDIS_CID}" sh -c 'REDISCLI_AUTH="$REDIS_PASSWORD" redis-cli ping' 2>/dev/null || echo "")
    if [[ "${PONG}" == *"PONG"* ]]; then
        pass "Redis authenticated ping succeeded"
    else
        fail "Redis authenticated ping failed: ${PONG}"
    fi
else
    fail "Redis container not found"
fi

echo "--- 4. HTTP Endpoints Verification ---"
check_http() {
    local ep="$1"
    local expected="$2"
    local code
    code=$(curl -s -o /dev/null -w "%{http_code}" --connect-timeout 4 "${BASE_URL}${ep}" || echo "000")
    if [[ "${code}" == "${expected}" ]]; then
        pass "GET ${ep} returned HTTP ${code}"
    else
        fail "GET ${ep} returned HTTP ${code} (expected ${expected})"
    fi
}

check_http "/healthz" "200"
check_http "/readyz" "200"
check_http "/" "200"
check_http "/api/setup/status" "200"

echo "--- 5. Network & Host Port Isolation ---"
check_internal() {
    local net="$1"
    local internal
    internal=$(docker network inspect "dtk_${net}" --format '{{.Internal}}' 2>/dev/null || true)
    if [[ "${internal}" == "true" ]]; then
        pass "Network 'dtk_${net}' is internal"
    else
        fail "Network 'dtk_${net}' Internal status is '${internal}'"
    fi
}
check_internal "data"
check_internal "compute"

# Assert browser-rpc and downloader are NOT running in local-core
for svc in browser-rpc downloader; do
    cid=$(docker compose -p dtk ps -q "${svc}" 2>/dev/null || true)
    if [[ -z "${cid}" ]]; then
        pass "Optional service '${svc}' correctly absent in local-core"
    else
        fail "Service '${svc}' unexpectedly present in local-core environment"
    fi
done

echo "=========================================================="
if [[ ${FAILED} -eq 0 ]]; then
    echo " local-core Verification: ALL CHECKS PASSED"
    echo "=========================================================="
    exit 0
else
    echo " local-core Verification: ${FAILED} CHECKS FAILED"
    echo "=========================================================="
    exit 1
fi
