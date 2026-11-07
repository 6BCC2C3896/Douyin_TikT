# DTK (Douyin_TikTok_Download_API) v5.1.10 — Deployment & Operations Guide

This guide documents the enterprise local and production deployment architecture for **DTK (Douyin_TikTok_Download_API)** v5.1.10 within the Attention Economy infrastructure.

### Current Validation Status

```text
STATIC ARCHITECTURE:     PASS
LOCAL-CORE RUNTIME:      PASS
LOCAL-BROWSER (CLOAK):   PASS
LOCAL-TIKTOK-SMOKE:      PASS
LOCAL-RESTORE-DRILL:     PASS
LOCAL-DOWNLOADER-E2E:    PASS (cover.jpg confirmed; video.mp4 stale CDN = expected)
LOCAL-DISCOVERY:         PASS (search_users working; graph traversal verified)
LOCAL-SIGNED-IN-SEARCH:  NOT YET PROVEN (requires real TikTok session import)
LOCAL-MCP:               PASS (10 tools, streamable-HTTP 2024-11-05)
LOCAL-STREAMING:         PASS (NDJSON export + SSE streaming heartbeat)
LOCAL-PROXY:             PASS (7/7 Traefik v3.5 real traffic tests)
LOCAL-DEGRADATION:       PASS (browser-rpc & downloader stop/start recovery verified)
LOCAL RELEASE CANDIDATE: PASS
PRODUCTION CONFIGURATION: STATICALLY VALIDATED
PRODUCTION RUNTIME:      NOT DEPLOYED
```

> **LOCAL-SIGNED-IN-SEARCH** requires an authenticated TikTok identity.
> Run: `pwsh scripts/import-identity.ps1 -Platform tiktok -FromStdin`

---

## 1. Architectural Model & Invariants

```
                                [ Public Internet ]
                                         │ (HTTPS: 443)
                                         ▼
                                 ┌───────────────┐
                                 │ Traefik v3.5  │
                                 └───────┬───────┘
                                         │ (External Network: 'proxy')
                                         ▼
 ┌────────────────────────────────────────────────────────────────────────┐
 │                             api:8000                                   │
 │   - Networks: data, edge, compute, proxy (in production)               │
 │   - Host Binding: 127.0.0.1:${DTK_BIND_PORT} (Local only)              │
 │   - Production Ingress: ports: !reset [] (NO published host ports)     │
 │   - Traefik Router: Host(`${DTK_DOMAIN}`) -> container:8000            │
 └───┬───────────────────────────────┬───────────────────────────────────┬┘
     │                               │                                   │
     │ 'data' (Internal=true)        │ 'edge' (Bridge)                   │ 'compute' (Internal=true)
     ▼                               ▼                                   ▼
┌──────────────┐ ┌─────────────┐   ┌─────────────┐ ┌────────────┐      ┌─────────────┐
│   postgres   │ │    redis    │   │ browser-rpc │ │ downloader │      │ transcriber │
│ (TimescaleDB)│ │ (Alpine 8)  │   │(CloakBrowser│ │ (Sidecar)  │      │ (disabled)  │
│  (port: -)   │ │  (port: -)  │   │  (port: -)  │ │  (port: -) │      │             │
└──────────────┘ └─────────────┘   └─────────────┘ └────────────┘      └─────────────┘
```

### Core Invariants
1. **Zero Upstream Modifications**: Upstream `docker/compose.yml` remains 100% untouched. All extensions layer via `compose.production.yml`, `compose.local-proxy.yml`, and `compose.host.example.yml`.
2. **Canonical Version Pinning**: Version authority is centralized in `deploy/version.env` (`v5.1.10` / `sha-26299ef8649a12be82c3769b05b316fdeec8d40d`).
3. **Four Explicit Environments**:
   - `local-core`: Core services only (`postgres`, `redis`, `api`, `worker`, `migrate`). No sidecars.
   - `local-full`: Full stack with stealth `browser-rpc` and `downloader` sidecars.
   - `local-proxy`: Full stack integrated with isolated local Traefik test fixture (`dtk-proxy-local`).
   - `production`: Full stack behind production Traefik v3.5 on external `proxy` network.
