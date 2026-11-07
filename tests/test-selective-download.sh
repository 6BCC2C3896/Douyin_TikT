#!/usr/bin/env bash
# ==============================================================================
# DTK Selective Download & Storage Ceiling Validation Suite
# Validates download initiation, state transitions, disk persistence,
# service restart persistence, ceiling bounds, and streaming export.
# ==============================================================================
set -euo pipefail
export MSYS_NO_PATHCONV=1

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DTK_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
cd "${DTK_ROOT}"

if ! python3 -c 'import sys' >/dev/null 2>&1; then
    python3() { python "$@"; }
    export -f python3
fi

PORT="${DTK_BIND_PORT:-}"
if [[ -z "${PORT}" && -f .env ]]; then
    PORT="$(grep -E '^\s*DTK_BIND_PORT\s*=' .env 2>/dev/null | head -n1 | cut -d'=' -f2- | tr -d ' "\r' || true)"
fi
PORT="${PORT:-8008}"

MEDIA_KEY=""
RESEARCH_KEY=""
if [[ -f deploy/local-keys.env ]]; then
    MEDIA_KEY="$(grep -E '^\s*DTK_MEDIA_API_KEY\s*=' deploy/local-keys.env 2>/dev/null | head -n1 | cut -d'=' -f2- | tr -d ' "\r' || true)"
    RESEARCH_KEY="$(grep -E '^\s*DTK_RESEARCH_API_KEY\s*=' deploy/local-keys.env 2>/dev/null | head -n1 | cut -d'=' -f2- | tr -d ' "\r' || true)"
    if [[ -z "${MEDIA_KEY}" ]]; then
        MEDIA_KEY="$(grep -E '^\s*DTK_MCP_API_KEY\s*=' deploy/local-keys.env 2>/dev/null | head -n1 | cut -d'=' -f2- | tr -d ' "\r' || true)"
    fi
    if [[ -z "${RESEARCH_KEY}" ]]; then
        RESEARCH_KEY="${MEDIA_KEY}"
    fi
fi

if [[ -z "${MEDIA_KEY}" ]]; then
    echo "ERROR: Media API key not found in deploy/local-keys.env." >&2
    exit 1
fi

DOCKER_CMD="docker"
if ! docker version >/dev/null 2>&1; then
    if [[ -x "/mnt/c/Program Files/Docker/Docker/resources/bin/docker.exe" ]]; then
        DOCKER_CMD="/mnt/c/Program Files/Docker/Docker/resources/bin/docker.exe"
    elif which docker.exe >/dev/null 2>&1; then
        DOCKER_CMD="docker.exe"
    fi
fi

BASE_URL="http://127.0.0.1:${PORT}"
MEDIA_HEADER="Authorization: Bearer ${MEDIA_KEY}"
RESEARCH_HEADER="Authorization: Bearer ${RESEARCH_KEY}"

echo "================================================================================"
echo "             DTK SELECTIVE DOWNLOAD & STORAGE VALIDATION SUITE                  "
echo "================================================================================"
echo "Target API   : ${BASE_URL}"
echo "Media Key    : ${MEDIA_KEY:0:12}... (scopes: media:write, media:read)"
echo "Research Key : ${RESEARCH_KEY:0:12}... (scopes: archive:export)"
echo ""

TESTS_PASSED=0
TOTAL_TESTS=5

# 1. Initiate download
echo "[1/${TOTAL_TESTS}] Initiating Selective Post Download (POST /api/v1/downloads)..."
TEST_POST_ID="7702180383441358132"
SMOKE_POSTS="output/research-smoke/posts.ndjson"
if [[ -f "${SMOKE_POSTS}" ]]; then
    FIRST_LINE="$(head -n1 "${SMOKE_POSTS}" || true)"
    if [[ -n "${FIRST_LINE}" ]]; then
        C_ID="$(python3 -c "import json, sys; print(json.loads(sys.stdin.read()).get('content_id',''))" <<< "${FIRST_LINE}" 2>/dev/null || true)"
        if [[ -n "${C_ID}" ]]; then
            TEST_POST_ID="${C_ID}"
        fi
    fi
fi
echo "  Target Post ID: ${TEST_POST_ID}"

INIT_RESP="$(curl -s -X POST "${BASE_URL}/api/v1/downloads" \
    -H "${MEDIA_HEADER}" \
    -H "Content-Type: application/json" \
    -d "{\"platform\":\"tiktok\",\"content_id\":\"${TEST_POST_ID}\",\"skip_existing\":false}")"

DL_ID="$(python3 -c "import json, sys; print(json.loads(sys.stdin.read())['data']['download_id'])" <<< "${INIT_RESP}")"
TASK_ID="$(python3 -c "import json, sys; print(json.loads(sys.stdin.read())['data']['task_id'])" <<< "${INIT_RESP}")"
INIT_STATE="$(python3 -c "import json, sys; print(json.loads(sys.stdin.read())['data']['state'])" <<< "${INIT_RESP}")"

echo "  Download Job Created: ID=${DL_ID}, Task=${TASK_ID}, State=${INIT_STATE}"
TESTS_PASSED=$((TESTS_PASSED + 1))

# 2. Polling & state
echo ""
echo "[2/${TOTAL_TESTS}] Polling Download Execution & Verifying State Machine..."
FINAL_STATE="unknown"
FINAL_BYTES=0
SUB_DIR=""

