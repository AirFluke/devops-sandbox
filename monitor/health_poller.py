#!/usr/bin/env python3
"""
Health Poller — checks each active env's /health endpoint every 30s.
Writes results to logs/<env_id>/health.log as JSON lines.
After 3 consecutive failures, marks env as "degraded".
"""
import json
import os
import sys
import time
import urllib.request
import urllib.error
from pathlib import Path

ROOT_DIR = Path(__file__).parent.parent.resolve()
ENVS_DIR = ROOT_DIR / "envs"
LOGS_DIR = ROOT_DIR / "logs"
POLL_INTERVAL = 30

# Track consecutive failures per env
failure_counts: dict[str, int] = {}


def load_all_envs() -> list[dict]:
    envs = []
    if not ENVS_DIR.exists():
        return envs
    for f in ENVS_DIR.glob("*.json"):
        try:
            with open(f) as fp:
                envs.append(json.load(fp))
        except Exception:
            pass
    return envs


def update_status(env_id: str, new_status: str):
    state_file = ENVS_DIR / f"{env_id}.json"
    if not state_file.exists():
        return
    try:
        with open(state_file) as fp:
            d = json.load(fp)
        d["status"] = new_status
        tmp = str(state_file) + ".tmp"
        with open(tmp, "w") as fp:
            json.dump(d, fp, indent=2)
        os.replace(tmp, str(state_file))
    except Exception as e:
        print(f"[health-poller] Failed to update status for {env_id}: {e}", flush=True)


def poll_env(env: dict) -> dict:
    env_id = env["id"]
    host_port = env.get("host_port")
    status = env.get("status", "running")

    if status in ("crashed", "paused", "network-isolated"):
        return {"env_id": env_id, "skipped": True, "reason": f"status={status}"}

    url = f"http://127.0.0.1:{host_port}/health"
    start = time.time()
    http_status = 0
    error = None

    try:
        req = urllib.request.urlopen(url, timeout=5)
        http_status = req.getcode()
        req.read()
    except urllib.error.HTTPError as e:
        http_status = e.code
        error = str(e)
    except Exception as e:
        error = str(e)

    latency_ms = round((time.time() - start) * 1000, 2)
    success = (http_status == 200)

    if success:
        failure_counts[env_id] = 0
        if env.get("status") == "degraded":
            update_status(env_id, "running")
            print(f"[health-poller] {env_id} recovered (status → running)", flush=True)
    else:
        failure_counts[env_id] = failure_counts.get(env_id, 0) + 1
        if failure_counts[env_id] >= 3:
            update_status(env_id, "degraded")
            print(
                f"[health-poller] ⚠ WARNING: {env_id} has failed {failure_counts[env_id]} times "
                f"— marking as DEGRADED",
                flush=True
            )

    record = {
        "timestamp": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
        "env_id": env_id,
        "url": url,
        "http_status": http_status,
        "latency_ms": latency_ms,
        "success": success,
        "consecutive_failures": failure_counts.get(env_id, 0),
    }
    if error:
        record["error"] = error

    return record


def write_health_record(env_id: str, record: dict):
    log_dir = LOGS_DIR / env_id
    log_dir.mkdir(parents=True, exist_ok=True)
    log_file = log_dir / "health.log"
    with open(log_file, "a") as fp:
        fp.write(json.dumps(record) + "\n")


def main():
    print(f"[health-poller] Started (PID {os.getpid()}, interval={POLL_INTERVAL}s)", flush=True)
    while True:
        envs = load_all_envs()
        if not envs:
            print("[health-poller] No active environments.", flush=True)
        for env in envs:
            env_id = env.get("id", "?")
            try:
                record = poll_env(env)
                if not record.get("skipped"):
                    write_health_record(env_id, record)
                    status_icon = "✓" if record["success"] else "✗"
                    print(
                        f"[health-poller] {status_icon} {env_id} "
                        f"HTTP {record['http_status']} {record['latency_ms']}ms",
                        flush=True
                    )
            except Exception as e:
                print(f"[health-poller] ERROR polling {env_id}: {e}", flush=True)
        time.sleep(POLL_INTERVAL)


if __name__ == "__main__":
    main()
