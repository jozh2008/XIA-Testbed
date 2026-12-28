COMPOSE := docker compose
IMAGE := xia-core:v2

NODES := router0 router1 router2 host0 server0 server1 router3

.PHONY: all
.PHONY: build rebuild up down reset restart
.PHONY: status logs check
.PHONY: shell-host0 shell-server0 shell-server1 shell-router0 shell-router1 shell-router2 shell-router3
.PHONY: node-off node-on node-bounce node-kill node-on-clean node-bounce-clean node-bounce-restore-nameserver
.PHONY: node-off-script node-on-script node-bounce-script node-kill-script
.PHONY: xdag xroute
.PHONY: install-bats test
.PHONY: node-restore-route node-bounce-restore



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
	$(COMPOSE) down

reset:
	$(COMPOSE) down -v --remove-orphans
	rm -f captures/*.pcap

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
	@for node in $(NODES); do \
		echo ""; \
		echo "================ $$node ================"; \
		$(COMPOSE) exec -T $$node /opt/xia-core/bin/xianet check || true; \
	done


# ============================================================
# Interactive shells
# ============================================================

shell-host0:
	$(COMPOSE) exec host0 bash

shell-server0:
	$(COMPOSE) exec server0 bash

shell-server1:
	$(COMPOSE) exec server1 bash

shell-router0:
	$(COMPOSE) exec router0 bash

shell-router1:
	$(COMPOSE) exec router1 bash

shell-router2:
	$(COMPOSE) exec router2 bash

shell-router3:
	$(COMPOSE) exec router3 bash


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
	$(MAKE) node-off NODE=$(NODE)
	$(MAKE) node-on NODE=$(NODE)

node-on-clean:
	$(require_node)
	$(COMPOSE) exec -T $(NODE) bash -c 'cd /opt/xia-core && rm -f /tmp/*.sock /tmp/xcache* && if [ "$$XIA_NAMESERVER" = "1" ]; then setsid -w ./bin/xianet -r -n start; elif [[ "$(NODE)" == router* ]]; then setsid -w ./bin/xianet -r start; else setsid -w ./bin/xianet -t start; fi > /proc/1/fd/1 2>&1 < /dev/null'
	@sleep 10
	$(COMPOSE) exec -T $(NODE) /opt/xia-core/bin/xianet check || true

node-bounce-full:
	$(require_node)
	$(MAKE) check
	$(MAKE) xroute NODE=$(NODE)
	$(MAKE) node-off NODE=$(NODE)
	$(MAKE) node-on NODE=$(NODE)
	$(MAKE) check
	$(MAKE) node-on-clean NODE=$(NODE)
	$(MAKE) check
	$(MAKE) xroute NODE=$(NODE)


# Stop, then start with cleanup
node-bounce-clean:
	$(require_node)
	$(MAKE) check
	$(MAKE) xroute NODE=$(NODE)
	$(MAKE) node-off NODE=$(NODE)
	$(MAKE) node-on-clean NODE=$(NODE)
	$(MAKE) check
	$(MAKE) xroute NODE=$(NODE)


node-restore-route:
	$(require_node)
	$(COMPOSE) exec -T $(NODE) bash -c 'cd /opt/xia-core && \
	  HID=$$(awk "{ for (i=1;i<=NF;i++) if (\$$i ~ /^HID:/) { print \$$i; exit } }" etc/resolv.conf) && \
	  echo "own HID: $$HID" && \
	  bin/xroute -a "HID,$$HID,-2" && \
	  bin/xroute | grep -i "$${HID#HID:}"'

# Restore test: before, bounce, wrong route, fix, after
node-bounce-restore-nameserver:
	$(require_node)
	@echo "##### BEFORE #####"
	$(MAKE) xroute NODE=$(NODE)
	$(MAKE) node-off NODE=$(NODE)
	$(MAKE) node-on-clean NODE=$(NODE)
	@echo "##### AFTER RESTART (route expected wrong) #####"
	$(MAKE) xroute NODE=$(NODE)
	-$(COMPOSE) exec -T host0 xping -c 5 $(NODE)
	@echo "##### RESTORING ROUTE #####"
	$(MAKE) node-restore-route NODE=$(NODE)
	@echo "##### AFTER RESTORE #####"
	$(COMPOSE) exec -T host0 xping -c 5 $(NODE)
	@sleep 10
	$(MAKE) xroute NODE=$(NODE)
	$(MAKE) check