#!/usr/bin/env python3
"""
DevOps Sandbox Platform - Control API
Wraps shell scripts via Flask REST endpoints.
"""
import json
import os
import subprocess
import time
from pathlib import Path
from flask import Flask, request, jsonify

app = Flask(__name__)

# ─── Paths ────────────────────────────────────────────────────────────────────
ROOT_DIR = Path(__file__).parent.parent.resolve()
PLATFORM_DIR = ROOT_DIR / "platform"
ENVS_DIR = ROOT_DIR / "envs"
LOGS_DIR = ROOT_DIR / "logs"


def load_state(env_id: str) -> dict | None:
    f = ENVS_DIR / f"{env_id}.json"
    if not f.exists():
        return None
    with open(f) as fp:
        return json.load(fp)


def list_envs() -> list[dict]:
    envs = []
    if not ENVS_DIR.exists():
        return envs
    for f in ENVS_DIR.glob("*.json"):
        try:
            with open(f) as fp:
                d = json.load(fp)
            now = int(time.time())
            d["ttl_remaining"] = max(0, d.get("expires_at", 0) - now)
            envs.append(d)
        except Exception:
            pass
    return envs


def run_script(script: str, *args) -> tuple[str, int]:
    cmd = ["bash", str(PLATFORM_DIR / script), *args]
    result = subprocess.run(cmd, capture_output=True, text=True, timeout=60)
    output = result.stdout + result.stderr
    return output, result.returncode


# ─── Routes ───────────────────────────────────────────────────────────────────

@app.route("/health", methods=["GET"])
def api_health():
    return jsonify({"status": "ok", "service": "sandbox-api"})


@app.route("/envs", methods=["POST"])
def create_env():
    body = request.get_json(silent=True) or {}
    name = body.get("name", "").strip()
    ttl = str(body.get("ttl", 1800))

    if not name:
        return jsonify({"error": "name is required"}), 400
    if not name.replace("-", "").isalnum():
        return jsonify({"error": "name must be alphanumeric (hyphens allowed)"}), 400

    output, rc = run_script("create_env.sh", "--name", name, "--ttl", ttl)
    if rc != 0:
        return jsonify({"error": "Failed to create environment", "detail": output}), 500

    # Extract env ID from output
    env_id = None
    for line in output.splitlines():
        if "ID:" in line:
            env_id = line.split("ID:")[-1].strip()
            break

    state = load_state(env_id) if env_id else None
    return jsonify({
        "message": "Environment created",
        "env_id": env_id,
        "state": state,
        "output": output
    }), 201


@app.route("/envs", methods=["GET"])
def list_active_envs():
    envs = list_envs()
    now = int(time.time())
    for e in envs:
        e["ttl_remaining"] = max(0, e.get("expires_at", 0) - now)
    return jsonify({"envs": envs, "count": len(envs)})


@app.route("/envs/<env_id>", methods=["GET"])
def get_env(env_id):
    state = load_state(env_id)
    if not state:
        return jsonify({"error": f"Environment '{env_id}' not found"}), 404
    now = int(time.time())
    state["ttl_remaining"] = max(0, state.get("expires_at", 0) - now)
    return jsonify(state)


@app.route("/envs/<env_id>", methods=["DELETE"])
def destroy_env(env_id):
    state = load_state(env_id)
    if not state:
        return jsonify({"error": f"Environment '{env_id}' not found"}), 404

    output, rc = run_script("destroy_env.sh", env_id)
    if rc != 0:
        return jsonify({"error": "Failed to destroy environment", "detail": output}), 500

    return jsonify({"message": f"Environment {env_id} destroyed", "output": output})


@app.route("/envs/<env_id>/logs", methods=["GET"])
def get_logs(env_id):
    lines = int(request.args.get("lines", 100))
    log_file = LOGS_DIR / env_id / "app.log"

    # Also check archive
    if not log_file.exists():
        log_file = LOGS_DIR / "archived" / env_id / "app.log"

    if not log_file.exists():
        return jsonify({"error": "Log file not found", "env_id": env_id}), 404

    result = subprocess.run(
        ["tail", f"-{lines}", str(log_file)],
        capture_output=True, text=True
    )
    return jsonify({
        "env_id": env_id,
        "lines": result.stdout.splitlines(),
        "log_file": str(log_file)
    })


@app.route("/envs/<env_id>/health", methods=["GET"])
def get_health(env_id):
    health_file = LOGS_DIR / env_id / "health.log"

    if not health_file.exists():
        health_file = LOGS_DIR / "archived" / env_id / "health.log"

    if not health_file.exists():
        return jsonify({"env_id": env_id, "records": [], "note": "No health data yet"})

    result = subprocess.run(
        ["tail", "-10", str(health_file)],
        capture_output=True, text=True
    )
    records = []
    for line in result.stdout.splitlines():
        try:
            records.append(json.loads(line))
        except Exception:
            records.append({"raw": line})

    state = load_state(env_id)
    return jsonify({
        "env_id": env_id,
        "status": state.get("status") if state else "unknown",
        "records": records
    })


@app.route("/envs/<env_id>/outage", methods=["POST"])
def trigger_outage(env_id):
    body = request.get_json(silent=True) or {}
    mode = body.get("mode", "").strip()

    if mode not in ("crash", "pause", "network", "recover", "stress"):
        return jsonify({"error": "mode must be one of: crash, pause, network, recover, stress"}), 400

    state = load_state(env_id)
    if not state:
        return jsonify({"error": f"Environment '{env_id}' not found"}), 404

    output, rc = run_script("simulate_outage.sh", "--env", env_id, "--mode", mode)
    if rc != 0:
        return jsonify({"error": "Simulation failed", "detail": output}), 500

    return jsonify({
        "message": f"Outage simulation '{mode}' triggered on {env_id}",
        "output": output
    })


if __name__ == "__main__":
    port = int(os.environ.get("API_PORT", 5000))
    debug = os.environ.get("FLASK_DEBUG", "false").lower() == "true"
    print(f"[sandbox-api] Starting on port {port}")
    app.run(host="0.0.0.0", port=port, debug=debug)
