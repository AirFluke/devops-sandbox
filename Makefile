# ─────────────────────────────────────────────────────────────────────────────
# DevOps Sandbox Platform — Makefile
# ─────────────────────────────────────────────────────────────────────────────

SHELL := /bin/bash
.DEFAULT_GOAL := help

# Load .env if present
-include .env
export

API_URL ?= http://localhost:${API_PORT:-5000}

# ─── Colours ──────────────────────────────────────────────────────────────────
CYAN  := \033[36m
GREEN := \033[32m
RESET := \033[0m

.PHONY: help up down build create destroy logs health simulate clean status daemon

help: ## Show this help
	@echo ""
	@echo "  DevOps Sandbox Platform"
	@echo ""
	@grep -E '^[a-zA-Z_-]+:.*?## .*$$' $(MAKEFILE_LIST) | \
		awk 'BEGIN {FS = ":.*?## "}; {printf "  $(CYAN)%-15s$(RESET) %s\n", $$1, $$2}'
	@echo ""

# ─── Platform lifecycle ───────────────────────────────────────────────────────

build: ## Build all Docker images
	@echo "Building sandbox-app image..."
	docker build -t sandbox-app:latest ./app
	@echo "Building platform images..."
	docker compose build

up: build ## Start Nginx + API + health poller + cleanup daemon
	@mkdir -p envs logs/archived nginx/conf.d
	docker compose up -d
	@echo ""
	@echo "Starting cleanup daemon in background..."
	@nohup bash platform/cleanup_daemon.sh >> logs/cleanup.log 2>&1 & \
		echo $$! > logs/daemon.pid && \
		echo "  Cleanup daemon PID: $$(cat logs/daemon.pid)"
	@echo ""
	@echo "$(GREEN)Platform is up!$(RESET)"
	@echo "  Nginx:  http://localhost:$${NGINX_PORT:-80}"
	@echo "  API:    http://localhost:$${API_PORT:-5000}"
	@echo ""
	@echo "  Run: make create   to spin up your first environment"

down: ## Stop everything and destroy all environments
	@echo "Destroying all active environments..."
	@for f in envs/*.json; do \
		[ -f "$$f" ] || continue; \
		env_id=$$(basename "$$f" .json); \
		echo "  Destroying $$env_id..."; \
		bash platform/destroy_env.sh "$$env_id" || true; \
	done
	@echo "Stopping cleanup daemon..."
	@if [ -f logs/daemon.pid ]; then \
		kill "$$(cat logs/daemon.pid)" 2>/dev/null || true; \
		rm -f logs/daemon.pid; \
	fi
	docker compose down
	@echo "$(GREEN)Platform stopped.$(RESET)"

daemon: ## Start the cleanup daemon manually (foreground)
	bash platform/cleanup_daemon.sh

# ─── Environment management ───────────────────────────────────────────────────

create: ## Create a new sandbox environment (prompts for name + TTL)
	@read -p "Environment name: " name; \
	read -p "TTL in seconds [1800]: " ttl; \
	ttl=$${ttl:-1800}; \
	bash platform/create_env.sh --name "$$name" --ttl "$$ttl"

destroy: ## Destroy a specific environment (ENV=env-abc123)
ifndef ENV
	$(error ENV is required. Usage: make destroy ENV=env-abc123)
endif
	bash platform/destroy_env.sh $(ENV)

logs: ## Tail logs for an environment (ENV=env-abc123)
ifndef ENV
	$(error ENV is required. Usage: make logs ENV=env-abc123)
endif
	@LOG_FILE="logs/$(ENV)/app.log"; \
	ARCHIVE="logs/archived/$(ENV)/app.log"; \
	if [ -f "$$LOG_FILE" ]; then \
		tail -f "$$LOG_FILE"; \
	elif [ -f "$$ARCHIVE" ]; then \
		echo "[archived]"; tail -100 "$$ARCHIVE"; \
	else \
		echo "No log file found for $(ENV)"; \
	fi

health: ## Show health status of all environments
	@echo ""
	@echo "  Environment Health Status"
	@echo "  ─────────────────────────────────────────────────"
	@found=0; \
	for f in envs/*.json; do \
		[ -f "$$f" ] || continue; \
		found=1; \
		env_id=$$(basename "$$f" .json); \
		status=$$(python3 -c "import json; d=json.load(open('$$f')); print(d.get('status','?'))"); \
		port=$$(python3 -c "import json; d=json.load(open('$$f')); print(d.get('host_port','?'))"); \
		expires=$$(python3 -c "import json,time; d=json.load(open('$$f')); print(max(0,d.get('expires_at',0)-int(time.time())))"); \
		last=$$(tail -1 "logs/$$env_id/health.log" 2>/dev/null | python3 -c "import json,sys; d=json.load(sys.stdin); print(f\"HTTP {d['http_status']} {d['latency_ms']}ms\")" 2>/dev/null || echo "no data"); \
		echo "  $$env_id | status=$$status | port=$$port | ttl_remaining=$${expires}s | last_check=$$last"; \
	done; \
	[ "$$found" -eq 0 ] && echo "  No active environments."
	@echo ""

simulate: ## Simulate an outage (ENV=env-abc123 MODE=crash|pause|network|recover|stress)
ifndef ENV
	$(error ENV is required. Usage: make simulate ENV=env-abc123 MODE=crash)
endif
ifndef MODE
	$(error MODE is required. Usage: make simulate ENV=env-abc123 MODE=crash)
endif
	bash platform/simulate_outage.sh --env $(ENV) --mode $(MODE)

status: ## Show platform component status
	@echo ""
	@echo "  Platform Components"
	@echo "  ─────────────────────────────────────────────────"
	@docker ps --filter "name=sandbox-" --format "  {{.Names}}\t{{.Status}}\t{{.Ports}}" 2>/dev/null || true
	@echo ""
	@ENV_COUNT=$$(ls envs/*.json 2>/dev/null | wc -l); \
	echo "  Active environments: $$ENV_COUNT"
	@if [ -f logs/daemon.pid ] && kill -0 "$$(cat logs/daemon.pid)" 2>/dev/null; then \
		echo "  Cleanup daemon: running (PID $$(cat logs/daemon.pid))"; \
	else \
		echo "  Cleanup daemon: not running"; \
	fi
	@echo ""

clean: ## Wipe all state, logs, and archives (WARNING: destructive)
	@read -p "This will delete all state and logs. Continue? [y/N]: " confirm; \
	[ "$$confirm" = "y" ] || { echo "Aborted."; exit 0; }
	rm -rf envs/*.json logs/archived/* logs/*.log logs/*/
	@echo "$(GREEN)State and logs wiped.$(RESET)"
