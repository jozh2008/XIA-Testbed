#!/bin/bash

# Startup script for XIA router nodes.
#
# Environment:
#
#   XIA_NAMESERVER
#       "1" -> this router runs the nameserver.
#       anything else/unset -> plain router.
#
#   EXPECTED_NAMESERVERS
#       Required for plain routers (ignored when XIA_NAMESERVER="1").
#       Space-separated list of nameserver hostnames to wait for and merge.
#
#   XIA_PEER_HOSTS
#       Space-separated list of hosts directly attached to this router.
#       Example:
#           router0 -> "host0"
#           router2 -> "server0 server1"
#       Empty/unset -> transit router with no local hosts.
#
#   XIA_EXPECTED_ADS
#       Number of AD routes that must appear in xroute before startup proceeds.
#       Defaults to 4 (AD0, AD1, AD2, AD3).
#
#   XIA_AD_CONVERGENCE_TIMEOUT
#       Maximum seconds to wait for AD routes before continuing startup.
#       Defaults to 120 seconds.
#
#   XIA_STARTUP_TIMEOUT
#       Maximum seconds to wait for resolv.conf, nameserver readiness, xdag,
#       and local peer host DAGs. Defaults to 180 seconds.

set -uo pipefail
shopt -s nullglob

node="$(hostname)"
STARTUP_TIMEOUT="${XIA_STARTUP_TIMEOUT:-180}"
EXPECTED_ADS="${XIA_EXPECTED_ADS:-4}"
AD_CONVERGENCE_TIMEOUT="${XIA_AD_CONVERGENCE_TIMEOUT:-120}"

mkdir -p /shared
rm -f "/shared/dag_${node}.txt" "/shared/dag_${node}.txt.tmp"

cd /opt/xia-core || {
    echo "[$node] ERROR: failed to change directory to /opt/xia-core" >&2
    exit 1
}

rsyslogd

rm -f /tmp/xsocket* /tmp/icid* /tmp/xcache* /tmp/click*
./bin/xianet kill || true

rebuild_hosts_xia() {
    local dag_files=(/shared/dag_*.txt)
    if [ "${#dag_files[@]}" -eq 0 ]; then
        echo "[$node] WARNING: no DAG files found in /shared yet" >&2
        return 0
    fi
    if cat "${dag_files[@]}" > etc/hosts.xia.tmp; then
        mv -f etc/hosts.xia.tmp etc/hosts.xia
        echo "[$node] hosts.xia ready (${#dag_files[@]} files):"
        cat etc/hosts.xia
    else
        echo "[$node] WARNING: failed to rebuild etc/hosts.xia" >&2
        rm -f etc/hosts.xia.tmp
    fi
}

if [ "${XIA_NAMESERVER:-}" = "1" ]; then
    # ------------------------------------------------------------------
    # Nameserver router
    # ------------------------------------------------------------------

    # The shared volume survives container recreation, so remove resolver
    # state from the previous run.
    rm -f etc/resolv.conf etc/resolv.conf.tmp \
          "/shared/resolv_${node}.conf" "/shared/resolv_${node}.conf.tmp" \
          "/shared/nameserver_${node}.ready"

    echo "[$node] starting XIA router + nameserver..."
    if ! ./bin/xianet -r -n start; then
        echo "[$node] WARNING: 'xianet -r -n start' exited non-zero; checking for resolv.conf" >&2
    fi

    # Wait for xianet to generate a non-empty CURRENT resolv.conf, then publish
    # it atomically on the shared volume.
    ns_wait_start=$SECONDS
    until [ -s etc/resolv.conf ]; do
        if [ $((SECONDS - ns_wait_start)) -ge "$STARTUP_TIMEOUT" ]; then
            echo "[$node] ERROR: timed out after ${STARTUP_TIMEOUT}s waiting for etc/resolv.conf" >&2
            exit 1
        fi
        sleep 1
    done

    cp etc/resolv.conf "/shared/resolv_${node}.conf.tmp"
    mv -f "/shared/resolv_${node}.conf.tmp" "/shared/resolv_${node}.conf"

    # Only signal readiness AFTER the complete current resolver is in place.
    touch "/shared/nameserver_${node}.ready"

    echo "[$node] published current resolv.conf:"
    cat "/shared/resolv_${node}.conf"

else
    # ------------------------------------------------------------------
    # Plain router
    # ------------------------------------------------------------------

    if [ -z "${EXPECTED_NAMESERVERS:-}" ]; then
        echo "[$node] ERROR: EXPECTED_NAMESERVERS must be set for plain routers" >&2
        exit 1
    fi

    read -r -a expected_ns_list <<< "$EXPECTED_NAMESERVERS"
    if [ "${#expected_ns_list[@]}" -eq 0 ]; then
        echo "[$node] ERROR: EXPECTED_NAMESERVERS contains no hostnames" >&2
        exit 1
    fi

    echo "[$node] starting XIA router..."
    echo "[$node] waiting for at least one nameserver from: $EXPECTED_NAMESERVERS"

    ns_wait_start=$SECONDS
    ns_ready=0
    while [ "$ns_ready" -eq 0 ]; do
        for ns in "${expected_ns_list[@]}"; do
            if [ -f "/shared/nameserver_${ns}.ready" ] && [ -s "/shared/resolv_${ns}.conf" ]; then
                echo "[$node] nameserver $ns is ready!"
                ns_ready=1
                break
            fi
        done
        if [ "$ns_ready" -eq 0 ]; then
            if [ $((SECONDS - ns_wait_start)) -ge "$STARTUP_TIMEOUT" ]; then
                echo "[$node] ERROR: timed out after ${STARTUP_TIMEOUT}s waiting for nameservers: $EXPECTED_NAMESERVERS" >&2
                exit 1
            fi
            sleep 1
        fi
    done

    # Merge only resolver files belonging to ready, expected nameservers.
    : > etc/resolv.conf.tmp
    for ns in "${expected_ns_list[@]}"; do
        if [ -f "/shared/nameserver_${ns}.ready" ] && [ -s "/shared/resolv_${ns}.conf" ]; then
            cat "/shared/resolv_${ns}.conf" >> etc/resolv.conf.tmp 2>/dev/null || true
        fi
    done
    if [ ! -s etc/resolv.conf.tmp ]; then
        echo "[$node] ERROR: no readable non-empty resolv.conf found for ready nameservers" >&2
        rm -f etc/resolv.conf.tmp
        exit 1
    fi
    mv -f etc/resolv.conf.tmp etc/resolv.conf

    echo "[$node] using merged nameservers:"
    cat etc/resolv.conf

    if ! ./bin/xianet -r start; then
        echo "[$node] WARNING: 'xianet -r start' exited non-zero; checking for HID/DAG" >&2
    fi
