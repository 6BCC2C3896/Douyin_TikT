# Local Traefik Integration Testing Fixture

This fixture allows end-to-end integration testing of Traefik v3.5 reverse proxying into DTK without needing external DNS, Cloudflare API keys, or TLS certificates.

## Architecture

- **Proxy Version**: Traefik v3.5 (identical to production)
- **External Network**: `dtk-proxy-local`
- **HTTP Entrypoint**: `127.0.0.1:${DTK_LOCAL_TRAEFIK_PORT:-8088}`
- **HTTPS Entrypoint**: `127.0.0.1:${DTK_LOCAL_TRAEFIK_HTTPS_PORT:-8443}`
- **Dashboard / API**: `127.0.0.1:${DTK_LOCAL_TRAEFIK_DASHBOARD_PORT:-8089}`
- **Target Host**: `dtk.localhost`

## Usage via DTK CLI Wrapper

```bash
# PowerShell
pwsh scripts/dtk.ps1 local-proxy up
pwsh scripts/dtk.ps1 local-proxy verify
pwsh scripts/dtk.ps1 local-proxy down

# Bash
bash scripts/dtk.sh local-proxy up
bash scripts/dtk.sh local-proxy verify
bash scripts/dtk.sh local-proxy down
```

## Manual Verification

```bash
# Direct API loopback check
curl http://127.0.0.1:8000/readyz

# Proxied Traefik check
curl -H "Host: dtk.localhost" http://127.0.0.1:8088/readyz
```
Expected response: `HTTP 200` with `{"status":"ok", ...}`
