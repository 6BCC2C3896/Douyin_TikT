#!/usr/bin/env bash
# ==============================================================================
# Secure Identity Importer for DTK
# Imports cookie jars into DTK's identity pool via file or standard input
# ==============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DTK_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
cd "${DTK_ROOT}"

if ! python3 -c 'import sys' >/dev/null 2>&1; then
    python3() { python "$@"; }
    export -f python3
fi

usage() {
    cat <<EOF
Usage: ./scripts/import-identity.sh [options]

Options:
  --platform <tiktok|douyin|bilibili>   Platform (default: tiktok)
  --file <path>                         Path to cookies file
  --stdin                               Read cookies from stdin
  --user-agent <string>                 Optional User-Agent string
  --note <string>                       Optional note
  --dry-run                             Parse and validate without saving
  --reserved                            Import out of rotation
  --port <port>                         API port (default: from .env or 8008)
EOF
    exit 1
}

PLATFORM="tiktok"
COOKIE_FILE=""
FROM_STDIN=false
USER_AGENT=""
NOTE=""
DRY_RUN=false
RESERVED=false
PORT="${DTK_BIND_PORT:-}"
API_KEY="${DTK_MCP_API_KEY:-}"

while [[ $# -gt 0 ]]; do
    case "$1" in
        --platform) PLATFORM="$2"; shift 2 ;;
        --file) COOKIE_FILE="$2"; shift 2 ;;
        --stdin) FROM_STDIN=true; shift 1 ;;
        --user-agent) USER_AGENT="$2"; shift 2 ;;
        --note) NOTE="$2"; shift 2 ;;
        --dry-run) DRY_RUN=true; shift 1 ;;
        --reserved) RESERVED=true; shift 1 ;;
        --port) PORT="$2"; shift 2 ;;
        --help|-h) usage ;;
        *) echo "Unknown option: $1" >&2; usage ;;
    esac
done

if [[ -z "${PORT}" && -f .env ]]; then
    PORT="$(grep -E '^\s*DTK_BIND_PORT\s*=' .env 2>/dev/null | head -n1 | cut -d'=' -f2- | tr -d ' "\r' || true)"
fi
PORT="${PORT:-8008}"

if [[ -z "${API_KEY}" && -f deploy/local-keys.env ]]; then
    API_KEY="$(grep -E '^\s*DTK_IDENTITY_API_KEY\s*=' deploy/local-keys.env 2>/dev/null | head -n1 | cut -d'=' -f2- | tr -d ' "\r' || true)"
    if [[ -z "${API_KEY}" ]]; then
        API_KEY="$(grep -E '^\s*DTK_MCP_API_KEY\s*=' deploy/local-keys.env 2>/dev/null | head -n1 | cut -d'=' -f2- | tr -d ' "\r' || true)"
    fi
fi

if [[ -z "${API_KEY}" ]]; then
    echo "ERROR: Identity API key not found in deploy/local-keys.env or environment (DTK_IDENTITY_API_KEY or DTK_MCP_API_KEY)." >&2
    exit 1
fi

COOKIE_DATA=""
if [[ -n "${COOKIE_FILE}" ]]; then
    if [[ ! -f "${COOKIE_FILE}" ]]; then
        echo "ERROR: Cookie file not found: ${COOKIE_FILE}" >&2
        exit 1
    fi
    COOKIE_DATA="$(cat "${COOKIE_FILE}")"
elif [[ "${FROM_STDIN}" == true ]]; then
    echo "Reading cookies from stdin (Ctrl+D when finished)..." >&2
    COOKIE_DATA="$(cat)"
else
    echo "ERROR: Must specify either --file <path> or --stdin." >&2
    usage
fi

if [[ -z "${COOKIE_DATA}" ]]; then
    echo "ERROR: Cookie data is empty." >&2
    exit 1
fi

echo "================================================================================"
echo "                       DTK SECURE IDENTITY IMPORTER                             "
echo "================================================================================"
echo "Platform : ${PLATFORM}"
echo "DryRun   : ${DRY_RUN}"
echo "Reserved : ${RESERVED}"
echo "Payload  : ${#COOKIE_DATA} characters received (values hidden)"

# Detect known session markers
SESSION_MARKERS="sessionid sessionid_ss sid_tt sid_guard uid_tt sid_ucp_v1"
FOUND_MARKERS=()
for m in ${SESSION_MARKERS}; do
    if grep -iq "${m}" <<< "${COOKIE_DATA}"; then
        FOUND_MARKERS+=("${m}")
    fi
done

