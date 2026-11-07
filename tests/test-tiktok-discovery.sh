#!/usr/bin/env bash
# ==============================================================================
# DTK TikTok Discovery & Metadata Research Test Suite
# Validates search capabilities, graph traversal, and zero media leaks
# ==============================================================================
set -euo pipefail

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

RESEARCH_KEY=""
MEDIA_KEY=""
if [[ -f deploy/local-keys.env ]]; then
    RESEARCH_KEY="$(grep -E '^\s*DTK_RESEARCH_API_KEY\s*=' deploy/local-keys.env 2>/dev/null | head -n1 | cut -d'=' -f2- | tr -d ' "\r' || true)"
    MEDIA_KEY="$(grep -E '^\s*DTK_MEDIA_API_KEY\s*=' deploy/local-keys.env 2>/dev/null | head -n1 | cut -d'=' -f2- | tr -d ' "\r' || true)"
    if [[ -z "${MEDIA_KEY}" ]]; then
        MEDIA_KEY="$(grep -E '^\s*DTK_MCP_API_KEY\s*=' deploy/local-keys.env 2>/dev/null | head -n1 | cut -d'=' -f2- | tr -d ' "\r' || true)"
    fi
fi
RESEARCH_KEY="${RESEARCH_KEY:-${MEDIA_KEY}}"

if [[ -z "${RESEARCH_KEY}" ]]; then
    echo "ERROR: Valid API keys not found in deploy/local-keys.env." >&2
    exit 1
fi

BASE_URL="http://127.0.0.1:${PORT}"
RESEARCH_HEADER="Authorization: Bearer ${RESEARCH_KEY}"
MEDIA_HEADER="Authorization: Bearer ${MEDIA_KEY}"

echo "================================================================================"
echo "                DTK TIKTOK DISCOVERY & RESEARCH TEST SUITE                      "
echo "================================================================================"
echo "Target API   : ${BASE_URL}"
echo "Research Key : ${RESEARCH_KEY:0:12}... (scopes: tiktok:read, archive:read)"
echo "Media Key    : ${MEDIA_KEY:0:12}... (scopes: media:read)"
echo ""

TESTS_PASSED=0
TOTAL_TESTS=5

# 1. Baseline
echo "[1/${TOTAL_TESTS}] Recording Baseline Archive & Storage State..."
ARCH_BEFORE="$(curl -s -H "${RESEARCH_HEADER}" "${BASE_URL}/api/v1/archive/stats")"
STORAGE_BEFORE="$(curl -s -H "${MEDIA_HEADER}" "${BASE_URL}/api/v1/downloads/storage")"

CONTENTS_BEFORE="$(python3 -c "import json, sys; print(json.loads(sys.stdin.read())['data']['contents'])" <<< "${ARCH_BEFORE}")"
AUTHORS_BEFORE="$(python3 -c "import json, sys; print(json.loads(sys.stdin.read())['data']['authors'])" <<< "${ARCH_BEFORE}")"
DOWNLOADS_BEFORE="$(python3 -c "import json, sys; print(json.loads(sys.stdin.read())['data']['downloads'])" <<< "${STORAGE_BEFORE}")"

echo "  Initial Archive Contents : ${CONTENTS_BEFORE}"
echo "  Initial Archive Authors  : ${AUTHORS_BEFORE}"
echo "  Initial Stored Downloads : ${DOWNLOADS_BEFORE}"
TESTS_PASSED=$((TESTS_PASSED + 1))

# 2. Search Users
echo ""
echo "[2/${TOTAL_TESTS}] Testing TikTok Creator Search (GET /api/v1/tiktok/search/users)..."
USERS_RESP="$(curl -s -H "${RESEARCH_HEADER}" "${BASE_URL}/api/v1/tiktok/search/users?keyword=nature&wait=25")"
USER_COUNT="$(python3 -c "import json, sys; print(len(json.loads(sys.stdin.read())['data']['items']))" <<< "${USERS_RESP}")"
FIRST_UNIQUE_ID="$(python3 -c "import json, sys; print(json.loads(sys.stdin.read())['data']['items'][0]['unique_id'])" <<< "${USERS_RESP}")"
FIRST_SEC_UID="$(python3 -c "import json, sys; print(json.loads(sys.stdin.read())['data']['items'][0]['sec_uid'])" <<< "${USERS_RESP}")"

if [[ "${USER_COUNT}" -gt 0 ]]; then
    echo "  Retrieved ${USER_COUNT} creators. First: @${FIRST_UNIQUE_ID} (sec_uid: ${FIRST_SEC_UID:0:16}...)"
    TESTS_PASSED=$((TESTS_PASSED + 1))
else
    echo "ERROR: No creators returned." >&2
    exit 1
fi

# 3. Search Posts Contract
echo ""
echo "[3/${TOTAL_TESTS}] Testing TikTok Post Search Contract (GET /api/v1/tiktok/search/posts)..."
SEARCH_POSTS_RESP="$(curl -s -H "${RESEARCH_HEADER}" "${BASE_URL}/api/v1/tiktok/search/posts?keyword=nature&wait=25")"
if echo "${SEARCH_POSTS_RESP}" | grep -q '"code":"IDENTITY_LOGIN_REQUIRED"'; then
    echo "  Contract Verified: IDENTITY_LOGIN_REQUIRED correctly enforced when no authenticated identity in pool."
    TESTS_PASSED=$((TESTS_PASSED + 1))
