# DevOps Sandbox Platform

A self-service platform for spinning up isolated temporary environments, deploying apps, simulating outages, monitoring health, and destroying everything — automatically or on demand. Think of it as a miniature internal Heroku with a chaos engineering toggle.

---

## Architecture

```
                        ┌─────────────────────────────────────────────┐
                        │              Linux VM (single host)          │
                        │                                              │
   Browser / curl       │  ┌──────────────┐    ┌───────────────────┐  │
   ───────────────►     │  │  sandbox-    │    │   sandbox-api     │  │
   :80                  │  │  nginx       │───►│   (Flask :5000)   │  │
                        │  │  (Nginx)     │    └────────┬──────────┘  │
                        │  └──────┬───────┘             │             │
                        │         │ per-env              │ wraps       │
                        │         │ proxy                │ shell       │
                        │         ▼                      │ scripts     │
                        │  ┌──────────────┐             ▼             │
                        │  │  env-abc123  │    ┌───────────────────┐  │
                        │  │  (Flask app) │    │ cleanup_daemon.sh │  │
                        │  │  :8101       │    │ (background loop) │  │
                        │  ├──────────────┤    └───────────────────┘  │
                        │  │  env-xyz456  │                            │
                        │  │  (Flask app) │    ┌───────────────────┐  │
                        │  │  :8102       │    │  health_poller.py │  │
                        │  └──────────────┘    │  (every 30s)      │  │
                        │                      └───────────────────┘  │
                        │  ┌────────────────────────────────────────┐ │
                        │  │  Docker Networks                       │ │
                        │  │  sandbox-platform  (core services)     │ │
                        │  │  sandbox-net-<env-id>  (per env)       │ │
                        │  └────────────────────────────────────────┘ │
                        └─────────────────────────────────────────────┘

  State:  envs/<env-id>.json     (atomic write, gitignored)
  Logs:   logs/<env-id>/app.log  (docker logs -f, gitignored)
          logs/<env-id>/health.log
  Nginx:  nginx/conf.d/<env-id>.conf  (auto-generated, reloaded on each change)
```

### Component Breakdown

| Component | Technology | Role |
|---|---|---|
| `sandbox-nginx` | Nginx 1.25-alpine | Front door; dynamic per-env routing |
| `sandbox-api` | Flask 3 + Docker SDK | REST control plane; wraps shell scripts |
| `sandbox-poller` | Python 3.11 | Health polling every 30s per active env |
| `cleanup_daemon.sh` | Bash (nohup) | TTL enforcement; calls destroy_env.sh |
| `create_env.sh` | Bash | Full env lifecycle: network → container → nginx → state |
| `destroy_env.sh` | Bash | Teardown: containers → network → nginx → archive |
| `simulate_outage.sh` | Bash | Chaos: crash / pause / network-isolate / recover |
| `sandbox-app` | Flask 3 | Demo app deployed into every environment |

### Networking Approach

Every environment gets its own **isolated Docker bridge network** (`sandbox-net-<env-id>`). The `sandbox-nginx` container is connected to _every_ env network so it can proxy to them by container name. The `sandbox-platform` network connects core services. This means:

- Environments are fully isolated from each other
- Nginx can reach all of them
- No host port conflicts (each env gets a unique port in 8100–8999)

---

## Prerequisites

- Docker ≥ 24 with Compose v2 (`docker compose`)
- Python 3.11+ (for the cleanup daemon; Bash scripts use it for JSON parsing)
- Bash 4+, `curl`, `make`

```bash
# Verify
docker --version && docker compose version && python3 --version
```

---

## Quick Start

From zero to first running environment in **4 commands**:

```bash
# 1. Clone and enter the repo
git clone https://github.com/<your-org>/devops-sandbox && cd devops-sandbox

# 2. Copy env config (edit if needed)
cp .env.example .env

# 3. Start the platform (builds images, starts Nginx + API + poller + daemon)
make up

# 4. Create your first environment
make create
# → prompts: name=myapp, TTL=1800
# → prints URL + TTL + env ID
```

That's it. Hit the printed URL. Done.

---

## Full Demo Walkthrough

### 1. Start the Platform

```bash
make up
```

Expected output:
```
Building sandbox-app image...
Building platform images...
[+] Running 3/3
 ✓ sandbox-nginx   Started
 ✓ sandbox-api     Started
 ✓ sandbox-poller  Started
Cleanup daemon PID: 12345

Platform is up!
  Nginx:  http://localhost:80
  API:    http://localhost:5000
```

### 2. Create an Environment

```bash
make create
# Environment name: demo
# TTL in seconds [1800]: 300
```

Or via API:
```bash
curl -X POST http://localhost:5000/envs \
  -H "Content-Type: application/json" \
  -d '{"name": "demo", "ttl": 300}'
```

Output includes the `env_id` (e.g. `env-demo-123456`).

### 3. Check Health

```bash
make health
```

```
  Environment Health Status
  ─────────────────────────────────────────────────
  env-demo-123456 | status=running | port=8101 | ttl_remaining=287s | last_check=HTTP 200 12.3ms
```

Or via API:
```bash
curl http://localhost:5000/envs/env-demo-123456/health
```

### 4. Simulate an Outage

```bash
# Crash the container
make simulate ENV=env-demo-123456 MODE=crash

# Watch health monitor catch it (within 90s)
make health
# → status=degraded after 3 consecutive failures

# Recover
make simulate ENV=env-demo-123456 MODE=recover
make health
# → status=running
```

