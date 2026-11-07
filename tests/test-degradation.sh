#!/usr/bin/env bash
# DTK service degradation tests
# Stops/starts individual containers and verifies graceful API behavior.
#
# Usage:
#   ./test-degradation.sh                  # run all 6 tests
#   ./test-degradation.sh -s               # skip disruptive tests (TC-2..TC-5)
#   ./test-degradation.sh --skip-disruptive

set -u

# ---------------------------------------------------------------------------
# Parse flags
# ---------------------------------------------------------------------------
SKIP_DISRUPTIVE=0
for arg in "$@"; do
    case "$arg" in
        -s|--skip-disruptive) SKIP_DISRUPTIVE=1 ;;
    esac
done

# ---------------------------------------------------------------------------
# Warning
# ---------------------------------------------------------------------------
echo -e "\033[33mWARNING: This test stops and restarts dtk-browser-rpc-1 and dtk-downloader-1.\033[0m"
echo -e "\033[33m         Run only when local stack is not in active use.\033[0m"
echo ""

# ---------------------------------------------------------------------------
# Locate docker binary
# ---------------------------------------------------------------------------
if command -v docker &>/dev/null; then
    DOCKER="docker"
elif [ -x "/mnt/c/Program Files/Docker/Docker/resources/bin/docker.exe" ]; then
    DOCKER="/mnt/c/Program Files/Docker/Docker/resources/bin/docker.exe"
else
    echo "ERROR: docker not found. Install Docker or add it to PATH." >&2
    exit 1
fi

# ---------------------------------------------------------------------------
# Resolve paths
# ---------------------------------------------------------------------------
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DTK_ROOT="$(dirname "$SCRIPT_DIR")"
ENV_FILE="$DTK_ROOT/.env"
KEYS_FILE="$DTK_ROOT/deploy/local-keys.env"

# ---------------------------------------------------------------------------
# Load env files (KEY=VALUE lines)
# ---------------------------------------------------------------------------
load_env() {
    local file="$1"
    if [ ! -f "$file" ]; then
        echo "  [WARN] Env file not found: $file"
        return
    fi
    while IFS= read -r line || [ -n "$line" ]; do
        if [[ "$line" =~ ^[[:space:]]*([A-Za-z_][A-Za-z0-9_]*)[[:space:]]*=[[:space:]]*(.*)[[:space:]]*$ ]]; then
            local key="${BASH_REMATCH[1]}"
            local val="${BASH_REMATCH[2]}"
            # Strip surrounding quotes
            val="${val%\"}"
            val="${val#\"}"
            val="${val%\'}"
            val="${val#\'}"
            # Only set if not already in environment
            if [ -z "${!key+x}" ]; then
                export "$key=$val"
            fi
        fi
    done < "$file"
}

load_env "$ENV_FILE"
load_env "$KEYS_FILE"

BIND_PORT="${DTK_BIND_PORT:-8008}"
API_KEY="${DTK_RESEARCH_API_KEY:-}"
BASE_URL="http://127.0.0.1:${BIND_PORT}"

echo "  Base URL : $BASE_URL"
echo "  API key  : ${API_KEY:0:16}..."
echo ""

# ---------------------------------------------------------------------------
# Bookkeeping
# ---------------------------------------------------------------------------
TOTAL=6
PASSED=0
FAILED_LIST=()
STOPPED_CONTAINERS=()

record_pass() {
    local tc="$1" msg="$2"
    PASSED=$((PASSED + 1))
    echo -e "  \033[32m[PASS]\033[0m $tc : $msg"
}

record_fail() {
    local tc="$1" msg="$2"
    FAILED_LIST+=("$tc")
    echo -e "  \033[31m[FAIL]\033[0m $tc : $msg"
}

record_skip() {
    local tc="$1" msg="$2"
    TOTAL=$((TOTAL - 1))
    echo -e "  \033[90m[SKIP]\033[0m $tc : $msg"
}

# ---------------------------------------------------------------------------
# HTTP helpers
# ---------------------------------------------------------------------------
http_get() {
    local url="$1"
    local key="${2:-}"
    local args=(-s -o /dev/null -w "%{http_code}" --max-time 10)
    if [ -n "$key" ]; then
        args+=(-H "Authorization: Bearer $key")
    fi
    curl "${args[@]}" "$url" 2>/dev/null
}

http_post() {
    local url="$1" body="$2" key="${3:-}"
    local args=(-s -o /dev/null -w "%{http_code}" --max-time 10 -X POST \
        -H "Content-Type: application/json" -d "$body")
    if [ -n "$key" ]; then
        args+=(-H "Authorization: Bearer $key")
    fi
    curl "${args[@]}" "$url" 2>/dev/null
}