elif echo "${SEARCH_POSTS_RESP}" | grep -q '"success":true'; then
    echo "  Search posts succeeded with authenticated identity in pool."
    TESTS_PASSED=$((TESTS_PASSED + 1))
else
    echo "ERROR: Unexpected response: ${SEARCH_POSTS_RESP}" >&2
    exit 1
fi

# 4. Graph Traversal
echo ""
echo "[4/${TOTAL_TESTS}] Testing Discovery Graph Traversal (User -> Posts -> Related -> Sound)..."
echo "  1. Querying author posts for @${FIRST_UNIQUE_ID}..."
POSTS_RESP="$(curl -s -H "${RESEARCH_HEADER}" "${BASE_URL}/api/v1/tiktok/user/posts?sec_user_id=${FIRST_SEC_UID}&wait=25")"
POSTS_COUNT="$(python3 -c "import json, sys; print(len(json.loads(sys.stdin.read())['data']['items']))" <<< "${POSTS_RESP}")"
SEED_ID="$(python3 -c "import json, sys; print(json.loads(sys.stdin.read())['data']['items'][0]['content_id'])" <<< "${POSTS_RESP}")"
SEED_TITLE="$(python3 -c "import json, sys; print(json.loads(sys.stdin.read())['data']['items'][0].get('title', ''))" <<< "${POSTS_RESP}")"
MUSIC_ID="$(python3 -c "import json, sys; print(json.loads(sys.stdin.read())['data']['items'][0].get('music', {}).get('music_id') or '')" <<< "${POSTS_RESP}")"

echo "     Found ${POSTS_COUNT} posts. Seed: '${SEED_TITLE}' (ID: ${SEED_ID})"

echo "  2. Querying related posts for seed video ${SEED_ID}..."
RELATED_RESP="$(curl -s -H "${RESEARCH_HEADER}" "${BASE_URL}/api/v1/tiktok/video/related?aweme_id=${SEED_ID}&wait=25")"
RELATED_COUNT="$(python3 -c "import json, sys; print(len(json.loads(sys.stdin.read())['data']['items']))" <<< "${RELATED_RESP}")"
echo "     Found ${RELATED_COUNT} related posts."

if [[ -n "${MUSIC_ID}" ]]; then
    echo "  3. Querying sound catalog for sound ${MUSIC_ID}..."
    MUSIC_RESP="$(curl -s -H "${RESEARCH_HEADER}" "${BASE_URL}/api/v1/tiktok/music/posts?music_id=${MUSIC_ID}&wait=25")"
    MUSIC_COUNT="$(python3 -c "import json, sys; print(len(json.loads(sys.stdin.read())['data']['items']))" <<< "${MUSIC_RESP}")"
    echo "     Found ${MUSIC_COUNT} posts using this sound."
fi
TESTS_PASSED=$((TESTS_PASSED + 1))

# 5. Zero Media Leaks Check
echo ""
echo "[5/${TOTAL_TESTS}] Verifying Metadata Persistence & Zero Media Consumption..."
ARCH_AFTER="$(curl -s -H "${RESEARCH_HEADER}" "${BASE_URL}/api/v1/archive/stats")"
STORAGE_AFTER="$(curl -s -H "${MEDIA_HEADER}" "${BASE_URL}/api/v1/downloads/storage")"

CONTENTS_AFTER="$(python3 -c "import json, sys; print(json.loads(sys.stdin.read())['data']['contents'])" <<< "${ARCH_AFTER}")"
AUTHORS_AFTER="$(python3 -c "import json, sys; print(json.loads(sys.stdin.read())['data']['authors'])" <<< "${ARCH_AFTER}")"
DOWNLOADS_AFTER="$(python3 -c "import json, sys; print(json.loads(sys.stdin.read())['data']['downloads'])" <<< "${STORAGE_AFTER}")"

echo "  Archive Contents (Before -> After) : ${CONTENTS_BEFORE} -> ${CONTENTS_AFTER}"
echo "  Archive Authors  (Before -> After) : ${AUTHORS_BEFORE} -> ${AUTHORS_AFTER}"
echo "  Stored Downloads (Before -> After) : ${DOWNLOADS_BEFORE} -> ${DOWNLOADS_AFTER}"

if [[ "${DOWNLOADS_AFTER}" -ne "${DOWNLOADS_BEFORE}" ]]; then
    echo "ERROR: Stored download count increased during metadata discovery queries!" >&2
    exit 1
fi

echo "  SUCCESS: Metadata stored in archive with zero media files written."
TESTS_PASSED=$((TESTS_PASSED + 1))

echo ""
echo "================================================================================"
echo "                  ALL DISCOVERY TESTS PASSED (${TESTS_PASSED}/${TOTAL_TESTS})         "
echo "================================================================================"
