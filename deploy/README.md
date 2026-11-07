# DTK Deployment Architecture & Topologies

This directory contains deployment fixtures, architecture specifications, and network integration guidelines for Douyin_TikTok_Download_API (DTK) v5.1.10.

## Container Topology & Network Boundaries

```
[ Internet / Clients ]
         │ (HTTPS / 443)
         ▼
 ┌───────────────┐
 │ Traefik v3.5  │ (External Reverse Proxy)
 └───────┬───────┘
         │ (Internal Docker Network: 'proxy')
         ▼
 ┌────────────────────────────────────────────────────────┐
 │                      api:8000                          │
 │  (Networks: data, edge, compute, proxy)                │
 │  (Published Host Ingress: 127.0.0.1:8000)              │
 └───┬───────────────────────────────┬───────────────────┬┘
     │                               │                   │
     │ 'data' network (Internal)     │ 'edge' network    │ 'compute' (Internal)
     ▼                               ▼                   ▼
┌───────────┐ ┌─────────┐      ┌─────────────┐     ┌──────────────┐
│ postgres  │ │  redis  │      │ browser-rpc │     │ (transcriber)│
│ (port: -) │ │(port: -)│      │ (port: -)   │     │ (disabled)   │
└───────────┘ └─────────┘      └──────┬──────┘     └──────────────┘
                                      │
                               ┌──────┴──────┐
                               │ downloader  │
                               │ (port: -)   │
                               └─────────────┘
```

### Security Invariants
1. **Zero Upstream Modifications**: Upstream `docker/compose.yml` remains 100% pristine.
2. **Network Isolation**: PostgreSQL, Redis, Browser-RPC, and Downloader are strictly isolated and never join the `proxy` network.
3. **No Database Host Exposure**: Neither PostgreSQL nor Redis publishes ports to the host interface.
4. **Diagnostic Loopback**: `127.0.0.1:8000` remains published on the host for out-of-band triage and local developer testing.
5. **No Middleware Collision**: Authentik and NocoDB CORS middlewares are decoupled from DTK to preserve native authentication and machine API access.
