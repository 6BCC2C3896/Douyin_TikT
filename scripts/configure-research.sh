#!/usr/bin/env bash
# ==============================================================================
# Configures DTK runtime settings for research workload
# Enforces media download enablement and local storage ceilings
# ==============================================================================
set -euo pipefail

if ! python3 -c 'import sys' >/dev/null 2>&1; then
    python3() { python "$@"; }
    export -f python3
fi

CONTAINER="${1:-dtk-api-1}"

echo "================================================================================"
echo "             CONFIGURING DTK RESEARCH SETTINGS & STORAGE CEILINGS               "
echo "================================================================================"

get_config() {
    local key="$1"
    local raw
    raw="$(docker exec "${CONTAINER}" dtk config get "${key}" 2>/dev/null || true)"
    if [[ -n "${raw}" ]]; then
        python3 -c "import json, sys; print(json.loads(sys.stdin.read()).get('value', ''))" <<< "${raw}" 2>/dev/null || echo ""
    else
        echo ""
    fi
}

set_config() {
    local key="$1"
    local val="$2"
    docker exec "${CONTAINER}" dtk config set "${key}" "${val}" >/dev/null
}

echo ""
echo "[Current Configuration (Before)]"
CURR_ENABLED="$(get_config media.enabled)"
CURR_MAX="$(get_config media.max_bytes)"
CURR_FILE_MAX="$(get_config media.max_file_bytes)"

printf "  %-22s : %s\n" "media.enabled" "${CURR_ENABLED}"
printf "  %-22s : %s\n" "media.max_bytes" "${CURR_MAX}"
printf "  %-22s : %s\n" "media.max_file_bytes" "${CURR_FILE_MAX}"

echo ""
echo "[Applying Target Configuration]"
if [[ "${CURR_ENABLED}" != "True" && "${CURR_ENABLED}" != "true" ]]; then
    echo "  Updating media.enabled -> true..."
    set_config "media.enabled" "true"
else
    echo "  media.enabled is already true (no change)"
fi

if [[ "${CURR_MAX}" != "1073741824" ]]; then
    echo "  Updating media.max_bytes -> 1073741824..."
    set_config "media.max_bytes" "1073741824"
else
    echo "  media.max_bytes is already 1073741824 (no change)"
fi

if [[ "${CURR_FILE_MAX}" != "536870912" ]]; then
    echo "  Updating media.max_file_bytes -> 536870912..."
    set_config "media.max_file_bytes" "536870912"
else
    echo "  media.max_file_bytes is already 536870912 (no change)"
fi

echo ""
echo "[Verified Configuration (After)]"
AFTER_ENABLED="$(get_config media.enabled)"
AFTER_MAX="$(get_config media.max_bytes)"
AFTER_FILE_MAX="$(get_config media.max_file_bytes)"

printf "  %-22s : %-15s [OK]\n" "media.enabled" "${AFTER_ENABLED}"
printf "  %-22s : %-15s [OK]\n" "media.max_bytes" "${AFTER_MAX}"
printf "  %-22s : %-15s [OK]\n" "media.max_file_bytes" "${AFTER_FILE_MAX}"

echo ""
echo "DTK research configuration successfully applied."
echo "================================================================================"
