#!/usr/bin/env bash
# ==============================================================================
# DTK v5.1.10 — LOCAL RELEASE CANDIDATE CHECK
# Master test runner — bash parity for local-release-candidate.ps1
# ==============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TESTS_DIR="$(cd "${SCRIPT_DIR}/../tests" && pwd)"

# ---------------------------------------------------------------------------
# ANSI colours
# ---------------------------------------------------------------------------
GREEN='\033[0;32m'
YELLOW='\033[0;33m'
RED='\033[0;31m'
CYAN='\033[0;36m'
RESET='\033[0m'

# ---------------------------------------------------------------------------
# Flags
# ---------------------------------------------------------------------------
SKIP_DISRUPTIVE=0
SKIP_PROXY=0

for arg in "$@"; do
    case "${arg}" in
        --skip-disruptive) SKIP_DISRUPTIVE=1 ;;
        --skip-proxy)      SKIP_PROXY=1      ;;
        *) echo "Unknown flag: ${arg}" >&2; exit 1 ;;
    esac
done

# ---------------------------------------------------------------------------
# Banner
# ---------------------------------------------------------------------------
echo ""
echo -e "${CYAN}============================================================${RESET}"
echo -e "${CYAN}  DTK v5.1.10 — LOCAL RELEASE CANDIDATE CHECK${RESET}"
echo -e "${CYAN}============================================================${RESET}"
echo ""

# ---------------------------------------------------------------------------
# Results storage (parallel arrays)
# ---------------------------------------------------------------------------
LABELS=()
STATUSES=()

# ---------------------------------------------------------------------------
# run_stage <stage_num> <label> <script_basename> [extra_args...]
# ---------------------------------------------------------------------------
run_stage() {
    local n="$1"
    local label="$2"
    local script_name="$3"
    shift 3
    local extra_args=("$@")
    local script="${TESTS_DIR}/${script_name}"

    echo ""
    echo -e "${CYAN}[RUNNING] Stage ${n}: ${label}...${RESET}"

    if [[ ! -f "${script}" ]]; then
        echo -e "  ${RED}WARNING: ${script} not found — marking as FAIL${RESET}" >&2
        LABELS+=("${label}")
        STATUSES+=("FAIL")
        return
    fi

    set +e
    bash "${script}" "${extra_args[@]+"${extra_args[@]}"}"
    local ec=$?
    set -e

    if [[ ${ec} -eq 0 ]]; then
        LABELS+=("${label}")
        STATUSES+=("PASS")
    else
        LABELS+=("${label}")
        STATUSES+=("FAIL")
    fi
}

skip_stage() {
    local n="$1"
    local label="$2"
    echo ""
    echo -e "${YELLOW}[SKIPPED] Stage ${n}: ${label}${RESET}"
    LABELS+=("${label}")
    STATUSES+=("SKIP")
}

# ---------------------------------------------------------------------------
# Stage 1: Static
# ---------------------------------------------------------------------------
run_stage 1 "STATIC" "test-compose-merge.sh"

# ---------------------------------------------------------------------------
# Stage 2: Discovery
# ---------------------------------------------------------------------------
run_stage 2 "LOCAL-DISCOVERY" "test-tiktok-discovery.sh"

# ---------------------------------------------------------------------------
# Stage 3: Download
# ---------------------------------------------------------------------------
run_stage 3 "LOCAL-DOWNLOADER-E2E" "test-selective-download.sh"

# ---------------------------------------------------------------------------
# Stage 4: MCP
# ---------------------------------------------------------------------------
run_stage 4 "LOCAL-MCP" "test-mcp.sh"

# ---------------------------------------------------------------------------
# Stage 5: Proxy
# ---------------------------------------------------------------------------
if [[ ${SKIP_PROXY} -eq 1 ]]; then
    skip_stage 5 "LOCAL-PROXY"
else
    run_stage 5 "LOCAL-PROXY" "test-local-proxy.sh"
fi

# ---------------------------------------------------------------------------
# Stage 6: Degradation
# ---------------------------------------------------------------------------
DEGRADE_ARGS=()
if [[ ${SKIP_DISRUPTIVE} -eq 1 ]]; then
    DEGRADE_ARGS=("--skip-disruptive")
fi
run_stage 6 "LOCAL-DEGRADATION" "test-degradation.sh" "${DEGRADE_ARGS[@]+"${DEGRADE_ARGS[@]}"}"

# ---------------------------------------------------------------------------
# Summary table
# ---------------------------------------------------------------------------
echo ""
echo -e "${CYAN}============================================================${RESET}"
echo -e "${CYAN}LOCAL RELEASE CANDIDATE SUMMARY${RESET}"
echo -e "${CYAN}============================================================${RESET}"

PASS_COUNT=0
FAIL_COUNT=0
SKIP_COUNT=0
TOTAL_NON_SKIP=0

for i in "${!LABELS[@]}"; do
    label="${LABELS[$i]}"
    status="${STATUSES[$i]}"
    padded="$(printf '%-22s' "${label}")"

    case "${status}" in
        PASS)
            echo -e "${padded}: ${GREEN}PASS${RESET}"
            (( PASS_COUNT++ )) || true
            (( TOTAL_NON_SKIP++ )) || true
            ;;
        SKIP)
            echo -e "${padded}: ${YELLOW}SKIP${RESET}"
            (( SKIP_COUNT++ )) || true
            ;;
        FAIL)
            echo -e "${padded}: ${RED}FAIL${RESET}"
            (( FAIL_COUNT++ )) || true
            (( TOTAL_NON_SKIP++ )) || true
            ;;
    esac
done

echo -e "${CYAN}============================================================${RESET}"

SKIPPED_NOTE=""
if [[ ${SKIP_COUNT} -gt 0 ]]; then
    SKIPPED_NOTE=" (${SKIP_COUNT} skipped)"
fi

if [[ ${FAIL_COUNT} -eq 0 ]]; then
    echo -e "OVERALL: ${GREEN}PASS  (${PASS_COUNT}/${TOTAL_NON_SKIP} stages passed${SKIPPED_NOTE})${RESET}"
else
    echo -e "OVERALL: ${RED}FAIL  (${PASS_COUNT}/${TOTAL_NON_SKIP} stages passed${SKIPPED_NOTE})${RESET}"
fi

echo -e "${CYAN}============================================================${RESET}"
echo ""

# ---------------------------------------------------------------------------
# Exit code
# ---------------------------------------------------------------------------
if [[ ${FAIL_COUNT} -gt 0 ]]; then
    exit 1
fi
exit 0