Other modes:
```bash
make simulate ENV=env-demo-123456 MODE=pause    # docker pause
make simulate ENV=env-demo-123456 MODE=network  # disconnect from network
make simulate ENV=env-demo-123456 MODE=recover  # restore
make simulate ENV=env-demo-123456 MODE=stress   # CPU spike 60s
```

### 5. View Logs

```bash
make logs ENV=env-demo-123456
# → tails logs/env-demo-123456/app.log live
```

### 6. Destroy Manually

```bash
make destroy ENV=env-demo-123456
```

Or let it auto-destroy when TTL expires — the cleanup daemon checks every 60s and calls `destroy_env.sh` automatically.

### 7. Auto-Destroy

Nothing to do. Create with a short TTL (e.g. `--ttl 120`) and watch the daemon:

```bash
tail -f logs/cleanup.log
# [2026-05-09T10:00:01Z] Checked env-demo-123456: status=running, 45s remaining
# [2026-05-09T10:01:01Z] TTL expired for env-demo-123456. Destroying...
# [2026-05-09T10:01:03Z] Successfully destroyed env-demo-123456
```

### 8. Tear Down Everything

```bash
make down
```

---

## API Reference

Base URL: `http://localhost:5000`

| Method | Endpoint | Description |
|--------|----------|-------------|
| `GET` | `/health` | Platform API health check |
| `POST` | `/envs` | Create environment `{"name":"x","ttl":1800}` |
| `GET` | `/envs` | List all active envs + TTL remaining |
| `GET` | `/envs/:id` | Get single env state |
| `DELETE` | `/envs/:id` | Destroy environment |
| `GET` | `/envs/:id/logs?lines=100` | Last N lines of app.log |
| `GET` | `/envs/:id/health` | Last 10 health check records |
| `POST` | `/envs/:id/outage` | Trigger simulation `{"mode":"crash"}` |

### Examples

```bash
# List envs
curl http://localhost:5000/envs

# Create
curl -X POST http://localhost:5000/envs \
  -H "Content-Type: application/json" \
  -d '{"name":"test","ttl":600}'

# Destroy
curl -X DELETE http://localhost:5000/envs/env-test-123456

# Logs
curl http://localhost:5000/envs/env-test-123456/logs?lines=50

# Health
curl http://localhost:5000/envs/env-test-123456/health

# Outage
curl -X POST http://localhost:5000/envs/env-test-123456/outage \
  -H "Content-Type: application/json" \
  -d '{"mode":"pause"}'
```

---

## Makefile Targets

```
make up                         Start Nginx + API + poller + cleanup daemon
make down                       Stop everything, destroy all envs
make build                      Build Docker images only
make create                     Create new env (interactive prompt)
make destroy ENV=<id>           Destroy specific env
make logs    ENV=<id>           Tail app logs for env
make health                     Show all env health statuses
make simulate ENV=<id> MODE=<m> Run outage simulation
make status                     Show platform component status
make clean                      Wipe all state and logs (destructive)
make help                       Show help
```

---

## Log Shipping Approach

**Approach A** (simple): `docker logs -f $CONTAINER_ID >> logs/$ENV_ID/app.log &`

The PID is stored in `envs/$ENV_ID.json`. On destroy, the PID is killed before the container is removed — preventing zombie processes. On destroy, logs are archived to `logs/archived/$ENV_ID/`.

Query logs:
```bash
make logs ENV=env-abc123          # live tail
tail -100 logs/env-abc123/app.log # last 100 lines
```

---

## Known Limitations

1. **Single VM only** — no distributed state; `envs/*.json` is local filesystem
2. **Port range** — environments use ports 8100–8999; max ~900 concurrent envs
3. **No auth on API** — the control API has no authentication; add an API key or OAuth for production use
4. **Log PID on restart** — if the host reboots, log-shipping PIDs in state files will be stale; `destroy_env.sh` handles this gracefully (kills 0 check)
5. **Nginx reload lag** — `nginx -s reload` is graceful but there's a brief window (~100ms) where new routes aren't live
6. **stress mode** — requires `stress-ng` in the app container; falls back to a busy-loop if unavailable
7. **Cleanup daemon** — runs as a nohup background process, not a systemd unit; survives shell exit but not host reboot. Add a cron or systemd unit for production.

---

## File Structure

```
devops-sandbox/
├── platform/
│   ├── create_env.sh        # Environment creation
│   ├── destroy_env.sh       # Environment teardown
│   ├── cleanup_daemon.sh    # TTL auto-cleanup loop
│   ├── simulate_outage.sh   # Chaos engineering
│   └── api.py               # Flask control API
├── nginx/
│   ├── nginx.conf           # Main Nginx config
│   └── conf.d/              # Per-env configs (auto-generated, gitignored)
├── monitor/
│   └── health_poller.py     # 30s health polling
├── app/
│   ├── app.py               # Demo sandbox app (Flask)
│   └── Dockerfile           # App image
├── logs/                    # Runtime logs (gitignored)
├── envs/                    # State files (gitignored)
├── docker-compose.yml       # Core platform services
├── Dockerfile.api           # API container
├── Dockerfile.poller        # Poller container
├── Makefile                 # All make targets
├── .env.example             # Config template
├── .gitignore
└── README.md
```