4. **Production Host Port Policy**:
   - Production removes all host port bindings using Compose `ports: !reset []`.
   - Local environments bind diagnostic loopback `127.0.0.1:${DTK_BIND_PORT:-8000}`.
5. **Network Boundaries**:
   - `postgres` and `redis` never attach to `proxy` or expose host ports.
   - `browser-rpc` and `downloader` never attach to `proxy` or expose host ports.
   - Only `api` joins the reverse proxy ingress network.
6. **Authentication Decoupling**:
   - DTK provides native authentication, CSRF tokens, and security headers.
   - Machine API / MCP clients authenticate directly with native bearer tokens without Authentik forward-auth.

---

## 2. Canonical Version Tuple (`deploy/version.env`)

```env
DTK_RELEASE_TAG=v5.1.10
DTK_RELEASE_COMMIT=26299ef8649a12be82c3769b05b316fdeec8d40d
DTK_IMAGE_TAG=sha-26299ef8649a12be82c3769b05b316fdeec8d40d

DTK_IMAGE=evil0ctal/douyin_tiktok_download_api
DTK_DOWNLOADER_IMAGE=evil0ctal/douyin_tiktok_download_api-downloader
DTK_TRANSCRIBER_IMAGE=evil0ctal/douyin_tiktok_download_api-transcriber
```

Preflight scripts assert agreement between Git tags, commits, and image SHA tags.

---

## 3. Four Environments Overview

| Environment | Compose Layer | Active Profiles | Host Ports | Ingress Path |
| :--- | :--- | :--- | :--- | :--- |
| `local-core` | `docker/compose.yml` | None | `127.0.0.1:8000` | Direct Loopback |
| `local-full` | `docker/compose.yml` | `browser`, `downloader` | `127.0.0.1:8000` | Direct Loopback |
| `local-proxy` | `docker/compose.yml` + `compose.local-proxy.yml` | `browser`, `downloader` | `127.0.0.1:8000` + `127.0.0.1:8088` (Traefik) | Local Traefik (`dtk.localhost`) |
| `production` | `docker/compose.yml` + `compose.production.yml` | `browser`, `downloader` | **None** (`ports: !reset []`) | Production Traefik HTTPS (`${DTK_DOMAIN}`) |

---

## 4. Runbook: Environment Lifecycle Operations

All operations have 100% parity across Linux/macOS Bash (`scripts/dtk.sh`) and Windows PowerShell (`scripts/dtk.ps1`).

### Step 1: Initialize Secrets (Idempotent)
Generates cryptographically random keys and directly materializes database/Redis URLs:
```bash
# Bash
bash scripts/init-secrets.sh

# PowerShell
pwsh scripts/init-secrets.ps1
```
*Guarded: Aborts if `.env` exists unless `--force` is supplied, preventing accidental rotation of database encryption keys.*

### Step 2: Preflight Verification
```bash
# Bash
bash scripts/preflight.sh local-core
bash scripts/preflight.sh production

# PowerShell
pwsh scripts/preflight.ps1 local-core
pwsh scripts/preflight.ps1 production
```

### Step 3: Local-Core (Minimal Validation)
```bash
# Start core services (postgres, redis, api, worker)
pwsh scripts/dtk.ps1 local-core up
# or: bash scripts/dtk.sh local-core up

# Run automated local-core verification
pwsh scripts/dtk.ps1 local-core verify
```

### Step 4: Local-Full (Full Workload with Stealth Browser)
```bash
# Build CloakBrowser stealth container
pwsh scripts/dtk.ps1 local-full build

# Start full stack
pwsh scripts/dtk.ps1 local-full up

# Mint initial guest identity for platform testing
docker compose exec api dtk identity mint --platform tiktok

# Run automated verification suite
pwsh scripts/dtk.ps1 local-full verify
```

### Step 5: Local-Proxy (Local Traefik Integration Test)
```bash
# Start local Traefik fixture and proxy-attached DTK
pwsh scripts/dtk.ps1 local-proxy up

# Run local proxy verification (direct loopback + proxied ingress)
pwsh scripts/dtk.ps1 local-proxy verify
```

### Step 6: Production Deployment
1. Detect Traefik proxy subnet:
   ```bash
   bash scripts/detect-proxy-network.sh proxy
   ```
