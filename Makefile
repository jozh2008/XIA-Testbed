COMPOSE := docker compose
IMAGE := xia-core:v2

NODES := router0 router1 router2 host0 server0 server1 router3

.PHONY: all build rebuild up down reset restart \
        status logs check \
        $(addprefix shell-,$(NODES)) \
        xdag xroute \
        install-bats test test-debug \
        node-off node-kill node-on node-bounce \
		node-bounce-nameserver



define require_node
	@test -n "$(NODE)" || { echo "Usage: make $@ NODE=<node>"; exit 1; }
	@echo "$(NODES)" | tr ' ' '\n' | grep -qx "$(NODE)" || { echo "Unknown node '$(NODE)'. Valid: $(NODES)"; exit 1; }
endef


# ============================================================
# Default
# ============================================================

all: up


# ============================================================
# Build
# ============================================================

build:
	$(COMPOSE) build

rebuild:
	$(COMPOSE) build --no-cache


# ============================================================
# Lifecycle
# ============================================================

up:
	$(COMPOSE) up -d --build

down:
	$(COMPOSE) down -v --remove-orphans

restart:
	$(MAKE) down
	$(MAKE) up


# ============================================================
# Diagnostics
# ============================================================

status:
	$(COMPOSE) ps

logs:
	$(COMPOSE) logs -f

check:
	@if [ -n "$(NODE)" ]; then \
		echo "$(NODES)" | tr ' ' '\n' | grep -qx "$(NODE)" || { echo "Unknown node '$(NODE)'. Valid: $(NODES)"; exit 1; }; \
		TARGET_NODES="$(NODE)"; \
	else \
		TARGET_NODES="$(NODES)"; \
	fi; \
	for node in $$TARGET_NODES; do \
		echo ""; \
		echo "================ $$node ================"; \
		$(COMPOSE) exec -T $$node /opt/xia-core/bin/xianet check || true; \
	done

shell-%:
	@echo "$(NODES)" | tr ' ' '\n' | grep -qx "$*" || { echo "Unknown node '$*'. Valid: $(NODES)"; exit 1; }
	$(COMPOSE) exec $* bash

# ============================================================
# XIA information
# ============================================================

xdag:
	@test -n "$(NODE)" || (echo "Usage: make xdag NODE=host0"; exit 1)
	$(COMPOSE) exec $(NODE) xdag

xroute:
	@test -n "$(NODE)" || (echo "Usage: make xroute NODE=host0"; exit 1)
	$(COMPOSE) exec $(NODE) xroute

# ============================================================
# Automated Testing (Bats) 
# ============================================================

install-bats:
	@if command -v bats >/dev/null 2>&1; then \
		echo "Bats is already installed at $$(command -v bats)"; \
		bats --version; \
	else \
		echo "Cloning bats-core repository..."; \
		git clone --depth 1 https://github.com/bats-core/bats-core.git /tmp/bats-core; \
		echo "Installing bats..."; \
		(cd /tmp/bats-core && sudo ./install.sh /usr/local); \
		rm -rf /tmp/bats-core; \
		echo "Checking bats installation..."; \
		if command -v bats >/dev/null 2>&1; then \
			echo "Bats installed successfully at $$(command -v bats)"; \
			bats --version; \
		else \
			echo "Bats installation failed or bats is not on your PATH."; \
			exit 1; \
		fi; \
	fi

test: install-bats
	bats tests/testbed.bats

test-debug: install-bats
	DEBUG=1 bats tests/testbed.bats


# ============================================================
# Per-node control (failover testing)
#
#   make node-off    NODE=router3   graceful stop
#   make node-kill   NODE=router3   forceful stop
#   make node-on     NODE=router3   graceful start
#   make node-bounce NODE=router3   off, then on
# ============================================================



node-off-script:
	$(require_node)
	$(COMPOSE) exec -T $(NODE) /opt/xia-core/scripts/node-ctl.sh off

node-kill-script:
	$(require_node)
	$(COMPOSE) exec -T $(NODE) /opt/xia-core/scripts/node-ctl.sh kill

node-on-script:
	$(require_node)
	$(COMPOSE) exec -T $(NODE) /opt/xia-core/scripts/node-ctl.sh on


# ============================================================
# Per-node control (direct xianet — no cleanup/restore wrapper)
#
#   make node-off    NODE=router3   xianet stop
#   make node-kill   NODE=router3   xianet kill
#   make node-on     NODE=router3   xianet start
#   make node-bounce NODE=router3   off, then on
# ============================================================

node-off:
	$(require_node)
	$(COMPOSE) exec $(NODE) /opt/xia-core/bin/xianet stop

node-kill:
	$(require_node)
	$(COMPOSE) exec $(NODE) /opt/xia-core/bin/xianet kill

node-on:
	$(require_node)
	$(COMPOSE) exec $(NODE) bash -c 'if [ "$$XIA_NAMESERVER" = "1" ]; then /opt/xia-core/bin/xianet -r -n start; elif [[ "$(NODE)" == router* ]]; then /opt/xia-core/bin/xianet -r start; else /opt/xia-core/bin/xianet -t start; fi'

node-bounce:
	$(require_node)
	$(MAKE) check 
	$(MAKE) node-off NODE=$(NODE)
	$(MAKE) node-on NODE=$(NODE)
	$(MAKE) check

# Restore test: before, bounce, wrong route, fix, after
node-bounce-nameserver:
	$(require_node)
	@echo "##### BEFORE #####"
	$(MAKE) test
	$(MAKE) xroute NODE=router2
	$(MAKE) node-off-script NODE=$(NODE)
	@echo "##### TEST WHILE $(NODE) IS DOWN #####"
	$(MAKE) xroute NODE=router2
	-bats tests/testbed.bats --negative-filter '^xping: $(NODE) '
	@echo "##### RESTART NODE #####"
	$(MAKE) node-on-script NODE=$(NODE)
	@echo "##### AFTER RESTORE #####"
	$(MAKE) test
	@sleep 10
	$(MAKE) xroute NODE=router2
	$(MAKE) check NODE=$(NODE)