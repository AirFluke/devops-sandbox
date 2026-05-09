#!/usr/bin/env bash
set -uo pipefail

# ─── Resolve paths ────────────────────────────────────────────────────────────
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
ENVS_DIR="$ROOT_DIR/envs"
LOGS_DIR="$ROOT_DIR/logs"
CLEANUP_LOG="$LOGS_DIR/cleanup.log"
DESTROY_SCRIPT="$SCRIPT_DIR/destroy_env.sh"

mkdir -p "$LOGS_DIR"

log() {
  echo "[$(date -u +"%Y-%m-%dT%H:%M:%SZ")] $*" | tee -a "$CLEANUP_LOG"
}

log "Cleanup daemon started (PID $$)"

while true; do
  NOW=$(date -u +%s)

  # ─── Scan all state files ──────────────────────────────────────────────────
  if [[ -d "$ENVS_DIR" ]]; then
    for STATE_FILE in "$ENVS_DIR"/*.json; do
      [[ -f "$STATE_FILE" ]] || continue

      ENV_ID=$(basename "$STATE_FILE" .json)

      # Parse expires_at safely
      EXPIRES_AT=$(python3 -c "
import json, sys
try:
    d = json.load(open('$STATE_FILE'))
    print(d.get('expires_at', 0))
except:
    print(0)
" 2>/dev/null || echo "0")

      STATUS=$(python3 -c "
import json, sys
try:
    d = json.load(open('$STATE_FILE'))
    print(d.get('status', 'running'))
except:
    print('unknown')
" 2>/dev/null || echo "unknown")

      if [[ "$EXPIRES_AT" -gt 0 ]] && [[ "$NOW" -gt "$EXPIRES_AT" ]]; then
        log "TTL expired for $ENV_ID (expired at $(date -u -d "@$EXPIRES_AT" +"%Y-%m-%dT%H:%M:%SZ" 2>/dev/null || echo "$EXPIRES_AT")). Destroying..."
        if bash "$DESTROY_SCRIPT" "$ENV_ID" >> "$CLEANUP_LOG" 2>&1; then
          log "Successfully destroyed $ENV_ID"
        else
          log "ERROR: Failed to destroy $ENV_ID"
        fi
      else
        REMAINING=$((EXPIRES_AT - NOW))
        log "Checked $ENV_ID: status=$STATUS, ${REMAINING}s remaining"
      fi
    done
  fi

  sleep 60
done