if [[ ${#FOUND_MARKERS[@]} -gt 0 ]]; then
    echo "Detected Session Markers: ${FOUND_MARKERS[*]}"
    if [[ -z "${USER_AGENT}" ]]; then
        if [[ "${DRY_RUN}" == true ]]; then
            echo "WARNING: No User-Agent provided for authenticated cookie jar. Emulated browser session will use default." >&2
            USER_AGENT="Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/146.0.0.0 Safari/537.36"
        else
            echo "ABORT: Authenticated cookie jar requires an explicit --user-agent matching the originating browser session to prevent account flag. Please specify --user-agent '<browser UA>'." >&2
            exit 1
        fi
    fi
else
    echo "Notice: No authenticated session markers detected (guest/testing cookie jar)."
    if [[ -z "${USER_AGENT}" ]]; then
        USER_AGENT="Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/146.0.0.0 Safari/537.36"
    fi
fi

PAYLOAD_JSON="$(python3 -c "
import json, sys
data = {
    'platform': sys.argv[1],
    'cookies': sys.stdin.read(),
    'dry_run': sys.argv[2] == 'true',
    'reserved': sys.argv[3] == 'true',
}
if sys.argv[4]: data['user_agent'] = sys.argv[4]
if sys.argv[5]: data['note'] = sys.argv[5]
print(json.dumps(data))
" "${PLATFORM}" "${DRY_RUN}" "${RESERVED}" "${USER_AGENT}" "${NOTE}" <<< "${COOKIE_DATA}")"

BASE_URL="http://127.0.0.1:${PORT}"
# Transport security rule: reject non-loopback HTTP
if [[ "${BASE_URL}" =~ ^http:// ]] && [[ ! "${BASE_URL}" =~ ^http://(127\.0\.0\.1|localhost)(:[0-9]+)?/?$ ]]; then
    echo "TRANSPORT ERROR: Non-loopback base URL (${BASE_URL}) must use HTTPS." >&2
    exit 1
fi
echo ""
echo "Submitting import request to DTK API (${BASE_URL})..."
RESPONSE="$(curl -s -X POST "${BASE_URL}/api/v1/admin/identities/import" \
    -H "Authorization: Bearer ${API_KEY}" \
    -H "Content-Type: application/json" \
    -d "${PAYLOAD_JSON}")"

if ! echo "${RESPONSE}" | grep -q '"success":true'; then
    echo "Import Failed:" >&2
    echo "${RESPONSE}" >&2
    exit 1
fi

STORED="$(python3 -c "import json, sys; print(json.loads(sys.stdin.read())['data'].get('stored'))" <<< "${RESPONSE}")"
IDENTITY_ID="$(python3 -c "import json, sys; print(json.loads(sys.stdin.read())['data'].get('identity_id') or '')" <<< "${RESPONSE}")"
REPORT_STR="$(python3 -c "
import json, sys
r = json.loads(sys.stdin.read())['data']['report']
print('Platform Detected    :', r.get('platform'))
print('Format Detected      :', r.get('detected_format'))
print('Usable               :', r.get('usable'))
print('Authenticated (Login):', r.get('authenticated'))
print('Parsed Cookie Names  :', ', '.join(r.get('cookie_names', [])))
if r.get('warnings'):
    print('\nWarnings:')
    for w in r['warnings']:
        print('  -', w)
" <<< "${RESPONSE}")"

echo ""
echo "--- Import Report ---"
echo "Stored               : ${STORED}"
if [[ -n "${IDENTITY_ID}" ]]; then
    echo "Identity ID          : ${IDENTITY_ID}"
fi
echo "${REPORT_STR}"

if [[ "${DRY_RUN}" == true ]]; then
    echo ""
    echo "[Dry run complete - no identity was stored]"
    echo "================================================================================"
    exit 0
fi

if [[ -z "${IDENTITY_ID}" ]]; then
    echo "ERROR: No identity_id returned." >&2
    exit 1
fi

echo ""
echo "--- Probing Identity with Live Request ---"
PROBE_OUTPUT="$(docker exec dtk-api-1 dtk identity test "${IDENTITY_ID}" 2>&1 || true)"
echo "${PROBE_OUTPUT}"

if grep -q "ok  identity answered" <<< "${PROBE_OUTPUT}"; then
    echo ""
    echo "SUCCESS: Identity probed and verified healthy."
else
    echo ""
    echo "WARNING: Identity probe did not report success."
fi

echo ""
echo "--- Pool Verification ---"
docker exec dtk-api-1 dtk identity list 2>&1 | grep "${IDENTITY_ID:0:8}" || echo "Notice: ID prefix not matched."

echo "================================================================================"
