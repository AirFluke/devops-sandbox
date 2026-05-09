#!/usr/bin/env bash
set -euo pipefail

usage() {
  echo "Usage: $0 --env <env-id> --mode <crash|pause|network|recover|stress>"
  exit 1
}

ENV_ID=""
MODE=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    --env)  ENV_ID="$2"; shift 2 ;;
    --mode) MODE="$2";   shift 2 ;;
    *) usage ;;
  esac
done

[[ -z "$ENV_ID" || -z "$MODE" ]] && usage

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
STATE_FILE="$ROOT_DIR/envs/$ENV_ID.json"

[[ ! -f "$STATE_FILE" ]] && { echo "ERROR: No state file for $ENV_ID"; exit 1; }

CONTAINER=$(python3 -c "import json; d=json.load(open('$STATE_FILE')); print(d['container'])")
NETWORK=$(python3 -c "import json; d=json.load(open('$STATE_FILE')); print(d['network'])")

# ─── Guard: never run against platform containers ─────────────────────────────
PROTECTED="sandbox-nginx sandbox-api sandbox-daemon"
for P in $PROTECTED; do
  if [[ "$CONTAINER" == "$P" ]]; then
    echo "ERROR: Refusing to simulate outage on protected container: $P"
    exit 1
  fi
done

echo "[$(date -u +"%Y-%m-%dT%H:%M:%SZ")] Outage simulation: env=$ENV_ID mode=$MODE container=$CONTAINER"

update_status() {
  local new_status="$1"
  python3 -c "
import json, tempfile, os
f = '$STATE_FILE'
d = json.load(open(f))
d['status'] = '$new_status'
d['last_outage_mode'] = '$MODE'
tmp = f + '.tmp'
json.dump(d, open(tmp, 'w'), indent=2)
os.replace(tmp, f)
"
}

case "$MODE" in
  crash)
    echo "  💥 Crashing container: $CONTAINER"
    docker kill "$CONTAINER" || true
    update_status "crashed"
    echo "  ✓ Container killed. Health monitor will detect within 90s."
    ;;

  pause)
    echo "  ⏸  Pausing container: $CONTAINER"
    docker pause "$CONTAINER"
    update_status "paused"
    echo "  ✓ Container paused. Recover with: $0 --env $ENV_ID --mode recover"
    ;;

  network)
    echo "  🔌 Disconnecting container from network: $NETWORK"
    docker network disconnect "$NETWORK" "$CONTAINER" || true
    update_status "network-isolated"
    echo "  ✓ Network disconnected. Recover with: $0 --env $ENV_ID --mode recover"
    ;;

  recover)
    CURRENT_STATUS=$(python3 -c "import json; d=json.load(open('$STATE_FILE')); print(d.get('status','unknown'))")
    LAST_MODE=$(python3 -c "import json; d=json.load(open('$STATE_FILE')); print(d.get('last_outage_mode','none'))")
    echo "  🔄 Recovering from: $CURRENT_STATUS (last mode: $LAST_MODE)"

    case "$CURRENT_STATUS" in
      crashed)
        docker start "$CONTAINER" 2>/dev/null || {
          # Container may be removed; restart from image
          IMAGE=$(python3 -c "import json; d=json.load(open('$STATE_FILE')); print(d.get('image','sandbox-app:latest'))")
          ENV_NAME=$(python3 -c "import json; d=json.load(open('$STATE_FILE')); print(d['name'])")
          HOST_PORT=$(python3 -c "import json; d=json.load(open('$STATE_FILE')); print(d['host_port'])")
          docker run -d \
            --name "$CONTAINER" \
            --network "$NETWORK" \
            --label sandbox.env="$ENV_ID" \
            --label sandbox.name="$ENV_NAME" \
            -p "${HOST_PORT}:8080" \
            -e ENV_ID="$ENV_ID" \
            -e ENV_NAME="$ENV_NAME" \
            sandbox-app:latest > /dev/null
        }
        ;;
      paused)
        docker unpause "$CONTAINER"
        ;;
      network-isolated)
        docker network connect "$NETWORK" "$CONTAINER"
        ;;
      *)
        echo "  ℹ Nothing to recover (status: $CURRENT_STATUS)"
        ;;
    esac

    update_status "running"
    echo "  ✓ Container recovered. Status set to 'running'."
    ;;

  stress)
    echo "  🔥 Stressing CPU on container: $CONTAINER"
    docker exec -d "$CONTAINER" sh -c "stress-ng --cpu 2 --timeout 60s 2>/dev/null || yes > /dev/null &" || {
      echo "  ⚠ stress-ng not available in container; using fallback"
      docker exec -d "$CONTAINER" sh -c "for i in 1 2; do while true; do :; done & done; sleep 60; kill 0" || true
    }
    echo "  ✓ CPU stress started for 60s on $CONTAINER"
    ;;

  *)
    echo "ERROR: Unknown mode '$MODE'. Use: crash|pause|network|recover|stress"
    exit 1
    ;;
esac
