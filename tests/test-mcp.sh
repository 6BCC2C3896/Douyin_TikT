#!/usr/bin/env bash
# ==============================================================================
# DTK Streamable-HTTP MCP Protocol Test Suite
# Validates initialization, tool listing, and live invocations over MCP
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

API_KEY="${DTK_MCP_API_KEY:-}"
if [[ -z "${API_KEY}" && -f deploy/local-keys.env ]]; then
    API_KEY="$(grep -E '^\s*DTK_MCP_API_KEY\s*=' deploy/local-keys.env 2>/dev/null | head -n1 | cut -d'=' -f2- | tr -d ' "\r' || true)"
fi

if [[ -z "${API_KEY}" ]]; then
    echo "ERROR: MCP API key not found in deploy/local-keys.env." >&2
    exit 1
fi

BASE_URL="http://127.0.0.1:${PORT}"

echo "================================================================================"
echo "              DTK MCP STREAMABLE-HTTP PROTOCOL TEST SUITE                       "
echo "================================================================================"
echo "Endpoint: ${BASE_URL}/mcp/"
echo "Auth Key: ${API_KEY:0:12}..."
echo ""

TESTS_PASSED=0
TOTAL_TESTS=6

call_mcp() {
    local payload="$1"
    curl -s -X POST "${BASE_URL}/mcp/" \
        -H "Authorization: Bearer ${API_KEY}" \
        -H "Content-Type: application/json" \
        -H "Accept: application/json, text/event-stream" \
        -d "${payload}"
}

# 1. Initialize
echo "[1/${TOTAL_TESTS}] Testing MCP Handshake (method: initialize)..."
INIT_RESP="$(call_mcp '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2024-11-05","capabilities":{},"clientInfo":{"name":"test-client","version":"1.0"}}}')"
if echo "${INIT_RESP}" | grep -q '"name":"dtk"'; then
    echo "  Handshake Successful: Server=dtk, Protocol=2024-11-05"
    TESTS_PASSED=$((TESTS_PASSED + 1))
else
    echo "ERROR: Initialize failed: ${INIT_RESP}" >&2
    exit 1
fi

# 2. Tools list
echo ""
echo "[2/${TOTAL_TESTS}] Testing MCP Tool Discovery (method: tools/list)..."
LIST_RESP="$(call_mcp '{"jsonrpc":"2.0","id":2,"method":"tools/list","params":{}}')"
TOOLS_COUNT="$(python3 -c "
import json, sys
raw = sys.stdin.read()
data_idx = raw.find('data: ')
if data_idx != -1: raw = raw[data_idx+6:].strip()
d = json.loads(raw)
tools = d['result']['tools']
print(len(tools))
" <<< "${LIST_RESP}")"

if [[ "${TOOLS_COUNT}" -ge 7 ]]; then
    echo "  Discovered ${TOOLS_COUNT} tools via MCP."
    TESTS_PASSED=$((TESTS_PASSED + 1))
else
    echo "ERROR: Insufficient tools discovered." >&2
    exit 1
fi

# 3. pool_status
echo ""
echo "[3/${TOTAL_TESTS}] Calling Tool 'pool_status'..."
POOL_RESP="$(call_mcp '{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"pool_status","arguments":{}}}')"
if python3 -c "
import json, sys
raw = sys.stdin.read()
data_idx = raw.find('data: ')
if data_idx != -1: raw = raw[data_idx+6:].strip()
d = json.loads(raw)
text = d['result']['content'][0]['text']
assert 'status' in text and 'ok' in text
" <<< "${POOL_RESP}" 2>/dev/null; then
    echo "  pool_status succeeded and verified pool health."
    TESTS_PASSED=$((TESTS_PASSED + 1))
else
    echo "ERROR: pool_status failed: ${POOL_RESP}" >&2
    exit 1
fi

# 4. parse_url
echo ""
echo "[4/${TOTAL_TESTS}] Calling Tool 'parse_url' with TikTok Video URL..."
PARSE_RESP="$(call_mcp '{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"parse_url","arguments":{"url":"https://www.tiktok.com/@naturetiv/video/7702180383441358132"}}}')"
if python3 -c "
import json, sys
raw = sys.stdin.read()
data_idx = raw.find('data: ')
if data_idx != -1: raw = raw[data_idx+6:].strip()
d = json.loads(raw)
text = d['result']['content'][0]['text']
assert 'status' in text and 'ok' in text
" <<< "${PARSE_RESP}" 2>/dev/null; then
    echo "  parse_url succeeded: URL resolved and parsed."
    TESTS_PASSED=$((TESTS_PASSED + 1))
else
    echo "ERROR: parse_url failed: ${PARSE_RESP}" >&2
    exit 1
fi

# 5. get_video
echo ""
echo "[5/${TOTAL_TESTS}] Calling Tool 'get_video'..."
VID_RESP="$(call_mcp '{"jsonrpc":"2.0","id":5,"method":"tools/call","params":{"name":"get_video","arguments":{"platform":"tiktok","content_id":"7702180383441358132"}}}')"
if python3 -c "
import json, sys
raw = sys.stdin.read()
data_idx = raw.find('data: ')
if data_idx != -1: raw = raw[data_idx+6:].strip()
d = json.loads(raw)
text = d['result']['content'][0]['text']
assert 'status' in text and 'ok' in text
" <<< "${VID_RESP}" 2>/dev/null; then
    echo "  get_video succeeded: Video details returned."
    TESTS_PASSED=$((TESTS_PASSED + 1))
else
    echo "ERROR: get_video failed: ${VID_RESP}" >&2
    exit 1
fi

# 6. get_user
echo ""
echo "[6/${TOTAL_TESTS}] Calling Tool 'get_user'..."
USER_RESP="$(call_mcp '{"jsonrpc":"2.0","id":6,"method":"tools/call","params":{"name":"get_user","arguments":{"platform":"tiktok","uid":"naturetiv"}}}')"
if python3 -c "
import json, sys
raw = sys.stdin.read()
data_idx = raw.find('data: ')
if data_idx != -1: raw = raw[data_idx+6:].strip()
d = json.loads(raw)
text = d['result']['content'][0]['text']
assert 'status' in text and 'ok' in text
" <<< "${USER_RESP}" 2>/dev/null; then
    echo "  get_user succeeded: Author profile returned."
    TESTS_PASSED=$((TESTS_PASSED + 1))
else
    echo "ERROR: get_user failed: ${USER_RESP}" >&2
    exit 1
fi

echo ""
echo "================================================================================"
echo "                ALL MCP TESTS PASSED (${TESTS_PASSED}/${TOTAL_TESTS})                 "
echo "================================================================================"
