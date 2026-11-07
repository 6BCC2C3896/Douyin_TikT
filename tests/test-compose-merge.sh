#!/usr/bin/env bash
# ==============================================================================
# Phase A: Automated Static Validation & Architecture Invariant Tests
# Validates: local-core, local-full, local-proxy, and production environments
# ==============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DTK_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
cd "${DTK_ROOT}"

echo "=========================================================="
echo " Running Static Architecture Validation (Bash)"
echo "=========================================================="

FAILED=0
pass() { echo "  [PASS] $1"; }
fail() { echo "  [FAIL] $1" >&2; FAILED=$((FAILED + 1)); }

# 1. Assert upstream docker/compose.yml is untouched
if [[ -d ".git" ]]; then
    if git diff --quiet docker/compose.yml 2>/dev/null; then
        pass "Upstream docker/compose.yml is completely unmodified"
    else
        fail "Upstream docker/compose.yml has local modifications!"
    fi
fi

# 2. Release tuple coherence
VERSION_ENV="${DTK_ROOT}/deploy/version.env"
if [[ -f "${VERSION_ENV}" ]]; then
    # shellcheck disable=SC1090
    set -a; source "${VERSION_ENV}"; set +a
    pass "Loaded canonical release definition (${DTK_RELEASE_TAG})"
else
    fail "deploy/version.env missing!"
fi

# Ensure test env exists for rendering
TEMP_ENV=false
if [[ ! -f ".env" ]]; then
    TEMP_ENV=true
    cp .env.deploy.example .env
fi

cleanup() {
    rm -f rendered_*.json rendered_*.yaml
    if [[ "${TEMP_ENV}" == "true" ]]; then
        rm -f .env
    fi
}
trap cleanup EXIT

PYTHON_BIN=""
for candidate in py python3 python; do
    if "${candidate}" -c "import sys, json" >/dev/null 2>&1; then
        PYTHON_BIN="${candidate}"
        break
    fi
done
if [[ -z "${PYTHON_BIN}" ]]; then
    fail "Python (with json standard library) not found for static inspection"
    exit 1
fi

export COMPOSE_ENV_FILES=".env"

# 3. Validate local-core
echo "--- Testing Environment: local-core ---"
export COMPOSE_PROFILES=""
if docker compose -p dtk --env-file .env -f docker/compose.yml config --format json > rendered_core.json 2>&1; then
    pass "local-core renders valid Compose YAML"
else
    fail "local-core config rendering failed"
fi

CORE_SERVICES=$(docker compose -p dtk --env-file .env -f docker/compose.yml config --services)
for s in api postgres redis worker migrate; do
    if echo "${CORE_SERVICES}" | grep -qw "${s}"; then
        pass "local-core activates '${s}'"
    else
        fail "local-core missing active service '${s}'"
    fi
done

for s in browser-rpc downloader; do
    if echo "${CORE_SERVICES}" | grep -qw "${s}"; then
        fail "local-core unexpectedly activates sidecar '${s}'"
    else
        pass "local-core excludes sidecar '${s}' from active set"
    fi
done

if [[ -f ".env" ]]; then
    set -a; source .env; set +a
fi
TARGET_BIND_PORT="${DTK_BIND_PORT:-8000}"
export TARGET_BIND_PORT
"${PYTHON_BIN}" -c '
import json, os, sys
with open("rendered_core.json") as f: c = json.load(f)
svcs = c.get("services", {})
api_ports = svcs["api"].get("ports", [])
port = os.environ.get("TARGET_BIND_PORT", "8000")
assert any(str(p.get("published", "")) == port and p.get("host_ip") == "127.0.0.1" for p in api_ports), f"local-core missing 127.0.0.1:{port}"
print(f"  [PASS] local-core loopback host port verified (127.0.0.1:{port})")
'

# 4. Validate local-full
echo "--- Testing Environment: local-full ---"
export COMPOSE_PROFILES="browser,downloader"
if docker compose -p dtk --env-file .env -f docker/compose.yml config --format json > rendered_full.json 2>&1; then
    pass "local-full renders valid Compose YAML"
else
    fail "local-full config rendering failed"
fi

FULL_SERVICES=$(docker compose -p dtk --env-file .env --profile browser --profile downloader -f docker/compose.yml config --services)
for s in browser-rpc downloader; do
    if echo "${FULL_SERVICES}" | grep -qw "${s}"; then
        pass "local-full activates sidecar '${s}'"
    else
        fail "local-full missing active sidecar '${s}'"
    fi
done

"${PYTHON_BIN}" -c '
import json, sys
with open("rendered_full.json") as f: c = json.load(f)
svcs = c.get("services", {})
for s in ["postgres", "redis", "browser-rpc", "downloader"]:
    assert not svcs[s].get("ports"), f"{s} illegally has published ports in local-full"
print("  [PASS] local-full internal services have zero published ports")
'

# 5. Validate local-proxy
echo "--- Testing Environment: local-proxy ---"
if docker compose -p dtk --env-file .env -f docker/compose.yml -f compose.local-proxy.yml config --format json > rendered_lproxy.json 2>&1; then
    pass "local-proxy renders valid Compose YAML"
else
    fail "local-proxy config rendering failed"
fi

"${PYTHON_BIN}" -c '
import json, sys
with open("rendered_lproxy.json") as f: c = json.load(f)
svcs = c.get("services", {})
api_nets = svcs["api"].get("networks", {})
assert "dtk-proxy-local" in api_nets, "api missing dtk-proxy-local network"
for s in ["postgres", "redis", "browser-rpc", "downloader"]:
    assert "dtk-proxy-local" not in svcs[s].get("networks", {}), f"{s} illegally joined dtk-proxy-local"
print("  [PASS] local-proxy network isolation verified")
'

# 6. Validate production
echo "--- Testing Environment: production ---"
if docker compose -p dtk --env-file .env -f docker/compose.yml -f compose.production.yml config --format json > rendered_prod.json 2>&1; then
    pass "production renders valid Compose YAML"
else
    fail "production config rendering failed"
fi

"${PYTHON_BIN}" -c '
import json, sys
with open("rendered_prod.json") as f: c = json.load(f)
svcs = c.get("services", {})
api = svcs["api"]

# Check ports: !reset [] - API MUST HAVE NO HOST PORTS
assert not api.get("ports"), "SECURITY VIOLATION: production api still has published host ports!"
print("  [PASS] production api host ports = none (!reset [] validated)")

# Check networks
assert "proxy" in api.get("networks", {}), "production api missing proxy network"
for s in ["postgres", "redis", "browser-rpc", "downloader"]:
    assert "proxy" not in svcs[s].get("networks", {}), f"{s} illegally joined proxy"
print("  [PASS] production proxy network boundary strictly enforced")

# Check labels
labels = api.get("labels", {})
assert labels.get("traefik.http.services.dtk.loadbalancer.server.port") == "8000", "Traefik target port 8000 missing"
assert "authentik" not in str(labels).lower(), "Found unwanted Authentik middleware"
assert "traefik-seccors" not in str(labels).lower(), "Found unwanted external CORS middleware"
print("  [PASS] production Traefik labels and middleware absence verified")
'

echo "=========================================================="
if [[ ${FAILED} -eq 0 ]]; then
    echo " Static test suite — Bash: ALL PASS"
    echo "=========================================================="
    exit 0
else
    echo " Static test suite — Bash: ${FAILED} CHECKS FAILED"
    echo "=========================================================="
    exit 1
fi
