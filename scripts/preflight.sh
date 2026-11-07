#!/usr/bin/env bash
# ==============================================================================
# Preflight Verification for DTK Deployment
# Usage: ./scripts/preflight.sh [local-core|local-full|local-proxy|production]
# ==============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DTK_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
cd "${DTK_ROOT}"

ENV_NAME="${1:-production}"
echo "=========================================================="
echo " Running DTK Preflight Checks [Environment: ${ENV_NAME}]"
echo "=========================================================="

FAILED=0
pass() { echo "  [PASS] $1"; }
fail() { echo "  [FAIL] $1" >&2; FAILED=$((FAILED + 1)); }
warn() { echo "  [WARN] $1" >&2; }

# 1. Load canonical release tuple
VERSION_ENV="${DTK_ROOT}/deploy/version.env"
if [[ -f "${VERSION_ENV}" ]]; then
    # shellcheck disable=SC1090
    set -a; source "${VERSION_ENV}"; set +a
    pass "Loaded canonical release definition (${DTK_RELEASE_TAG})"
else
    fail "deploy/version.env missing!"
fi

# 2. Docker availability & Compose version
if command -v docker >/dev/null 2>&1 && docker info >/dev/null 2>&1; then
    pass "Docker daemon is reachable"
else
    fail "Docker daemon is not running or current user lacks permissions"
fi

if docker compose version >/dev/null 2>&1; then
    COMPOSE_VER=$(docker compose version --short 2>/dev/null || docker compose version | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | head -1)
    pass "Docker Compose is installed (version ${COMPOSE_VER})"
else
    fail "Docker Compose v2 is not installed"
fi

# 3. Release tuple assertions
if [[ -d ".git" ]]; then
    GIT_TAG=$(git describe --tags --exact-match 2>/dev/null || git describe --tags 2>/dev/null || echo "unknown")
    GIT_COMMIT=$(git rev-parse HEAD 2>/dev/null || echo "unknown")

    if [[ "${GIT_TAG}" == "${DTK_RELEASE_TAG}"* ]]; then
        pass "Git tag matches release definition: ${GIT_TAG}"
    else
        fail "Git tag mismatch: current='${GIT_TAG}', expected='${DTK_RELEASE_TAG}'"
    fi

    if [[ "${GIT_COMMIT}" == "${DTK_RELEASE_COMMIT}"* ]]; then
        pass "Git HEAD commit matches canonical release: ${GIT_COMMIT:0:12}"
    else
        fail "Git commit mismatch: current='${GIT_COMMIT}', expected='${DTK_RELEASE_COMMIT}'"
    fi
else
    warn ".git directory absent; skipping strict Git SHA assertion"
fi

# 4. Environment configuration (.env)
ENV_FILE="${DTK_ROOT}/.env"
if [[ -f "${ENV_FILE}" ]]; then
    pass ".env file exists"
    # shellcheck disable=SC1090
    set -a; source "${ENV_FILE}"; set +a

    if [[ -n "${DTK_SECRET_KEY:-}" && ${#DTK_SECRET_KEY} -ge 32 ]]; then
        pass "DTK_SECRET_KEY is configured (length ${#DTK_SECRET_KEY})"
    else
        fail "DTK_SECRET_KEY is empty or shorter than 32 characters"
    fi

    if [[ -n "${POSTGRES_PASSWORD:-}" ]]; then pass "POSTGRES_PASSWORD is set"; else fail "POSTGRES_PASSWORD is missing"; fi
    if [[ -n "${REDIS_PASSWORD:-}" ]]; then pass "REDIS_PASSWORD is set"; else fail "REDIS_PASSWORD is missing"; fi
    if [[ -n "${DTK_DOWNLOADER_TOKEN:-}" ]]; then pass "DTK_DOWNLOADER_TOKEN is set"; else fail "DTK_DOWNLOADER_TOKEN is missing"; fi

    if [[ "${DTK_IMAGE_TAG:-}" == "${DTK_RELEASE_COMMIT}"* || "${DTK_IMAGE_TAG:-}" == "sha-${DTK_RELEASE_COMMIT}"* ]]; then
        pass "DTK_IMAGE_TAG is pinned to immutable commit SHA: ${DTK_IMAGE_TAG}"
    else
        fail "DTK_IMAGE_TAG is '${DTK_IMAGE_TAG:-}', expected immutable SHA 'sha-${DTK_RELEASE_COMMIT}'"
    fi
else
    fail ".env file is missing. Run ./scripts/init-secrets.sh first."
fi

# 5. Diagnostic Port check (local modes only)
if [[ "${ENV_NAME}" != "production" ]]; then
    BIND_PORT="${DTK_BIND_PORT:-8000}"
    BIND_HOST="${DTK_BIND_HOST:-127.0.0.1}"
    if command -v nc >/dev/null 2>&1; then
        if nc -z "${BIND_HOST}" "${BIND_PORT}" 2>/dev/null; then
            warn "Diagnostic port ${BIND_HOST}:${BIND_PORT} is currently occupied"
        else
            pass "Diagnostic port ${BIND_HOST}:${BIND_PORT} is free"
        fi
    fi
fi

# 6. Proxy & Ingress Preflight (local-proxy and production)
if [[ "${ENV_NAME}" == "local-proxy" ]]; then
    LOCAL_NET="dtk-proxy-local"
    if ! docker network inspect "${LOCAL_NET}" >/dev/null 2>&1; then
        warn "Local proxy network '${LOCAL_NET}' will be created on start"
    else
        pass "Local proxy network '${LOCAL_NET}' exists"
    fi
elif [[ "${ENV_NAME}" == "production" ]]; then
    PROXY_NET="${DTK_PROXY_NETWORK:-proxy}"
    if docker network inspect "${PROXY_NET}" >/dev/null 2>&1; then
        pass "External Traefik network '${PROXY_NET}' exists"
    else
        fail "External network '${PROXY_NET}' does not exist"
    fi

    if [[ -n "${DTK_DOMAIN:-}" && "${DTK_DOMAIN}" != "dtk.example.com" ]]; then
        pass "DTK_DOMAIN is configured: ${DTK_DOMAIN}"
    else
        fail "DTK_DOMAIN is empty or placeholder"
    fi

    if [[ -z "${DTK_FORWARDED_ALLOW_IPS:-}" ]]; then
        fail "DTK_FORWARDED_ALLOW_IPS is unset"
    elif [[ "${DTK_FORWARDED_ALLOW_IPS}" == "*" ]]; then
        fail "SECURITY FAILURE: DTK_FORWARDED_ALLOW_IPS is wildcard '*'! Rejecting insecure configuration."
    else
        pass "DTK_FORWARDED_ALLOW_IPS is restricted: ${DTK_FORWARDED_ALLOW_IPS}"
    fi
fi

echo "=========================================================="
if [[ ${FAILED} -eq 0 ]]; then
    echo " Preflight Status: ALL CHECKS PASSED"
    echo "=========================================================="
    exit 0
else
    echo " Preflight Status: ${FAILED} CHECKS FAILED"
    echo "=========================================================="
    exit 1
fi