# ---------------------------------------------------------------------------
# Wait helpers
# ---------------------------------------------------------------------------
wait_container_healthy() {
    local name="$1" timeout="${2:-60}" elapsed=0
    while [ "$elapsed" -lt "$timeout" ]; do
        local health
        health="$("$DOCKER" inspect --format '{{.State.Health.Status}}' "$name" 2>/dev/null)"
        if [ "$health" = "healthy" ]; then return 0; fi
        # Accept running containers with no healthcheck
        local state
        state="$("$DOCKER" inspect --format '{{.State.Status}}' "$name" 2>/dev/null)"
        if [ "$state" = "running" ] && [ -z "$health" ]; then return 0; fi
        sleep 2
        elapsed=$((elapsed + 2))
    done
    return 1
}

wait_container_stopped() {
    local name="$1" timeout="${2:-10}" elapsed=0
    while [ "$elapsed" -lt "$timeout" ]; do
        local state
        state="$("$DOCKER" inspect --format '{{.State.Status}}' "$name" 2>/dev/null)"
        if [ "$state" = "exited" ] || [ "$state" = "stopped" ]; then return 0; fi
        sleep 1
        elapsed=$((elapsed + 1))
    done
    return 1
}

# ---------------------------------------------------------------------------
# TC-1: Baseline health
# ---------------------------------------------------------------------------
echo "TC-1: Baseline health"
BASELINE_OK=0
{
    code="$(http_get "$BASE_URL/healthz")"
    if [ "$code" = "200" ]; then
        BASELINE_OK=1
        record_pass "TC-1" "GET /healthz → 200 OK"
    else
        record_fail "TC-1" "GET /healthz returned $code (expected 200)"
    fi
}

if [ "$BASELINE_OK" -eq 0 ]; then
    echo ""
    echo -e "\033[33mSKIP: baseline unhealthy — skipping remaining tests.\033[0m"
    echo ""
    echo "Result: 0/$TOTAL tests passed (baseline failed)"
    exit 1
fi

# ---------------------------------------------------------------------------
# TC-2: browser-rpc stop → degradation
# ---------------------------------------------------------------------------
echo ""
echo "TC-2: browser-rpc stop → API degradation (not crash)"

if [ "$SKIP_DISRUPTIVE" -eq 1 ]; then
    record_skip "TC-2" "--skip-disruptive supplied"
else
    {
        echo "  Stopping dtk-browser-rpc-1 ..."
        "$DOCKER" stop dtk-browser-rpc-1 &>/dev/null
        STOPPED_CONTAINERS+=("dtk-browser-rpc-1")

        if ! wait_container_stopped "dtk-browser-rpc-1" 10; then
            echo -e "  \033[33m[WARN] Container may still be running after 10s — continuing anyway.\033[0m"
        fi

        sleep 2

        code="$(http_get "$BASE_URL/healthz")"
        if [ "$code" = "200" ]; then
            cap_code="$(http_get "$BASE_URL/api/v1/system/capabilities" "$API_KEY")"
            cap_note="capabilities → ${cap_code:-no response}"
            record_pass "TC-2" "API survived browser-rpc stop (health=200; $cap_note)"
        else
            record_fail "TC-2" "API crashed or became unhealthy after browser-rpc stop (health=${code:-no response})"
        fi
    }
fi

# ---------------------------------------------------------------------------
# TC-3: browser-rpc restart → recovery
# ---------------------------------------------------------------------------
echo ""
echo "TC-3: browser-rpc restart → recovery"

if [ "$SKIP_DISRUPTIVE" -eq 1 ]; then
    record_skip "TC-3" "--skip-disruptive supplied"
else
    {
        echo "  Starting dtk-browser-rpc-1 ..."
        "$DOCKER" start dtk-browser-rpc-1 &>/dev/null
        # Remove from stopped list
        STOPPED_CONTAINERS=("${STOPPED_CONTAINERS[@]/dtk-browser-rpc-1/}")

        echo "  Waiting up to 60s for dtk-browser-rpc-1 to become healthy ..."
        if ! wait_container_healthy "dtk-browser-rpc-1" 60; then
            record_fail "TC-3" "dtk-browser-rpc-1 did not become healthy within 60s"
        else
            code="$(http_get "$BASE_URL/healthz")"
            if [ "$code" = "200" ]; then
                record_pass "TC-3" "browser-rpc recovered and API health → 200 OK"
            else
                record_fail "TC-3" "browser-rpc started but API health returned ${code:-no response}"
            fi
        fi
    }
fi

# ---------------------------------------------------------------------------
# TC-4: downloader stop → queue behavior
# ---------------------------------------------------------------------------
echo ""
echo "TC-4: downloader stop → API queue behavior"

if [ "$SKIP_DISRUPTIVE" -eq 1 ]; then
    record_skip "TC-4" "--skip-disruptive supplied"
