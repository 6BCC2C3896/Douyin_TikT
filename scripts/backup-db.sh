#!/usr/bin/env bash
# ==============================================================================
# Database & TimescaleDB Physical/Logical Dump with Metadata Manifest
# ==============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DTK_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
cd "${DTK_ROOT}"

# Load version env
VERSION_ENV="${DTK_ROOT}/deploy/version.env"
if [[ -f "${VERSION_ENV}" ]]; then
    # shellcheck disable=SC1090
    set -a; source "${VERSION_ENV}"; set +a
fi

BACKUP_DIR="${DTK_ROOT}/backups/db"
mkdir -p "${BACKUP_DIR}"

TIMESTAMP=$(date -u +"%Y%m%d_%H%M%SZ")
DUMP_FILE="${BACKUP_DIR}/dtk_db_${TIMESTAMP}.dump"
MANIFEST_FILE="${BACKUP_DIR}/dtk_db_${TIMESTAMP}.json"

PG_CID=$(docker compose -p dtk ps -q postgres 2>/dev/null || true)
if [[ -z "${PG_CID}" ]]; then
    echo "ERROR: PostgreSQL container is not running." >&2
    exit 1
fi

API_CID=$(docker compose -p dtk ps -q api 2>/dev/null || true)

echo "Executing PostgreSQL custom-format dump into ${DUMP_FILE}..."
docker exec "${PG_CID}" pg_dump -U dtk -d dtk -Fc > "${DUMP_FILE}"
chmod 600 "${DUMP_FILE}" 2>/dev/null || true

echo "Querying database metadata..."
PG_VERSION=$(docker exec "${PG_CID}" psql -U dtk -d dtk -t -A -c "SELECT version();" 2>/dev/null || echo "unknown")
TS_VERSION=$(docker exec "${PG_CID}" psql -U dtk -d dtk -t -A -c "SELECT extversion FROM pg_extension WHERE extname = 'timescaledb';" 2>/dev/null || echo "unknown")

MIG_REV="unknown"
if [[ -n "${API_CID}" ]]; then
    MIG_REV=$(docker exec "${API_CID}" dtk migrate --show 2>/dev/null | grep -oE '[a-f0-9]{12,}' | head -1 || echo "head")
fi

cat > "${MANIFEST_FILE}" <<EOF
{
  "timestamp": "${TIMESTAMP}",
  "dtk_release_tag": "${DTK_RELEASE_TAG:-unknown}",
  "dtk_release_commit": "${DTK_RELEASE_COMMIT:-unknown}",
  "dtk_image_tag": "${DTK_IMAGE_TAG:-unknown}",
  "migration_revision": "${MIG_REV}",
  "postgres_version": "${PG_VERSION}",
  "timescaledb_version": "${TS_VERSION}",
  "dump_file": "$(basename "${DUMP_FILE}")",
  "dump_size_bytes": $(wc -c < "${DUMP_FILE}" | tr -d ' ')
}
EOF
chmod 600 "${MANIFEST_FILE}" 2>/dev/null || true

echo "Database dump complete:"
echo "  Dump:     ${DUMP_FILE}"
echo "  Manifest: ${MANIFEST_FILE}"
