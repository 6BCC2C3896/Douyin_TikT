#!/usr/bin/env bash
# ==============================================================================
# Generate secure bootstrap secrets for DTK deployment (Idempotent)
# ==============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DTK_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
ENV_FILE="${DTK_ROOT}/.env"
EXAMPLE_FILE="${DTK_ROOT}/.env.deploy.example"
VERSION_ENV="${DTK_ROOT}/deploy/version.env"

FORCE=false
for arg in "$@"; do
    if [[ "${arg}" == "--force" || "${arg}" == "-f" ]]; then
        FORCE=true
    fi
done

if [[ -f "${ENV_FILE}" && "${FORCE}" != "true" ]]; then
    echo "ERROR: ${ENV_FILE} already exists." >&2
    echo "Refusing to overwrite existing secrets. Pass --force to regenerate." >&2
    echo "WARNING: Rotating DTK_SECRET_KEY against an existing database invalidates stored identity credentials!" >&2
    exit 1
fi

if [[ ! -f "${EXAMPLE_FILE}" ]]; then
    echo "ERROR: Template file ${EXAMPLE_FILE} not found." >&2
    exit 1
fi

if [[ -f "${VERSION_ENV}" ]]; then
    # Load canonical image tags
    # shellcheck disable=SC1090
    set -a; source "${VERSION_ENV}"; set +a
fi

echo "Generating cryptographic secrets for DTK deployment..."

generate_base64_secret() {
    if command -v openssl >/dev/null 2>&1; then
        openssl rand -base64 48 | tr -d '\r\n'
    else
        head -c 48 /dev/urandom | base64 | tr -d '\r\n'
    fi
}

generate_hex_secret() {
    if command -v openssl >/dev/null 2>&1; then
        openssl rand -hex 24 | tr -d '\r\n'
    else
        head -c 24 /dev/urandom | xxd -p -c 24 | tr -d '\r\n'
    fi
}

SECRET_KEY="$(generate_base64_secret)"
PG_PASS="$(generate_hex_secret)"
REDIS_PASS="$(generate_hex_secret)"
DL_TOKEN="$(generate_hex_secret)"

cp "${EXAMPLE_FILE}" "${ENV_FILE}"

# Materialize secrets & version pins directly into .env
if [[ "$OSTYPE" == "darwin"* ]]; then
    sed -i '' "s|^DTK_SECRET_KEY=.*|DTK_SECRET_KEY=${SECRET_KEY}|" "${ENV_FILE}"
    sed -i '' "s|^POSTGRES_PASSWORD=.*|POSTGRES_PASSWORD=${PG_PASS}|" "${ENV_FILE}"
    sed -i '' "s|^REDIS_PASSWORD=.*|REDIS_PASSWORD=${REDIS_PASS}|" "${ENV_FILE}"
    sed -i '' "s|^DTK_DOWNLOADER_TOKEN=.*|DTK_DOWNLOADER_TOKEN=${DL_TOKEN}|" "${ENV_FILE}"
    sed -i '' "s|^DTK_DATABASE_URL=.*|DTK_DATABASE_URL=postgresql+asyncpg://dtk:${PG_PASS}@postgres:5432/dtk|" "${ENV_FILE}"
    sed -i '' "s|^DTK_REDIS_URL=.*|DTK_REDIS_URL=redis://:${REDIS_PASS}@redis:6379/0|" "${ENV_FILE}"
    if [[ -n "${DTK_IMAGE_TAG:-}" ]]; then
        sed -i '' "s|^DTK_IMAGE_TAG=.*|DTK_IMAGE_TAG=${DTK_IMAGE_TAG}|" "${ENV_FILE}"
    fi
else
    sed -i "s|^DTK_SECRET_KEY=.*|DTK_SECRET_KEY=${SECRET_KEY}|" "${ENV_FILE}"
    sed -i "s|^POSTGRES_PASSWORD=.*|POSTGRES_PASSWORD=${PG_PASS}|" "${ENV_FILE}"
    sed -i "s|^REDIS_PASSWORD=.*|REDIS_PASSWORD=${REDIS_PASS}|" "${ENV_FILE}"
    sed -i "s|^DTK_DOWNLOADER_TOKEN=.*|DTK_DOWNLOADER_TOKEN=${DL_TOKEN}|" "${ENV_FILE}"
    sed -i "s|^DTK_DATABASE_URL=.*|DTK_DATABASE_URL=postgresql+asyncpg://dtk:${PG_PASS}@postgres:5432/dtk|" "${ENV_FILE}"
    sed -i "s|^DTK_REDIS_URL=.*|DTK_REDIS_URL=redis://:${REDIS_PASS}@redis:6379/0|" "${ENV_FILE}"
    if [[ -n "${DTK_IMAGE_TAG:-}" ]]; then
        sed -i "s|^DTK_IMAGE_TAG=.*|DTK_IMAGE_TAG=${DTK_IMAGE_TAG}|" "${ENV_FILE}"
    fi
fi

chmod 600 "${ENV_FILE}" 2>/dev/null || true

echo "Successfully materialized secrets into ${ENV_FILE}."
echo "File permissions set to 600. Keep this file safe and never commit to version control."
