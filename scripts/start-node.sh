#!/bin/bash

# Startup script for XIA host nodes.
#
# Environment:
#
#   XIA_PEER_HOSTS
#       Space-separated list of hostnames whose DAGs must be present
#       before this node builds hosts.xia.
#
#   XIA_ROUTERS
#       Space-separated list of router hostnames whose DAGs must be present
#       before this node starts.
#
#       Example:
#           XIA_PEER_HOSTS="host0"
#           XIA_PEER_HOSTS="server0 server1"
#
#       If unset, this node waits only for itself.

rm -f "/shared/dag_$(hostname).txt"

cd /opt/xia-core

rsyslogd

rm -f /tmp/xsocket* /tmp/icid* /tmp/xcache* /tmp/click*
./bin/xianet kill || true

# ----------------------------------------------------------------------
# Wait for the nameserver router to publish the CURRENT resolver config.
# ----------------------------------------------------------------------


if [ -z "${EXPECTED_NAMESERVERS:-}" ]; then
    echo "[$(hostname)] ERROR: EXPECTED_NAMESERVERS must be set" >&2
    exit 1
fi

echo "[$(hostname)] waiting for at least one nameserver from: $EXPECTED_NAMESERVERS"
while true; do
    for ns in $EXPECTED_NAMESERVERS; do
        if [ -f /shared/nameserver_${ns}.ready ]; then
            echo "[$(hostname)] nameserver $ns is ready!"
            break 2
        fi
    done
    sleep 1
done

# Merge any available nameserver configurations
cat /shared/resolv_*.conf > etc/resolv.conf 2>/dev/null
echo "[$(hostname)] using merged nameservers:"
cat etc/resolv.conf

# ----------------------------------------------------------------------
# Wait for ALL routers to finish xdag before starting this host.
# ----------------------------------------------------------------------

if [ -z "${XIA_ROUTERS:-}" ]; then
    echo "[$(hostname)] ERROR: XIA_ROUTERS must be set" >&2
    exit 1
fi

read -r -a router_list <<< "$XIA_ROUTERS"
echo "[$(hostname)] waiting for router DAGs from: $XIA_ROUTERS"
for r in "${router_list[@]}"; do
    until [ -s "/shared/dag_${r}.txt" ]; do
        sleep 1
    done
done
echo "[$(hostname)] all routers are ready!"


# ----------------------------------------------------------------------
# Start XIA host.
# ----------------------------------------------------------------------


echo "[$(hostname)] starting XIA host..."
./bin/xianet -t start || true

# ----------------------------------------------------------------------
# Publish this host's MAC address.
# The router can use this to pin a static ARP entry.
# ----------------------------------------------------------------------


cat /sys/class/net/eth0/address > /shared/mac_$(hostname).txt

# ----------------------------------------------------------------------
# Publish this host's DAG.
# ----------------------------------------------------------------------


until xdag > /shared/dag_$(hostname).txt 2>> /tmp/xdag_err.log && [ -s /shared/dag_$(hostname).txt ]; do
    sleep 1
done

# ----------------------------------------------------------------------
# Determine which peer hosts we need to wait for.
#
# If XIA_PEER_HOSTS is unset, default to this host only so that a node
# never blocks forever waiting for hosts that were never configured.
# ----------------------------------------------------------------------

if [ -n "$XIA_PEER_HOSTS" ]; then
    PEER_HOSTS="$XIA_PEER_HOSTS"
else
    echo "[$(hostname)] WARNING: XIA_PEER_HOSTS not set, defaulting to self only"
    PEER_HOSTS="$(hostname)"
fi

echo "[$(hostname)] waiting for peer hosts: $PEER_HOSTS"

# Wait until every configured peer host has published its DAG line.
for host in $PEER_HOSTS; do
    until [ -s /shared/dag_${host}.txt ]; do
        sleep 1
    done
done

# ----------------------------------------------------------------------
# Build hosts.xia.
#
# At this point all configured peers are guaranteed to have published
# their DAGs. Include every currently published DAG, as in the original.
# ----------------------------------------------------------------------

cat /shared/dag_*.txt > etc/hosts.xia

echo "[$(hostname)] hosts.xia ready:"
cat etc/hosts.xia

./bin/xianet check || true

tail -f /dev/null