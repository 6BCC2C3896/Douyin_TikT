#!/usr/bin/env bash
# ==============================================================================
# DTK Feature Readiness and Capability Status Reporter
# Queries DTK system, capabilities, identity pool, storage, and MCP endpoints
# ==============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DTK_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
cd "${DTK_ROOT}"

# Detect usable python interpreter (fallback to python on Windows Git Bash)
if ! python3 -c 'import sys' >/dev/null 2>&1; then
    python3() { python "$@"; }
    export -f python3
fi

PORT="${DTK_BIND_PORT:-}"
if [[ -z "${PORT}" && -f .env ]]; then
    PORT="$(grep -E '^\s*DTK_BIND_PORT\s*=' .env 2>/dev/null | head -n1 | cut -d'=' -f2- | tr -d ' "\r' || true)"
fi
PORT="${PORT:-8008}"

API_KEY="${DTK_MCP_API_KEY:-}"
if [[ -z "${API_KEY}" && -f deploy/local-keys.env ]]; then
    API_KEY="$(grep -E '^\s*DTK_MCP_API_KEY\s*=' deploy/local-keys.env 2>/dev/null | head -n1 | cut -d'=' -f2- | tr -d ' "\r' || true)"
fi

BASE_URL="http://127.0.0.1:${PORT}"
AUTH_HEADER=""
if [[ -n "${API_KEY}" ]]; then
    AUTH_HEADER="Authorization: Bearer ${API_KEY}"
fi

echo "================================================================================"
echo "                 DTK FEATURE READINESS & CAPABILITY REPORT                      "
echo "================================================================================"
echo "Endpoint: ${BASE_URL}"
if [[ -n "${API_KEY}" ]]; then
    echo "Auth Key: ${API_KEY:0:12}..."
else
    echo "Auth Key: NONE (unauthenticated)"
fi
echo ""

# 1. Core Infrastructure
echo "[1/6] Querying Core Infrastructure..."
READY_STATUS="$(curl -s -m 5 "${BASE_URL}/readyz" 2>/dev/null || echo '{"status":"down"}')"
SYS_STATUS=""
if [[ -n "${AUTH_HEADER}" ]]; then
    SYS_STATUS="$(curl -s -m 5 -H "${AUTH_HEADER}" "${BASE_URL}/api/v1/system/status" 2>/dev/null || true)"
fi

CORE_API="DOWN"
if echo "${READY_STATUS}" | grep -q '"status":"ok"'; then
    CORE_API="HEALTHY"
fi

PG_STATUS="DOWN"
if echo "${SYS_STATUS}" | grep -q '"postgres":{"ok":true'; then
    PG_LATENCY="$(echo "${SYS_STATUS}" | grep -o '"postgres":{[^}]*' | grep -o '"latency_ms":[0-9]*' | cut -d':' -f2 || echo '?')"
    PG_STATUS="HEALTHY (${PG_LATENCY}ms)"
fi

REDIS_STATUS="DOWN"
if echo "${SYS_STATUS}" | grep -q '"redis":{"ok":true'; then
    REDIS_LATENCY="$(echo "${SYS_STATUS}" | grep -o '"redis":{[^}]*' | grep -o '"latency_ms":[0-9]*' | cut -d':' -f2 || echo '?')"
    REDIS_STATUS="HEALTHY (${REDIS_LATENCY}ms)"
fi

WORKER_STATUS="UNKNOWN"
if docker ps --filter "name=dtk-worker" --format "{{.Status}}" 2>/dev/null | grep -q "Up"; then
    WORKER_STATUS="RUNNING"
fi

BROWSER_STATUS="DISABLED/DOWN"
if echo "${SYS_STATUS}" | grep -q '"browser_rpc":{"configured":true,"ok":true'; then
    CHROMIUM="$(echo "${SYS_STATUS}" | grep -o '"chromium_major":[0-9]*' | cut -d':' -f2 || echo '?')"
    WARM="$(echo "${SYS_STATUS}" | grep -o '"warm_contexts":[0-9]*' | cut -d':' -f2 || echo '?')"
    BROWSER_STATUS="HEALTHY (Chromium ${CHROMIUM}, ${WARM} warm)"
fi

DOWNLOADER_STATUS="DISABLED/DOWN"
if echo "${SYS_STATUS}" | grep -q '"downloader":{"configured":true,"ok":true'; then
    DL_LATENCY="$(echo "${SYS_STATUS}" | grep -o '"downloader":{[^}]*' | grep -o '"latency_ms":[0-9]*' | cut -d':' -f2 || echo '?')"
    DOWNLOADER_STATUS="HEALTHY (${DL_LATENCY}ms)"
fi

printf "  %-15s : %s\n" "core_api" "${CORE_API}"
printf "  %-15s : %s\n" "postgres" "${PG_STATUS}"
printf "  %-15s : %s\n" "redis" "${REDIS_STATUS}"
printf "  %-15s : %s\n" "worker" "${WORKER_STATUS}"
printf "  %-15s : %s\n" "browser_rpc" "${BROWSER_STATUS}"
printf "  %-15s : %s\n" "downloader" "${DOWNLOADER_STATUS}"