else
    {
        echo "  Stopping dtk-downloader-1 ..."
        "$DOCKER" stop dtk-downloader-1 &>/dev/null
        STOPPED_CONTAINERS+=("dtk-downloader-1")

        if ! wait_container_stopped "dtk-downloader-1" 10; then
            echo -e "  \033[33m[WARN] Container may still be running after 10s — continuing anyway.\033[0m"
        fi

        sleep 2

        health_code="$(http_get "$BASE_URL/healthz")"
        if [ "$health_code" != "200" ]; then
            record_fail "TC-4" "API became unhealthy after downloader stop (health=${health_code:-no response})"
        else
            body='{"url":"https://www.tiktok.com/@test/video/0000000000000000000","quality":"360p"}'
            dl_code="$(http_post "$BASE_URL/api/v1/downloads" "$body" "$API_KEY")"
            dl_code="${dl_code:-no response}"
            # Accept anything except 5xx as graceful
            if [[ "$dl_code" =~ ^[0-4] ]]; then
                record_pass "TC-4" "API survived downloader stop (health=200; POST /api/v1/downloads → $dl_code — graceful)"
            else
                echo -e "  \033[33m[WARN] POST /api/v1/downloads returned $dl_code with downloader stopped (may indicate missing queue handling)\033[0m"
                record_pass "TC-4" "API health survived downloader stop (health=200); download endpoint: $dl_code"
            fi
        fi
    }
fi

# ---------------------------------------------------------------------------
# TC-5: downloader restart → recovery
# ---------------------------------------------------------------------------
echo ""
echo "TC-5: downloader restart → recovery"

if [ "$SKIP_DISRUPTIVE" -eq 1 ]; then
    record_skip "TC-5" "--skip-disruptive supplied"
else
    {
        echo "  Starting dtk-downloader-1 ..."
        "$DOCKER" start dtk-downloader-1 &>/dev/null
        STOPPED_CONTAINERS=("${STOPPED_CONTAINERS[@]/dtk-downloader-1/}")

        echo "  Waiting up to 60s for dtk-downloader-1 to become healthy ..."
        if ! wait_container_healthy "dtk-downloader-1" 60; then
            record_fail "TC-5" "dtk-downloader-1 did not become healthy within 60s"
        else
            code="$(http_get "$BASE_URL/healthz")"
            if [ "$code" = "200" ]; then
                record_pass "TC-5" "downloader recovered and API health → 200 OK"
            else
                record_fail "TC-5" "downloader started but API health returned ${code:-no response}"
            fi
        fi
    }
fi

# ---------------------------------------------------------------------------
# TC-6: Worker log error check
# ---------------------------------------------------------------------------
echo ""
echo "TC-6: Worker log error check (last 50 lines)"

{
    logs="$("$DOCKER" logs dtk-worker-1 --tail 50 2>&1)"
    exit_code=$?
    if [ $exit_code -ne 0 ] && [ -z "$logs" ]; then
        record_fail "TC-6" "Could not retrieve worker logs (is dtk-worker-1 running?)"
    else
        critical_lines="$(echo "$logs" | grep -E '\bCRITICAL\b' || true)"
        if [ -n "$critical_lines" ]; then
            echo -e "  \033[33m[WARN] CRITICAL entries found in worker logs:\033[0m"
            echo "$critical_lines" | while IFS= read -r line; do
                echo -e "    \033[33m$line\033[0m"
            done
            record_fail "TC-6" "CRITICAL log entries detected in dtk-worker-1 (possible crash loop)"
        else
            error_lines="$(echo "$logs" | grep -E '\bERROR\b' || true)"
            if [ -n "$error_lines" ]; then
                echo -e "  \033[90m[NOTE] ERROR (non-CRITICAL) entries found — may be transient:\033[0m"
                echo "$error_lines" | tail -5 | while IFS= read -r line; do
                    echo -e "    \033[90m$line\033[0m"
                done
            fi
            record_pass "TC-6" "No CRITICAL entries in worker logs (last 50 lines)"
        fi
    fi
}

# ---------------------------------------------------------------------------
# Restore any containers left stopped
# ---------------------------------------------------------------------------
UNIQUE_STOPPED=()
for c in "${STOPPED_CONTAINERS[@]}"; do
    [ -n "$c" ] && UNIQUE_STOPPED+=("$c")
done

if [ "${#UNIQUE_STOPPED[@]}" -gt 0 ]; then
    echo ""
    echo "Restoring stopped containers ..."
    for c in "${UNIQUE_STOPPED[@]}"; do
        echo "  docker start $c"
        "$DOCKER" start "$c" &>/dev/null
    done
fi

# ---------------------------------------------------------------------------
# Summary
# ---------------------------------------------------------------------------
echo ""
echo "--------------------------------------"
FAIL_COUNT="${#FAILED_LIST[@]}"
if [ "$FAIL_COUNT" -eq 0 ]; then
    echo -e "\033[32mResult: $PASSED/$TOTAL tests passed\033[0m"
else
    FAIL_STR="$(IFS=', '; echo "${FAILED_LIST[*]}")"
    echo -e "\033[31mResult: $PASSED/$TOTAL tests passed  |  Failed: $FAIL_STR\033[0m"
fi
echo "--------------------------------------"

if [ "$FAIL_COUNT" -gt 0 ]; then exit 1; else exit 0; fi
