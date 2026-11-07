#!/usr/bin/env bash
# test-local-proxy.sh — Local proxy smoke tests for DTK (Douyin_TikTok_Download_API)
#
# Tests both the direct API port and the Traefik reverse-proxy path.
# Run from any directory; paths are resolved relative to this script's location.
# Exit code: 0 = all pass, 1 = any fail.

# ---------------------------------------------------------------------------
# Resolve DTK root (one directory up from tests/)
# ---------------------------------------------------------------------------
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DTK_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

ENV_FILE="$DTK_ROOT/.env"
KEYS_FILE="$DTK_ROOT/deploy/local-keys.env"

# ---------------------------------------------------------------------------
# Load env files (manual parse to avoid sourcing arbitrary shell code)
# ---------------------------------------------------------------------------
load_env() {
    local file="$1"
    if [[ ! -f "$file" ]]; then
        echo "ERROR: env file not found: $file" >&2
        exit 1
    fi
    while IFS='=' read -r key value; do
        # Skip blank lines and comments
        [[ -z "$key" || "$key" =~ ^[[:space:]]*# ]] && continue
        # Strip surrounding quotes from value
        value="${value%\"}"
        value="${value#\"}"
        value="${value%\'}"
        value="${value#\'}"
        printf '%s\n' "$key=$value"
    done < <(grep -v '^[[:space:]]*#' "$file" | grep -v '^[[:space:]]*$')
}

# Export only the vars we need
_load_var() {
    local varname="$1"
    local file="$2"
    local raw
    raw=$(grep -v '^[[:space:]]*#' "$file" | grep "^${varname}=" | tail -1 | sed "s/^${varname}=//;s/^['\"]//;s/['\"]$//")
    echo "$raw"
}

DTK_LOCAL_DOMAIN=$(_load_var DTK_LOCAL_DOMAIN "$ENV_FILE")
DTK_LOCAL_TRAEFIK_PORT=$(_load_var DTK_LOCAL_TRAEFIK_PORT "$ENV_FILE")
DTK_BIND_PORT=$(_load_var DTK_BIND_PORT "$ENV_FILE")
DTK_RESEARCH_API_KEY=$(_load_var DTK_RESEARCH_API_KEY "$KEYS_FILE")
DTK_MCP_API_KEY=$(_load_var DTK_MCP_API_KEY "$KEYS_FILE")

for _var in DTK_LOCAL_DOMAIN DTK_LOCAL_TRAEFIK_PORT DTK_BIND_PORT; do
    if [[ -z "${!_var}" ]]; then
        echo "ERROR: $\_var not set in $ENV_FILE" >&2
        exit 1
    fi
done
for _var in DTK_RESEARCH_API_KEY DTK_MCP_API_KEY; do
    if [[ -z "${!_var}" ]]; then
        echo "ERROR: $\_var not set in $KEYS_FILE" >&2
        exit 1
    fi
done

DIRECT_BASE="http://127.0.0.1:${DTK_BIND_PORT}"
PROXY_BASE="http://127.0.0.1:${DTK_LOCAL_TRAEFIK_PORT}"

# ---------------------------------------------------------------------------
# Colour helpers
# ---------------------------------------------------------------------------
GREEN='\033[0;32m'
YELLOW='\033[0;33m'
RED='\033[0;31m'
RESET='\033[0m'

# ---------------------------------------------------------------------------
# Test tracking
# ---------------------------------------------------------------------------
PASS_COUNT=0
FAIL_COUNT=0

record_result() {
    local num="$1" name="$2" passed="$3" detail="$4"
    if [[ "$passed" == "1" ]]; then
        echo -e "[${GREEN}PASS${RESET}]  TC-${num} ${name} — ${detail}"
        (( PASS_COUNT++ )) || true
    else
        echo -e "[${RED}FAIL${RESET}]  TC-${num} ${name} — ${detail}"
        (( FAIL_COUNT++ )) || true
    fi
}

# ---------------------------------------------------------------------------
# TC-1  Direct API health
# ---------------------------------------------------------------------------
run_tc1() {
    local tc=1 name="Direct API health"
    local http_code
    http_code=$(curl -s -o /dev/null -w "%{http_code}" \
        --max-time 10 \
        "$DIRECT_BASE/healthz") || true
    if [[ "$http_code" == "200" ]]; then
        record_result "$tc" "$name" 1 "HTTP $http_code"
    else
        record_result "$tc" "$name" 0 "HTTP $http_code"
    fi
}

# ---------------------------------------------------------------------------
# TC-2  Proxy health
# ---------------------------------------------------------------------------
run_tc2() {
    local tc=2 name="Proxy health"
    local http_code
    http_code=$(curl -s -o /dev/null -w "%{http_code}" \
        --max-time 10 \
        -H "Host: $DTK_LOCAL_DOMAIN" \
        "$PROXY_BASE/healthz") || true
    if [[ "$http_code" == "200" ]]; then
        record_result "$tc" "$name" 1 "HTTP $http_code"
    else
        record_result "$tc" "$name" 0 "HTTP $http_code"
    fi
}

# ---------------------------------------------------------------------------
# TC-3  Proxy readiness
# ---------------------------------------------------------------------------
run_tc3() {
    local tc=3 name="Proxy readiness"
    local http_code
    http_code=$(curl -s -o /dev/null -w "%{http_code}" \
        --max-time 10 \
        -H "Host: $DTK_LOCAL_DOMAIN" \
        "$PROXY_BASE/readyz") || true
    if [[ "$http_code" == "200" ]]; then
        record_result "$tc" "$name" 1 "HTTP $http_code"
    else
        record_result "$tc" "$name" 0 "HTTP $http_code"
    fi
}

# ---------------------------------------------------------------------------
# TC-4  Proxy REST API
# ---------------------------------------------------------------------------
run_tc4() {
    local tc=4 name="Proxy REST API"
    local tmpfile http_code body is_json=0
    tmpfile=$(mktemp)
    http_code=$(curl -s -o "$tmpfile" -w "%{http_code}" \
        --max-time 20 \
        -H "Host: $DTK_LOCAL_DOMAIN" \
        -H "Authorization: Bearer $DTK_RESEARCH_API_KEY" \
        "$PROXY_BASE/api/v1/tiktok/search/users?keyword=nature&count=1&wait=30") || true
    body=$(cat "$tmpfile"); rm -f "$tmpfile"
    if echo "$body" | grep -qE '^\s*[\[{]'; then is_json=1; fi
    if [[ "$http_code" == "200" && "$is_json" == "1" ]]; then
        record_result "$tc" "$name" 1 "HTTP $http_code, body JSON=true"
    else
        record_result "$tc" "$name" 0 "HTTP $http_code, body JSON=$is_json"
    fi
}

# ---------------------------------------------------------------------------
# TC-5  Traefik security headers
# ---------------------------------------------------------------------------
run_tc5() {
    local tc=5 name="Traefik security headers"
    local tmpheaders http_code has_sec="" has_traefik=""
    tmpheaders=$(mktemp)
    http_code=$(curl -s -D "$tmpheaders" -o /dev/null -w "%{http_code}" \
        --max-time 20 \
        -H "Host: $DTK_LOCAL_DOMAIN" \
        -H "Authorization: Bearer $DTK_RESEARCH_API_KEY" \
        "$PROXY_BASE/api/v1/tiktok/search/users?keyword=nature&count=1&wait=30") || true
    local headers_lc
    headers_lc=$(tr '[:upper:]' '[:lower:]' < "$tmpheaders")
    rm -f "$tmpheaders"
    for h in "x-content-type-options" "x-frame-options" "content-security-policy"; do
        if echo "$headers_lc" | grep -q "^${h}:"; then has_sec="$h"; break; fi
    done
    for h in "x-request-id" "x-forwarded-for" "x-real-ip" "server"; do
        if echo "$headers_lc" | grep -q "^${h}:"; then has_traefik="$h"; break; fi
    done
    if [[ "$http_code" == "200" && -n "$has_sec" ]]; then
        record_result "$tc" "$name" 1 "HTTP $http_code, sec-header=$has_sec, traefik-header=${has_traefik:-none}"
    else
        record_result "$tc" "$name" 0 "HTTP $http_code, sec-header=${has_sec:-none}, traefik-header=${has_traefik:-none}"
    fi
}

# ---------------------------------------------------------------------------
# TC-6  Proxy MCP initialize
# ---------------------------------------------------------------------------
run_tc6() {
    local tc=6 name="Proxy MCP initialize"
    local body http_code tmpfile
    tmpfile=$(mktemp)
    local mcp_body='{"jsonrpc":"2.0","method":"initialize","params":{"protocolVersion":"2024-11-05","capabilities":{},"clientInfo":{"name":"test","version":"1.0"}},"id":1}'
    http_code=$(curl -s -o "$tmpfile" -w "%{http_code}" \
        --max-time 15 \
        -X POST \
        -H "Host: $DTK_LOCAL_DOMAIN" \
        -H "Authorization: Bearer $DTK_MCP_API_KEY" \
        -H "Accept: application/json, text/event-stream" \
        -H "Content-Type: application/json" \
        --data "$mcp_body" \
        "$PROXY_BASE/mcp/") || true
    body=$(cat "$tmpfile"); rm -f "$tmpfile"
    local matched=0
    if echo "$body" | grep -qE '"result"|protocolVersion|2024-11-05'; then matched=1; fi
    if [[ "$matched" == "1" ]]; then
        record_result "$tc" "$name" 1 "HTTP $http_code, matched-protocol=true"
    else
        record_result "$tc" "$name" 0 "HTTP $http_code, matched-protocol=false"
    fi
}

# ---------------------------------------------------------------------------
# TC-7  SSE / NDJSON streaming heartbeat
# ---------------------------------------------------------------------------
run_tc7() {
    local tc=7 name="SSE streaming heartbeat"
    local http_code
    http_code=$(curl -s -o /dev/null -w "%{http_code}" \
        --max-time 5 \
        -m 5 \
        -H "Host: $DTK_LOCAL_DOMAIN" \
        -H "Authorization: Bearer $DTK_RESEARCH_API_KEY" \
        -H "Accept: application/x-ndjson" \
        "$PROXY_BASE/api/v1/archive/export?limit=5") || true
    # curl exit code 28 = timeout — connection was established, streaming in progress = PASS
    local curl_exit=$?
    if [[ "$http_code" == "200" || "$curl_exit" == "28" ]]; then
        record_result "$tc" "$name" 1 "HTTP $http_code (curl_exit=$curl_exit)"
    else
        record_result "$tc" "$name" 0 "HTTP $http_code (curl_exit=$curl_exit)"
    fi
}

# ---------------------------------------------------------------------------
# Run all tests
# ---------------------------------------------------------------------------
run_tc1
run_tc2
run_tc3
run_tc4
run_tc5
run_tc6
run_tc7

# ---------------------------------------------------------------------------
# Summary
# ---------------------------------------------------------------------------
TOTAL=$(( PASS_COUNT + FAIL_COUNT ))
echo ""
if [[ "$FAIL_COUNT" -eq 0 ]]; then
    echo -e "${GREEN}${PASS_COUNT}/${TOTAL} tests passed${RESET}"
    exit 0
elif [[ "$PASS_COUNT" -gt 0 ]]; then
    echo -e "${YELLOW}${PASS_COUNT}/${TOTAL} tests passed${RESET}"
    exit 1
else
    echo -e "${RED}${PASS_COUNT}/${TOTAL} tests passed${RESET}"
    exit 1
fi