2. Configure `.env`:
   ```env
   DTK_DOMAIN=dtk.attentioneconomy.io
   DTK_PROXY_NETWORK=proxy
   TRAEFIK_CERTRESOLVER=myresolver
   DTK_FORWARDED_ALLOW_IPS=172.20.0.0/16
   ```
3. Run production preflight:
   ```bash
   bash scripts/preflight.sh production
   ```
4. Deploy and verify:
   ```bash
   bash scripts/dtk.sh production migrate
   bash scripts/dtk.sh production up
   bash scripts/dtk.sh production verify
   ```

---

## 5. Disaster Recovery & Backup Operations

### 1. Database & TimescaleDB Custom Dump
Generates a binary `pg_dump -Fc` archive alongside an immutable provenance JSON manifest (`timestamp`, `git tag`, `git commit`, `image SHA`, `PostgreSQL version`, `TimescaleDB version`, `dump size`):
```bash
# PowerShell
pwsh scripts/dtk.ps1 local-full backup-db

# Bash
bash scripts/dtk.sh local-full backup-db
```
Artifacts are stored in `backups/db/`.

### 2. Full Application Backup (Database + Logical Storage)
```bash
pwsh scripts/dtk.ps1 local-full backup-all
```

### 3. Automated Disaster Recovery Drill
Executes an isolated restoration test in a temporary `dtk-restore-drill` namespace on port 8099:
1. Spawns isolated clean TimescaleDB and Redis containers.
2. Drops and recreates clean database volume.
3. Restores custom dump via `pg_restore`.
4. Boots restored `api` and `worker` on isolated diagnostic port 8099.
5. Verifies database schema migrations (`0016`).
6. Executes `dtk diagnose` to assert cookie decryption and platform signing.
7. Automatically destroys drill namespace and volumes.

```bash
# PowerShell
pwsh scripts/restore-drill.ps1

# Bash
bash scripts/restore-drill.sh
```

---

## 6. Static Architecture Validation Suite

To verify Compose inheritance, service isolation, port reset behavior, and label boundaries statically:
```bash
# PowerShell
pwsh tests/test-compose-merge.ps1

# Bash
bash tests/test-compose-merge.sh
```

---

## 7. Production Troubleshooting Decision Tree

Since production has no published host ports (`ports: !reset []`), troubleshooting uses 3 distinct diagnostic layers:

```
                            [ Ingress Issue Detected ]
                                        │
                                        ▼
                  Layer 1: Inspect Container Health & Status
                           docker compose -p dtk ps
                                        │
                      ┌─────────────────┴─────────────────┐
                      ▼ (Unhealthy / Restarting)          ▼ (All Containers Healthy)
         ┌───────────────────────────────┐                │
         │ DTK Core / Dependency Failure │                ▼
         │ 1. docker compose logs api    │   Layer 2: Internal In-Container Probe
         │ 2. docker compose logs worker │   docker exec <api_cid> curl -s http://127.0.0.1:8000/readyz
         │ 3. Check DB/Redis status      │                │
         └───────────────────────────────┘    ┌───────────┴───────────┐
                                              ▼ (FAILS)               ▼ (200 OK)
                                ┌───────────────────────────┐         │
                                │ Internal Application Bug  │         ▼
                                │ 1. In-container diagnose: │   Layer 3: Public HTTPS Probe
                                │    dtk diagnose           │   curl -f https://${DTK_DOMAIN}/readyz
                                │ 2. Check DB connections   │         │
                                └───────────────────────────┘    ┌────┴────┐
                                                                 ▼ (FAILS) ▼ (200 OK)
                                                ┌──────────────────────┐   ┌───────────────────────────┐
                                                │ Traefik / Network /  │   │ Edge / Platform Issue     │
                                                │ DNS / TLS Failure    │   │ 1. Browser RPC reachability│
                                                │ 1. api in proxy net? │   │ 2. Downloader token       │
                                                │ 2. Traefik router    │   │ 3. Identity pool exhausted│
                                                │ 3. Cloudflare DNS/SSL│   │    (dtk identity list)    │
                                                └──────────────────────┘   └───────────────────────────┘
```
