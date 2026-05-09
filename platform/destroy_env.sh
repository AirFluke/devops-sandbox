#!/usr/bin/env bash
set -euo pipefail

# ─── Usage ────────────────────────────────────────────────────────────────────
usage() {
  echo "Usage: $0 <env-id>"
  exit 1
}

[[ $# -lt 1 ]] && usage
ENV_ID="$1"

# ─── Resolve paths ────────────────────────────────────────────────────────────
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
ENVS_DIR="$ROOT_DIR/envs"
LOGS_DIR="$ROOT_DIR/logs"
NGINX_CONF_DIR="$ROOT_DIR/nginx/conf.d"

STATE_FILE="$ENVS_DIR/$ENV_ID.json"
NGINX_CONF="$NGINX_CONF_DIR/$ENV_ID.conf"
LOG_DIR="$LOGS_DIR/$ENV_ID"
ARCHIVE_DIR="$LOGS_DIR/archived/$ENV_ID"

if [[ ! -f "$STATE_FILE" ]]; then
  echo "ERROR: No state file found for env '$ENV_ID'" >&2
  exit 1
fi

# ─── Read state ───────────────────────────────────────────────────────────────
CONTAINER=$(python3 -c "import json,sys; d=json.load(open('$STATE_FILE')); print(d.get('container',''))")
NETWORK=$(python3 -c "import json,sys; d=json.load(open('$STATE_FILE')); print(d.get('network',''))")
LOG_PID=$(python3 -c "import json,sys; d=json.load(open('$STATE_FILE')); print(d.get('log_pid',''))")

echo "[$(date -u +"%Y-%m-%dT%H:%M:%SZ")] Destroying environment: $ENV_ID"

# ─── Kill log-shipping process ────────────────────────────────────────────────
if [[ -n "$LOG_PID" ]] && kill -0 "$LOG_PID" 2>/dev/null; then
  kill "$LOG_PID" 2>/dev/null || true
  echo "  ✓ Log shipping stopped (PID $LOG_PID)"
fi

# ─── Stop & remove labeled containers ────────────────────────────────────────
CONTAINERS=$(docker ps -a --filter "label=sandbox.env=$ENV_ID" --format "{{.ID}}" 2>/dev/null || true)
if [[ -n "$CONTAINERS" ]]; then
  echo "$CONTAINERS" | xargs -r docker rm -f > /dev/null 2>&1 || true
  echo "  ✓ Containers removed"
else
  echo "  ℹ No containers found for $ENV_ID"
fi

# ─── Disconnect Nginx from env network ───────────────────────────────────────
if [[ -n "$NETWORK" ]]; then
  docker network disconnect "$NETWORK" sandbox-nginx 2>/dev/null || true
fi

# ─── Remove Docker network ────────────────────────────────────────────────────
if [[ -n "$NETWORK" ]] && docker network ls --format "{{.Name}}" | grep -q "^$NETWORK$"; then
  docker network rm "$NETWORK" > /dev/null 2>&1 || true
  echo "  ✓ Network removed: $NETWORK"
fi

# ─── Delete Nginx config and reload ──────────────────────────────────────────
if [[ -f "$NGINX_CONF" ]]; then
  rm -f "$NGINX_CONF"
  echo "  ✓ Nginx config deleted"
fi

if docker ps --format '{{.Names}}' | grep -q "^sandbox-nginx$"; then
  docker exec sandbox-nginx nginx -s reload 2>/dev/null && echo "  ✓ Nginx reloaded" || echo "  ⚠ Nginx reload failed (non-fatal)"
fi

# ─── Archive logs ─────────────────────────────────────────────────────────────
mkdir -p "$ARCHIVE_DIR"
if [[ -d "$LOG_DIR" ]] && [[ -n "$(ls -A "$LOG_DIR" 2>/dev/null)" ]]; then
  cp -r "$LOG_DIR/." "$ARCHIVE_DIR/"
  rm -rf "$LOG_DIR"
  echo "  ✓ Logs archived to $ARCHIVE_DIR"
fi

# ─── Delete state file ────────────────────────────────────────────────────────
rm -f "$STATE_FILE"
echo "  ✓ State file deleted"

echo ""
echo "  ✅ Environment $ENV_ID destroyed successfully."
