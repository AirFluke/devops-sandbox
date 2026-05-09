#!/usr/bin/env python3
"""
Demo sandbox app — lightweight Flask server.
Every environment runs an instance of this.
"""
import os
import time
import socket
from flask import Flask, jsonify

app = Flask(__name__)

ENV_ID = os.environ.get("ENV_ID", "unknown")
ENV_NAME = os.environ.get("ENV_NAME", "unknown")
START_TIME = time.time()


@app.route("/")
def index():
    return jsonify({
        "message": f"Hello from sandbox environment!",
        "env_id": ENV_ID,
        "env_name": ENV_NAME,
        "hostname": socket.gethostname(),
        "uptime_seconds": round(time.time() - START_TIME, 1),
    })


@app.route("/health")
def health():
    return jsonify({
        "status": "ok",
        "env_id": ENV_ID,
        "uptime_seconds": round(time.time() - START_TIME, 1),
        "timestamp": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
    })


@app.route("/info")
def info():
    return jsonify({
        "env_id": ENV_ID,
        "env_name": ENV_NAME,
        "hostname": socket.gethostname(),
        "pid": os.getpid(),
        "uptime_seconds": round(time.time() - START_TIME, 1),
    })


if __name__ == "__main__":
    port = int(os.environ.get("PORT", 8080))
    print(f"[sandbox-app] Starting env={ENV_ID} name={ENV_NAME} port={port}")
    app.run(host="0.0.0.0", port=port)
