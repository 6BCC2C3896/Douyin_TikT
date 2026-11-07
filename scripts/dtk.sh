#!/usr/bin/env bash
# ==============================================================================
# Unified Docker Compose Wrapper for DTK (Douyin_TikTok_Download_API)
# Environments: local-core | local-full | local-proxy | production
# ==============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DTK_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
cd "${DTK_ROOT}"

usage() {
    cat <<EOF
Usage: ./scripts/dtk.sh <environment> <command> [options...]

Environments:
  local-core   Core stack without sidecars (postgres, redis, migrate, api, worker)
  local-full   Full stack with sidecars enabled (browser, downloader profiles)
  local-proxy  Full stack integrated with local Traefik fixture (dtk-proxy-local)
  production   Production stack behind central Traefik v3.5 (ports: !reset [])

Commands:
  config       Render merged Compose configuration for environment
  pull         Pull published images (api, worker, migrate, downloader)
  build        Build repository images (browser-rpc)
  migrate      Run database schema migrations
  up           Start environment containers (-d by default)
  down         Stop and remove environment containers
  restart      Restart environment containers
  ps           List container status
  logs         Follow container logs
  verify       Run environment-specific verification suite
  diagnose     Run 'dtk diagnose' inside the API container
  version      Show application version and release tuple
  backup-app   Create DTK logical application backup
  backup-db    Create PostgreSQL/TimescaleDB dump with metadata manifest
  backup-all   Create both logical and database backups with manifest
  restore-drill Run isolated restore drill into temporary sandbox
  feature-status Report deployment feature-readiness and capabilities
  configure-research Apply research storage ceilings and download settings
  import-identity Securely import authenticated cookie jar into pool
  research-smoke Run metadata discovery pipeline and produce research NDJSON
  local-release-candidate Run all test suites and print a release-candidate summary
EOF
    exit 1
}

ENV_NAME="${1:-}"
case "${ENV_NAME}" in
    local-core|local-full|local-proxy|production)
        ;;
    *)
        echo "ERROR: First argument must be one of: local-core, local-full, local-proxy, production" >&2
        usage
        ;;
esac
shift

COMMAND="${1:-}"
if [[ -z "${COMMAND}" ]]; then
    echo "ERROR: Missing command." >&2
    usage
fi
shift

# Load canonical release tuple
VERSION_ENV="${DTK_ROOT}/deploy/version.env"
if [[ -f "${VERSION_ENV}" ]]; then
    # shellcheck disable=SC1090
    set -a; source "${VERSION_ENV}"; set +a
fi

# Load deployment environment
ENV_FILE="${DTK_ROOT}/.env"
if [[ ! -f "${ENV_FILE}" ]]; then
    echo "ERROR: ${ENV_FILE} not found. Run './scripts/init-secrets.sh' first." >&2
    exit 1
fi
export COMPOSE_ENV_FILES=".env"

# Environment compose file configuration
COMPOSE_FILES=("-f" "docker/compose.yml")

HOST_OVERRIDE="${DTK_HOST_OVERRIDE:-compose.host.yml}"
if [[ -f "${DTK_ROOT}/${HOST_OVERRIDE}" ]]; then
    COMPOSE_FILES+=("-f" "${HOST_OVERRIDE}")
fi

case "${ENV_NAME}" in
    local-core)
        export COMPOSE_PROFILES=""
        ;;
    local-full)
        export COMPOSE_PROFILES="browser,downloader"
        ;;
    local-proxy)
        export COMPOSE_PROFILES="browser,downloader"
        COMPOSE_FILES+=("-f" "compose.local-proxy.yml")
        ;;
    production)
        export COMPOSE_PROFILES="browser,downloader"
        COMPOSE_FILES+=("-f" "compose.production.yml")
        ;;
esac

run_compose() {
    docker compose -p dtk --env-file .env "${COMPOSE_FILES[@]}" "$@"
}

ensure_proxy_network() {
    local net="$1"
    if ! docker network inspect "${net}" >/dev/null 2>&1; then
        echo "Creating external network '${net}'..."
        docker network create "${net}" >/dev/null
    fi
}

case "${COMMAND}" in
    config)
        run_compose config "$@"
        ;;
    pull)
        echo "Pulling published images (${DTK_IMAGE_TAG})..."
        run_compose pull api worker migrate downloader "$@"
        ;;
    build)
        echo "Building repository images (browser-rpc)..."
        run_compose build browser-rpc "$@"
        ;;
    migrate)
        echo "Ensuring postgres is healthy before migrations..."
        run_compose up -d postgres
        echo "Running database schema migrations..."
        run_compose up migrate "$@"
        ;;
    up)
        if [[ "${ENV_NAME}" == "local-proxy" ]]; then
            ensure_proxy_network "dtk-proxy-local"
            # Ensure local Traefik container is running
            docker compose -f deploy/local-traefik/compose.yml up -d
        fi
        echo "Starting DTK [Environment: ${ENV_NAME}]..."
        run_compose up -d "$@"
        ;;
    down)
        echo "Stopping DTK [Environment: ${ENV_NAME}]..."
        run_compose down "$@"
        if [[ "${ENV_NAME}" == "local-proxy" ]]; then
            docker compose -f deploy/local-traefik/compose.yml down 2>/dev/null || true
        fi
        ;;
    restart)
        run_compose restart "$@"
        ;;
    ps)
        run_compose ps "$@"
        ;;
    logs)
        run_compose logs "$@"
        ;;
    verify)
        case "${ENV_NAME}" in
            local-core)
                "${SCRIPT_DIR}/verify-local-core.sh" "$@"
                ;;
            local-full)
                "${SCRIPT_DIR}/verify-local-full.sh" "$@"
                ;;
            local-proxy)
                "${SCRIPT_DIR}/verify-local-proxy.sh" "$@"
                ;;
            production)
                "${SCRIPT_DIR}/verify-production.sh" "$@"
                ;;
        esac
        ;;
    diagnose)
        run_compose exec api dtk diagnose "$@"
        ;;
    version)
        echo "Canonical Release Definition:"
        cat "${VERSION_ENV}"
        echo ""
        echo "Container Application Version:"
        run_compose exec api dtk --version 2>/dev/null || echo "(API container not running)"
        ;;
    backup-app)
        echo "Creating DTK logical application backup..."
        run_compose exec api dtk backup create "$@"
        ;;
    backup-db)
        "${SCRIPT_DIR}/backup-db.sh" "$@"
        ;;
    backup-all)
        echo "--- 1. Creating logical app backup ---"
        run_compose exec api dtk backup create "$@"
        echo "--- 2. Creating database dump & recovery manifest ---"
        "${SCRIPT_DIR}/backup-db.sh" "$@"
        ;;
    restore-drill)
        "${SCRIPT_DIR}/restore-drill.sh" "$@"
        ;;
    feature-status)
        "${SCRIPT_DIR}/feature-status.sh" "$@"
        ;;
    configure-research)
        "${SCRIPT_DIR}/configure-research.sh" "$@"
        ;;
    import-identity)
        "${SCRIPT_DIR}/import-identity.sh" "$@"
        ;;
    research-smoke)
        "${SCRIPT_DIR}/research-smoke.sh" "$@"
        ;;
    local-release-candidate)
        "${SCRIPT_DIR}/local-release-candidate.sh" "$@"
        ;;
    *)
        echo "Unknown command: ${COMMAND}" >&2
        usage
        ;;
esac
