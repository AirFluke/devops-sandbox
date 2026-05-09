#!/usr/bin/env bash
set -euo pipefail

# ─── Usage ────────────────────────────────────────────────────────────────────
usage() {
  echo "Usage: $0 --name <name> [--ttl <seconds>] [--port <port>]"
  echo "  --name  Environment name (alphanumeric + hyphens)"
  echo "  --ttl   Time-to-live in seconds (default: 1800 = 30 min)"
  echo "  --port  Host port to expose (auto-assigned if omitted)"
  exit 1
}

# ─── Defaults ─────────────────────────────────────────────────────────────────
ENV_NAME=""
TTL=1800
HOST_PORT=""

# ─── Parse Args ───────────────────────────────────────────────────────────────
while [[ $# -gt 0 ]]; do
  case "$1" in
    --name) ENV_NAME="$2"; shift 2 ;;
    --ttl)  TTL="$2";      shift 2 ;;
    --port) HOST_PORT="$2"; shift 2 ;;
    *) usage ;;
  esac
done

[[ -z "$ENV_NAME" ]] && usage

# ─── Resolve paths ────────────────────────────────────────────────────────────
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
ENVS_DIR="$ROOT_DIR/envs"
LOGS_DIR="$ROOT_DIR/logs"
NGINX_CONF_DIR="$ROOT_DIR/nginx/conf.d"

mkdir -p "$ENVS_DIR" "$LOGS_DIR/archived" "$NGINX_CONF_DIR"

# ─── Generate unique env ID ───────────────────────────────────────────────────
ENV_ID="env-$(echo "$ENV_NAME" | tr '[:upper:]' '[:lower:]' | tr -cs 'a-z0-9' '-' | sed 's/-*$//')-$(date +%s | tail -c 6)"
NETWORK_NAME="sandbox-net-$ENV_ID"
CONTAINER_NAME="sandbox-app-$ENV_ID"
LOG_DIR="$LOGS_DIR/$ENV_ID"
STATE_FILE="$ENVS_DIR/$ENV_ID.json"
NGINX_CONF="$NGINX_CONF_DIR/$ENV_ID.conf"

mkdir -p "$LOG_DIR"

# ─── Auto-assign port if not specified ────────────────────────────────────────
if [[ -z "$HOST_PORT" ]]; then
  HOST_PORT=$(python3 -c "
import socket, random
for _ in range(50):
    p = random.randint(8100, 8999)
    with socket.socket() as s:
        s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        if s.connect_ex(('127.0.0.1', p)) != 0:
            print(p); break
")
fi

CREATED_AT=$(date -u +%s)
EXPIRES_AT=$((CREATED_AT + TTL))

echo "[$(date -u +"%Y-%m-%dT%H:%M:%SZ")] Creating environment: $ENV_ID (name=$ENV_NAME, ttl=${TTL}s, port=$HOST_PORT)"

# ─── Create Docker network ────────────────────────────────────────────────────
docker network create "$NETWORK_NAME" \
  --label sandbox.env="$ENV_ID" \
  > /dev/null
echo "  ✓ Network created: $NETWORK_NAME"

# ─── Connect Nginx container to new network ───────────────────────────────────
if docker ps --format '{{.Names}}' | grep -q "^sandbox-nginx$"; then
  docker network connect "$NETWORK_NAME" sandbox-nginx 2>/dev/null || true
  echo "  ✓ Nginx connected to $NETWORK_NAME"
fi

# ─── Start app container ──────────────────────────────────────────────────────
docker run -d \
  --name "$CONTAINER_NAME" \
  --network "$NETWORK_NAME" \
  --label sandbox.env="$ENV_ID" \
  --label sandbox.name="$ENV_NAME" \
  -p "${HOST_PORT}:8080" \
  -e ENV_ID="$ENV_ID" \
  -e ENV_NAME="$ENV_NAME" \
  sandbox-app:latest \
  > /dev/null
echo "  ✓ Container started: $CONTAINER_NAME (port $HOST_PORT)"

# ─── Write Nginx config ───────────────────────────────────────────────────────
cat > "$NGINX_CONF" <<NGINXCONF
# Auto-generated for env: $ENV_ID
upstream ${ENV_ID}_backend {
    server ${CONTAINER_NAME}:8080;
}

server {
    listen 80;
    server_name ${ENV_ID}.sandbox.local;

    location / {
        proxy_pass http://${ENV_ID}_backend;
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_connect_timeout 5s;
        proxy_read_timeout 30s;
    }

    location /health {
        proxy_pass http://${ENV_ID}_backend/health;
        proxy_set_header Host \$host;
    }
}
NGINXCONF
echo "  ✓ Nginx config written: $NGINX_CONF"

# ─── Reload Nginx ─────────────────────────────────────────────────────────────
if docker ps --format '{{.Names}}' | grep -q "^sandbox-nginx$"; then
  docker exec sandbox-nginx nginx -s reload 2>/dev/null && echo "  ✓ Nginx reloaded" || echo "  ⚠ Nginx reload failed (non-fatal)"
fi

# ─── Start log shipping (Approach A) ──────────────────────────────────────────
docker logs -f "$CONTAINER_NAME" >> "$LOG_DIR/app.log" 2>&1 &
LOG_PID=$!
echo "  ✓ Log shipping started (PID $LOG_PID)"

# ─── Write state file atomically ──────────────────────────────────────────────
TEMP_STATE=$(mktemp)
cat > "$TEMP_STATE" <<STATE
{
  "id": "$ENV_ID",
  "name": "$ENV_NAME",
  "container": "$CONTAINER_NAME",
  "network": "$NETWORK_NAME",
  "host_port": $HOST_PORT,
  "created_at": $CREATED_AT,
  "expires_at": $EXPIRES_AT,
  "ttl": $TTL,
  "status": "running",
  "log_pid": $LOG_PID,
  "nginx_conf": "$NGINX_CONF"
}
STATE
mv "$TEMP_STATE" "$STATE_FILE"
echo "  ✓ State file written: $STATE_FILE"

# ─── Done ─────────────────────────────────────────────────────────────────────
echo ""
echo "╔══════════════════════════════════════════════════════════╗"
echo "  Environment Ready!"
echo "  ID:      $ENV_ID"
echo "  Name:    $ENV_NAME"
echo "  URL:     http://\$(hostname -I | awk '{print \$1}'):$HOST_PORT"
echo "  Host:    http://$ENV_ID.sandbox.local (via Nginx)"
echo "  TTL:     ${TTL}s (expires $(date -u -d "@$EXPIRES_AT" +"%Y-%m-%dT%H:%M:%SZ" 2>/dev/null || date -u -r "$EXPIRES_AT" +"%Y-%m-%dT%H:%M:%SZ" 2>/dev/null || echo "in ${TTL}s"))"
echo "╚══════════════════════════════════════════════════════════╝"