fi

# ----------------------------------------------------------------------
# Determine this router's own HID.
# ----------------------------------------------------------------------

router_hid=""
if [ -f etc/address.conf ]; then
    router_hid="$(awk '{ for (i = 1; i <= NF; i++) if ($i ~ /^HID:/) { sub(/\)$/, "", $i); print $i; exit } }' etc/address.conf)"
fi

if [ -z "$router_hid" ]; then
    echo "[$node] ERROR: unable to determine this router's own HID" >&2
    exit 1
fi

echo "[$node] own router HID: $router_hid"

# ----------------------------------------------------------------------
# Restore this router's HID as a LOCAL route.
#
# Required even without local hosts; in particular, the nameserver needs
# a valid local route to its own HID.
# ----------------------------------------------------------------------

./bin/xroute -a "HID,${router_hid},-2"
echo "[$node] restored router self-route for $router_hid"

# ----------------------------------------------------------------------
# Publish this router's own DAG atomically so peers can resolve it.
# ----------------------------------------------------------------------

tmp_dag="/shared/dag_${node}.txt.tmp"
dag_wait_start=$SECONDS
until xdag > "$tmp_dag" 2>> /tmp/xdag_err.log && [ -s "$tmp_dag" ]; do
    if [ $((SECONDS - dag_wait_start)) -ge "$STARTUP_TIMEOUT" ]; then
        echo "[$node] ERROR: timed out after ${STARTUP_TIMEOUT}s waiting for xdag output" >&2
        echo "[$node] --- /tmp/xdag_err.log ---" >&2
        cat /tmp/xdag_err.log >&2 || true
        echo "[$node] --- end xdag_err.log ---" >&2
        rm -f "$tmp_dag"
        exit 1
    fi
    sleep 1
done
mv -f "$tmp_dag" "/shared/dag_${node}.txt"

echo "[$node] published router DAG to /shared/dag_${node}.txt"

rebuild_hosts_xia

if [ -n "${XIA_PEER_HOSTS:-}" ]; then
    # ------------------------------------------------------------------
    # This router has locally attached hosts.
    # ------------------------------------------------------------------

    read -r -a peer_host_list <<< "$XIA_PEER_HOSTS"
    echo "[$node] waiting for local peer hosts: $XIA_PEER_HOSTS"

    host_wait_start=$SECONDS
    for host in "${peer_host_list[@]}"; do
        until [ -s "/shared/dag_${host}.txt" ]; do
            if [ $((SECONDS - host_wait_start)) -ge "$STARTUP_TIMEOUT" ]; then
                echo "[$node] WARNING: timed out after ${STARTUP_TIMEOUT}s waiting for peer host DAG: $host" >&2
                break
            fi
            sleep 1
        done
    done

    echo "[$node] finished waiting for local peer hosts"

    rebuild_hosts_xia

    # Host joining can replace the router's local HID route with a route
    # through port 0 whose next hop is the router itself. Restore it.
    ./bin/xroute -a "HID,${router_hid},-2"
    echo "[$node] restored router self-route for $router_hid after host joins"

else
    echo "[$node] no local peer hosts configured (transit router) -- skipping peer-host wait"
fi

echo "[$node] waiting for $EXPECTED_ADS AD routes to converge..."

AD_CONVERGENCE_START=$SECONDS
while true; do
    AD_CONVERGENCE_COUNT="$(./bin/xroute | awk '$1 == "AD" && $2 ~ /^ad:/ {count++} END {print count+0}')"
    if [ "$AD_CONVERGENCE_COUNT" -ge "$EXPECTED_ADS" ]; then
        echo "[$node] found $AD_CONVERGENCE_COUNT AD routes"
        break
    fi
    if [ $((SECONDS - AD_CONVERGENCE_START)) -ge "$AD_CONVERGENCE_TIMEOUT" ]; then
        echo "[$node] WARNING: AD convergence timeout after ${AD_CONVERGENCE_TIMEOUT}s; found $AD_CONVERGENCE_COUNT of $EXPECTED_ADS AD routes" >&2
        break
    fi
    sleep 1
done

# Brief grace period so neighboring routers also finish receiving LSAs.
sleep 5

rebuild_hosts_xia

./bin/xroute -a "HID,${router_hid},-2"
echo "[$node] routes converged; locked self-route for $router_hid"

./bin/xianet check || true

exec tail -f /dev/null