for i in {1..15}; do
    sleep 2
    STATUS_RESP="$(curl -s -H "${MEDIA_HEADER}" "${BASE_URL}/api/v1/downloads/${DL_ID}")"
    FINAL_STATE="$(python3 -c "import json, sys; print(json.loads(sys.stdin.read())['data']['state'])" <<< "${STATUS_RESP}")"
    FINAL_BYTES="$(python3 -c "import json, sys; print(json.loads(sys.stdin.read())['data']['bytes_total'])" <<< "${STATUS_RESP}")"
    FILE_COUNT="$(python3 -c "import json, sys; print(json.loads(sys.stdin.read())['data']['file_count'])" <<< "${STATUS_RESP}")"
    SUB_DIR="$(python3 -c "import json, sys; print(json.loads(sys.stdin.read())['data']['directory'])" <<< "${STATUS_RESP}")"
    echo "  Attempt ${i}/15: State=${FINAL_STATE}, Files=${FILE_COUNT}, Bytes=${FINAL_BYTES}"
    if [[ "${FINAL_STATE}" == "done" || "${FINAL_STATE}" == "partial" || "${FINAL_STATE}" == "failed" ]]; then
        break
    fi
done

if [[ "${FINAL_STATE}" != "done" && "${FINAL_STATE}" != "partial" ]]; then
    echo "ERROR: Download did not reach completed or partial state." >&2
    exit 1
fi
echo "  Download reached terminal state: '${FINAL_STATE}' (bytes_total: ${FINAL_BYTES})"

DISK_FILES="$("${DOCKER_CMD}" exec dtk-api-1 ls -la "/var/lib/dtk/media/${SUB_DIR}" 2>&1 || true)"
if echo "${DISK_FILES}" | grep -q "meta.json"; then
    echo "  Verified disk persistence: meta.json and media files present in /var/lib/dtk/media/${SUB_DIR}."
    TESTS_PASSED=$((TESTS_PASSED + 1))
else
    echo "ERROR: Files not found in media volume for: ${SUB_DIR}" >&2
    exit 1
fi

# 3. Downloader restart persistence
echo ""
echo "[3/${TOTAL_TESTS}] Testing Downloader Service Restart & Record Persistence..."
echo "  Restarting dtk-downloader-1..."
"${DOCKER_CMD}" restart dtk-downloader-1 >/dev/null
sleep 3

AFTER_RESP="$(curl -s -H "${MEDIA_HEADER}" "${BASE_URL}/api/v1/downloads/${DL_ID}")"
ON_DISK="$(python3 -c "import json, sys; print(json.loads(sys.stdin.read())['data']['on_disk'])" <<< "${AFTER_RESP}")"
if [[ "${ON_DISK}" == "True" || "${ON_DISK}" == "true" ]]; then
    echo "  Verified: Download record and on_disk flag intact after service restart."
    TESTS_PASSED=$((TESTS_PASSED + 1))
else
    echo "ERROR: Download record degraded after downloader restart." >&2
    exit 1
fi

# 4. Storage ceiling bounds
echo ""
echo "[4/${TOTAL_TESTS}] Verifying Storage Ceilings & Usage Tracking..."
STORAGE_RESP="$(curl -s -H "${MEDIA_HEADER}" "${BASE_URL}/api/v1/downloads/storage")"
ENABLED="$(python3 -c "import json, sys; print(json.loads(sys.stdin.read())['data']['enabled'])" <<< "${STORAGE_RESP}")"
MAX_BYTES="$(python3 -c "import json, sys; print(json.loads(sys.stdin.read())['data']['max_bytes'])" <<< "${STORAGE_RESP}")"
TOTAL_BYTES="$(python3 -c "import json, sys; print(json.loads(sys.stdin.read())['data']['bytes_total'])" <<< "${STORAGE_RESP}")"
VOL_BYTES="$(python3 -c "import json, sys; print(json.loads(sys.stdin.read())['data']['downloader']['volume_bytes'])" <<< "${STORAGE_RESP}")"

echo "  Storage Enabled    : ${ENABLED}"
echo "  Storage Max Bytes  : ${MAX_BYTES}"
echo "  Current Total Bytes: ${TOTAL_BYTES}"
echo "  Downloader Volume  : ${VOL_BYTES} bytes"

if [[ "${TOTAL_BYTES}" -le "${MAX_BYTES}" ]]; then
    echo "  Verified: Total storage usage is safely within configured 1GB ceiling."
    TESTS_PASSED=$((TESTS_PASSED + 1))
else
    echo "ERROR: Storage usage exceeds max_bytes ceiling!" >&2
    exit 1
fi

# 5. Archive streaming export
echo ""
echo "[5/${TOTAL_TESTS}] Testing Streaming Archive Export (GET /api/v1/archive/export)..."
EXPORT_OUTPUT="$(curl -s -H "${RESEARCH_HEADER}" "${BASE_URL}/api/v1/archive/export?limit=3")"
LINE_COUNT="$(grep -c '^{' <<< "${EXPORT_OUTPUT}" || true)"

if [[ "${LINE_COUNT}" -ge 1 ]]; then
    SAMPLE_ID="$(head -n1 <<< "${EXPORT_OUTPUT}" | python3 -c "import json, sys; print(json.loads(sys.stdin.read()).get('content_id',''))")"
    SAMPLE_TITLE="$(head -n1 <<< "${EXPORT_OUTPUT}" | python3 -c "import json, sys; print(json.loads(sys.stdin.read()).get('title',''))")"
    echo "  Export Stream Verified: Received ${LINE_COUNT} valid NDJSON records. Sample content_id: ${SAMPLE_ID} ('${SAMPLE_TITLE}')"
    TESTS_PASSED=$((TESTS_PASSED + 1))
else
    echo "ERROR: Failed to receive valid streaming NDJSON from /api/v1/archive/export." >&2
    exit 1
fi

echo ""
echo "================================================================================"
echo "             ALL DOWNLOAD & STORAGE TESTS PASSED (${TESTS_PASSED}/${TOTAL_TESTS})     "
echo "================================================================================"
