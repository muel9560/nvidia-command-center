# nvidia-command-center — convenience targets for the docker compose stack.
# Everything reads COMPOSE_PROJECT_NAME / DOMAIN / IMAGE_* from .env.

SHELL := /bin/bash
COMPOSE := docker compose
PROD_SVC := nvidia-command-center
DEV_SVC := nvidia-command-center-dev

# Read a key out of .env without sourcing the whole file.
envval = $$(grep -E '^$(1)=' .env 2>/dev/null | head -1 | cut -d= -f2- | tr -d '"')

.PHONY: help init net prod dev watch down logs restart build rebuild ps shell health push clean verify-agent provision-node

help: ## Show this help
	@awk 'BEGIN{FS=":.*##"; printf "\nUsage: make <target>\n\nTargets:\n"} \
		/^[a-zA-Z_-]+:.*##/ {printf "  \033[36m%-12s\033[0m %s\n", $$1, $$2}' \
		$(MAKEFILE_LIST)

# Never clobbers an existing .env / config.json — both hold real hostnames and
# keys once you've edited them.
init: ## Create .env and config.json from the templates (no-op if they exist)
	@for pair in ".env:.env.example" "config.json:config.example.json"; do \
		dst=$${pair%%:*}; src=$${pair##*:}; \
		if [ -f "$$dst" ]; then \
			echo "-> $$dst already exists; leaving it alone"; \
		else \
			cp "$$src" "$$dst"; echo "-> Created $$dst from $$src"; \
		fi; \
	done
	@echo "-> Now edit .env (DOMAIN, SSH_KEY_FILE) and config.json (your nodes)"

# caddy-docker-proxy owns this network on the usual hosts; this is for a fresh
# box, or for running the dashboard standalone with no Caddy in front.
net: ## Create the shared external `caddy` network if it doesn't exist
	@docker network inspect caddy >/dev/null 2>&1 \
		|| { docker network create caddy && echo "-> Created network 'caddy'"; }

prod: net ## Build and start the production stack
	$(COMPOSE) --profile prod up -d --build $(PROD_SVC)
	@echo "-> Dashboard at https://$(call envval,DOMAIN)/  (local: http://127.0.0.1:$(call envval,HOST_PORT)/)"

dev: net ## Start the dev stack with server.py bind-mounted
	$(COMPOSE) --profile dev up -d --build $(DEV_SVC)
	@echo "-> Dev dashboard at https://$(call envval,DOMAIN)/  — 'make watch' to sync edits, 'make restart' to reload"

# Foreground: syncs server.py / config.json into the container and restarts it
# on every save. Ctrl-C stops watching, not the container.
watch: net ## Sync source edits into the running dev container (foreground)
	$(COMPOSE) --profile dev watch

# --profile dev so profile-gated services come down too, not just the default.
down: ## Stop both stacks (prod + dev)
	$(COMPOSE) --profile dev --profile prod down

logs: ## Tail logs from whichever stack is running
	$(COMPOSE) --profile dev --profile prod logs -f --tail=200

restart: ## Restart without rebuilding (picks dev if it's the one running)
	@if docker ps --format '{{.Names}}' | grep -q -- '-dev$$'; then \
		$(COMPOSE) --profile dev restart $(DEV_SVC); \
	else \
		$(COMPOSE) --profile prod restart $(PROD_SVC); \
	fi

build: ## Build the production image without starting it
	$(COMPOSE) --profile prod build $(PROD_SVC)

rebuild: ## Full no-cache rebuild (needed after changing APP_UID/APP_GID)
	$(COMPOSE) --profile prod build --no-cache $(PROD_SVC)

ps: ## Show running services
	$(COMPOSE) --profile dev --profile prod ps

shell: ## Open a shell in the running container
	@if docker ps --format '{{.Names}}' | grep -q -- '-dev$$'; then \
		$(COMPOSE) --profile dev exec $(DEV_SVC) /bin/bash; \
	else \
		$(COMPOSE) --profile prod exec $(PROD_SVC) /bin/bash; \
	fi

health: ## Hit /healthz on the published port
	@curl -fsS "http://127.0.0.1:$(call envval,HOST_PORT)/healthz" && echo

# Date-based tag: this image tracks a config surface, not a semver API.
push: ## Build, tag and push to IMAGE_REGISTRY (set it in .env first)
	@REG="$(call envval,IMAGE_REGISTRY)"; NAME="$(call envval,IMAGE_NAME)"; TAG="$(call envval,IMAGE_TAG)"; \
	if [ -z "$$REG" ]; then echo "!! IMAGE_REGISTRY is empty in .env"; exit 1; fi; \
	DATE_TAG=$$(date +%Y-%m-%d); \
	docker build -t "$$REG/$$NAME:$$DATE_TAG" -t "$$REG/$$NAME:$$TAG" .; \
	docker push "$$REG/$$NAME:$$DATE_TAG"; \
	docker push "$$REG/$$NAME:$$TAG"; \
	echo "-> Pushed $$REG/$$NAME:$$DATE_TAG and :$$TAG"

# Only touches this project's volumes; the shared caddy network is left alone.
clean: ## Stop everything and remove the project's volumes (token history!)
	$(COMPOSE) --profile dev --profile prod down -v --remove-orphans

# The node agent only permits ONE exact command string. If server.py's
# _NODE_REMOTE ever changes and the agent doesn't, every node fails closed.
# Run this after pulling an upstream server.py.
verify-agent: ## Check the node agent's payload still matches server.py
	@python3 -c "import importlib.util,subprocess,sys; \
	  s=importlib.util.spec_from_file_location('srv','server.py'); \
	  m=importlib.util.module_from_spec(s); s.loader.exec_module(m); \
	  got=subprocess.run(['sh','scripts/nvcc-node-agent','--print-payload'],capture_output=True,text=True,check=True).stdout; \
	  ok = got == m._NODE_REMOTE; \
	  print(('ok  ' if ok else '!!  ')+('payload matches server.py' if ok else 'PAYLOAD DRIFT -- update scripts/nvcc-node-agent')); \
	  sys.exit(0 if ok else 1)"

# Thin wrapper so the common case is one line. HOST and PUBKEY are required;
# FROM defaults to nothing (no source restriction) -- set it.
#   make provision-node HOST=gpu01.example.net PUBKEY=~/.ssh/nvcc.pub FROM=172.16.1.10
provision-node: verify-agent ## Provision the restricted nvcc account on HOST
	@test -n "$(HOST)" || { echo "!! set HOST=<node>"; exit 1; }
	@test -n "$(PUBKEY)" || { echo "!! set PUBKEY=<path to .pub>"; exit 1; }
	./scripts/provision-node.sh --pubkey "$(PUBKEY)" --host "$(HOST)" \
		$(if $(ADMIN),--admin "$(ADMIN)",) $(if $(FROM),--from "$(FROM)",)