# 2. Identity Pool
echo ""
echo "[2/6] Querying Identity Pool..."
IDENTITIES_JSON=""
if [[ -n "${AUTH_HEADER}" ]]; then
    IDENTITIES_JSON="$(curl -s -m 5 -H "${AUTH_HEADER}" "${BASE_URL}/api/v1/admin/identities" 2>/dev/null || true)"
fi

if [[ -n "${IDENTITIES_JSON}" ]] && echo "${IDENTITIES_JSON}" | grep -q '"success":true'; then
    TT_GUEST="$(python3 -c "import json, sys; data=json.loads(sys.stdin.read())['data']; print(len([x for x in data if x.get('platform')=='tiktok' and not x.get('authenticated')]))" <<< "${IDENTITIES_JSON}" 2>/dev/null || echo 0)"
    TT_AUTH="$(python3 -c "import json, sys; data=json.loads(sys.stdin.read())['data']; print(len([x for x in data if x.get('platform')=='tiktok' and x.get('authenticated')]))" <<< "${IDENTITIES_JSON}" 2>/dev/null || echo 0)"
    TOTAL_POOL="$(python3 -c "import json, sys; data=json.loads(sys.stdin.read())['data']; print(len(data))" <<< "${IDENTITIES_JSON}" 2>/dev/null || echo 0)"
    STATES="$(python3 -c "import json, sys, collections; data=json.loads(sys.stdin.read())['data']; c=collections.Counter(x.get('state') for x in data if x.get('platform')=='tiktok'); print(', '.join(f'{k}: {v}' for k,v in c.items()))" <<< "${IDENTITIES_JSON}" 2>/dev/null || echo 'none')"
else
    TT_GUEST="N/A (unauthorized)"
    TT_AUTH="N/A (unauthorized)"
    TOTAL_POOL="N/A"
    STATES="none"
fi

printf "  %-30s : %s\n" "TikTok Guest Identities" "${TT_GUEST}"
printf "  %-30s : %s\n" "TikTok Logged-in Identities" "${TT_AUTH}"
printf "  %-30s : %s\n" "Identity States" "${STATES}"
printf "  %-30s : %s\n" "Total Pool Size (All Platforms)" "${TOTAL_POOL}"

# 3. TikTok Capabilities
echo ""
echo "[3/6] Querying Platform Capabilities..."
CAPS_JSON=""
if [[ -n "${AUTH_HEADER}" ]]; then
    CAPS_JSON="$(curl -s -m 5 -H "${AUTH_HEADER}" "${BASE_URL}/api/v1/system/capabilities" 2>/dev/null || true)"
fi

for cap in "search_posts" "search_authors" "hashtag_posts" "music_posts" "related_posts" "author_posts"; do
    if [[ -n "${CAPS_JSON}" ]]; then
        CAP_LINE="$(python3 -c "import json, sys; data=json.loads(sys.stdin.read())['data'].get('tiktok', []); match=[x for x in data if x.get('operation')=='${cap}']; print(f\"login: {match[0].get('login')}, paging_login: {match[0].get('paging_login') or 'none'}\" if match else 'UNAVAILABLE')" <<< "${CAPS_JSON}" 2>/dev/null || echo 'N/A')"
    else
        CAP_LINE="N/A"
    fi
    printf "  %-20s : %s\n" "${cap}" "${CAP_LINE}"
done

# 4. Media Storage & Ceilings
echo ""
echo "[4/6] Querying Media Storage & Ceilings..."
STORAGE_JSON=""
if [[ -n "${AUTH_HEADER}" ]]; then
    STORAGE_JSON="$(curl -s -m 5 -H "${AUTH_HEADER}" "${BASE_URL}/api/v1/downloads/storage" 2>/dev/null || true)"
fi

MEDIA_ENABLED="N/A"
MEDIA_MAX="N/A"
MEDIA_FILE_MAX="N/A"
DISK_USAGE_MEDIA="N/A"
DISK_USAGE_DB="N/A"
DOWNLOADS_COUNT="N/A"

if [[ -n "${STORAGE_JSON}" ]] && echo "${STORAGE_JSON}" | grep -q '"success":true'; then
    MEDIA_ENABLED="$(python3 -c "import json, sys; d=json.loads(sys.stdin.read())['data']; print(d.get('enabled'))" <<< "${STORAGE_JSON}" 2>/dev/null || echo 'N/A')"
    MEDIA_MAX="$(python3 -c "import json, sys; d=json.loads(sys.stdin.read())['data']; b=d.get('max_bytes',0); print(f\"{b} ({round(b/1048576, 1)} MB)\")" <<< "${STORAGE_JSON}" 2>/dev/null || echo 'N/A')"
    MEDIA_FILE_MAX="$(python3 -c "import json, sys; d=json.loads(sys.stdin.read())['data']; b=d.get('max_file_bytes',0); print(f\"{b} ({round(b/1048576, 1)} MB)\")" <<< "${STORAGE_JSON}" 2>/dev/null || echo 'N/A')"
    DISK_USAGE_MEDIA="$(python3 -c "import json, sys; d=json.loads(sys.stdin.read())['data']; b=d.get('bytes_total',0); print(f\"{b} bytes ({round(b/1024, 2)} KB)\")" <<< "${STORAGE_JSON}" 2>/dev/null || echo 'N/A')"
    DOWNLOADS_COUNT="$(python3 -c "import json, sys; d=json.loads(sys.stdin.read())['data']; print(d.get('downloads'))" <<< "${STORAGE_JSON}" 2>/dev/null || echo 'N/A')"
