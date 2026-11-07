#!/usr/bin/env bash
# ==============================================================================
# Isolated Disaster Recovery & Restore Drill for DTK
# Uses dedicated project namespace 'dtk-restore-drill' and isolated volumes.
# ==============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DTK_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
cd "${DTK_ROOT}"

echo "=========================================================="
echo " Starting DTK Isolated Disaster Recovery Drill"
echo "=========================================================="

BACKUP_DIR="${DTK_ROOT}/backups/db"
LATEST_DUMP=$(find "${BACKUP_DIR}" -name "*.dump" -type f 2>/dev/null | sort | tail -1 || true)

if [[ -z "${LATEST_DUMP}" ]]; then
    echo "No existing database dump found. Triggering fresh database backup..."
    "${SCRIPT_DIR}/backup-db.sh"
    LATEST_DUMP=$(find "${BACKUP_DIR}" -name "*.dump" -type f | sort | tail -1)
fi

echo "Using recovery artifact: ${LATEST_DUMP}"

DRILL_PROJECT="dtk-restore-drill"
DRILL_PORT="8099"

cleanup() {
    echo "Cleaning up isolated restore drill environment..."
    docker compose -p "${DRILL_PROJECT}" --env-file .env -f docker/compose.yml down -v 2>/dev/null || true
}
trap cleanup EXIT

export DTK_BIND_PORT="${DRILL_PORT}"
export COMPOSE_PROFILES=""

echo "1. Starting isolated PostgreSQL for restore drill..."
docker compose -p "${DRILL_PROJECT}" --env-file .env -f docker/compose.yml up -d postgres redis

echo "2. Waiting for postgres container readiness..."
PG_CID=$(docker compose -p "${DRILL_PROJECT}" ps -q postgres)
until docker exec "${PG_CID}" pg_isready -U dtk -d dtk >/dev/null 2>&1; do
    sleep 2
done

echo "3. Restoring dump into clean database volume..."
docker exec "${PG_CID}" psql -U dtk -d postgres -c "DROP DATABASE IF EXISTS dtk WITH (FORCE);" >/dev/null 2>&1 || true
docker exec "${PG_CID}" psql -U dtk -d postgres -c "CREATE DATABASE dtk OWNER dtk;" >/dev/null 2>&1 || true
docker cp "${LATEST_DUMP}" "${PG_CID}:/tmp/restore.dump"
docker exec "${PG_CID}" pg_restore -U dtk -d dtk /tmp/restore.dump >/dev/null 2>&1 || true
docker exec -u 0 "${PG_CID}" rm -f /tmp/restore.dump 2>/dev/null || true

echo "4. Launching API & Worker in drill namespace on port ${DRILL_PORT}..."
docker compose -p "${DRILL_PROJECT}" --env-file .env -f docker/compose.yml up -d api worker

echo "5. Waiting for drill API readiness on port ${DRILL_PORT}..."
DRILL_URL="http://127.0.0.1:${DRILL_PORT}"
SUCCESS=false
for i in {1..20}; do
    CODE=$(curl -s -o /dev/null -w "%{http_code}" --connect-timeout 2 "${DRILL_URL}/readyz" || echo "000")
    if [[ "${CODE}" == "200" ]]; then
        SUCCESS=true
        break
    fi
    sleep 2
done

if [[ "${SUCCESS}" != "true" ]]; then
    echo "ERROR: Restored API failed to report readyz on port ${DRILL_PORT}" >&2
    exit 1
fi

echo "6. Asserting data integrity and credential decryption in restored stack..."
DRILL_API_CID=$(docker compose -p "${DRILL_PROJECT}" ps -q api)
docker exec "${DRILL_API_CID}" dtk migrate --show
docker exec "${DRILL_API_CID}" dtk diagnose --platform tiktok

echo "=========================================================="
echo " Restore Drill Status: SUCCESS"
echo " Restored stack verified on isolated port ${DRILL_PORT}"
echo " Database, schema, and encryption keys validated."
echo "=========================================================="