fi

if [[ -n "${SYS_STATUS}" ]] && echo "${SYS_STATUS}" | grep -q '"success":true'; then
    DISK_USAGE_DB="$(python3 -c "import json, sys; d=json.loads(sys.stdin.read())['data']['storage']; b=d.get('db_size_bytes',0); print(f\"{b} bytes ({round(b/1048576, 2)} MB)\")" <<< "${SYS_STATUS}" 2>/dev/null || echo 'N/A')"
fi

printf "  %-22s : %s\n" "media.enabled" "${MEDIA_ENABLED}"
printf "  %-22s : %s\n" "media.max_bytes" "${MEDIA_MAX}"
printf "  %-22s : %s\n" "media.max_file_bytes" "${MEDIA_FILE_MAX}"
printf "  %-22s : %s\n" "Disk Usage (Media)" "${DISK_USAGE_MEDIA}"
printf "  %-22s : %s\n" "Disk Usage (DB)" "${DISK_USAGE_DB}"

# 5. API Key & MCP Surface
echo ""
echo "[5/6] Probing API Key & MCP Surface..."
API_KEY_AVAIL="NO"
if [[ -n "${API_KEY}" ]]; then
    API_KEY_AVAIL="YES"
    # List registered API keys with name, prefix, scopes, status only
    KEYS_JSON="$(curl -s -m 5 -H "X-API-Key: ${API_KEY}" "${BASE_URL}/api/v1/admin/api-keys" 2>/dev/null || true)"
    if echo "${KEYS_JSON}" | grep -q '"success":true'; then
        echo "  Registered API Keys:"
        python3 -c "
import json, sys
data = json.loads(sys.stdin.read())
for k in data.get('data', []):
    sc = ', '.join(k.get('scopes') or []) or 'none'
    print(f\"    - {k.get('name',''):<20} (prefix: {k.get('prefix',''):>12}) [{sc}] status: {k.get('status','')}\")
" <<< "${KEYS_JSON}" 2>/dev/null || true
    fi
fi

MCP_AVAIL="UNAVAILABLE"
if [[ -n "${API_KEY}" ]]; then
    MCP_PROBE="$(curl -s -m 5 -X POST "${BASE_URL}/mcp/" \
        -H "${AUTH_HEADER}" \
        -H "Content-Type: application/json" \
        -H "Accept: application/json, text/event-stream" \
        -d '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2024-11-05","capabilities":{},"clientInfo":{"name":"probe","version":"1.0"}}}' 2>/dev/null || true)"
    if echo "${MCP_PROBE}" | grep -q '"serverInfo":{"name":"dtk"'; then
        MCP_AVAIL="AVAILABLE (2024-11-05 spec)"
    fi
fi

printf "  %-22s : %s\n" "API Key Available" "${API_KEY_AVAIL}"
printf "  %-22s : %s\n" "MCP Streamable-HTTP" "${MCP_AVAIL}"

# 6. Archive & Downloads Data
echo ""
echo "[6/6] Querying Archive & Downloads Data..."
ARCH_CONTENTS="N/A"
ARCH_AUTHORS="N/A"
if [[ -n "${AUTH_HEADER}" ]]; then
    ARCH_JSON="$(curl -s -m 5 -H "${AUTH_HEADER}" "${BASE_URL}/api/v1/archive/stats" 2>/dev/null || true)"
    if [[ -n "${ARCH_JSON}" ]] && echo "${ARCH_JSON}" | grep -q '"success":true'; then
        ARCH_CONTENTS="$(python3 -c "import json, sys; d=json.loads(sys.stdin.read())['data']; print(d.get('contents'))" <<< "${ARCH_JSON}" 2>/dev/null || echo 'N/A')"
        ARCH_AUTHORS="$(python3 -c "import json, sys; d=json.loads(sys.stdin.read())['data']; print(d.get('authors'))" <<< "${ARCH_JSON}" 2>/dev/null || echo 'N/A')"
    fi
fi

printf "  %-22s : %s\n" "Archive Contents" "${ARCH_CONTENTS}"
printf "  %-22s : %s\n" "Archive Authors" "${ARCH_AUTHORS}"
printf "  %-22s : %s\n" "Stored Downloads" "${DOWNLOADS_COUNT}"

echo ""
echo "================================================================================"
