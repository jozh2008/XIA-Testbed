#!/bin/bash

# Startup script for XIA router nodes.
#
# Environment:
#   XIA_NAMESERVER              "1" -> runs nameserver; otherwise plain router.
#   EXPECTED_NAMESERVERS        Required for plain routers (space-separated).
#   XIA_PEER_HOSTS              Space-separated hosts directly attached to this router.
#   XIA_ALL_HOSTS               Space-separated list of all hosts to wait for before
#                               finalizing hosts.xia (defaults to "host0 server0 server1").
#   XIA_EXPECTED_ADS            AD routes required before proceeding (default: 4).
#   XIA_AD_CONVERGENCE_TIMEOUT  Max seconds to wait for AD routes (default: 120).
#   XIA_STARTUP_TIMEOUT         Max seconds to wait for resolv/xdag/hosts (default: 180).

set -uo pipefail
shopt -s nullglob

node="$(hostname)"
STARTUP_TIMEOUT="${XIA_STARTUP_TIMEOUT:-180}"
EXPECTED_ADS="${XIA_EXPECTED_ADS:-4}"
AD_CONVERGENCE_TIMEOUT="${XIA_AD_CONVERGENCE_TIMEOUT:-120}"
ALL_HOSTS="${XIA_ALL_HOSTS:-host0 server0 server1}"

log()  { echo "[$node] $*"; }
warn() { echo "[$node] WARNING: $*" >&2; }
die()  { echo "[$node] ERROR: $*" >&2; exit 1; }

wait_for_file() {
    local path="$1"
    local timeout="$2"
    local start=$SECONDS
    until [ -s "$path" ]; do
        if [ $((SECONDS - start)) -ge "$timeout" ]; then
            return 1
        fi
        sleep 1
    done
    return 0
}

restore_self_route() {
    local label="${1:-}"
    ./bin/xroute -a "HID,${router_hid},-2"
    if [ -n "$label" ]; then
        log "$label"
    else
        log "restored router self-route for $router_hid"
    fi
}

rebuild_hosts_xia() {
    local print_contents="${1:-1}"
    local dag_files=(/shared/dag_*.txt)
    if [ "${#dag_files[@]}" -eq 0 ]; then
        warn "no DAG files found in /shared yet"
        return 0
    fi
    if cat "${dag_files[@]}" > etc/hosts.xia.tmp; then
        mv -f etc/hosts.xia.tmp etc/hosts.xia
        if [ "$print_contents" = "1" ]; then
            log "hosts.xia ready (${#dag_files[@]} files):"
            cat etc/hosts.xia
        else
            log "updated hosts.xia (${#dag_files[@]} files)"
        fi
    else
        warn "failed to rebuild etc/hosts.xia"
        rm -f etc/hosts.xia.tmp
    fi
}

# ----------------------------------------------------------------------
# Clean state & start rsyslog
# ----------------------------------------------------------------------

mkdir -p /shared
rm -f "/shared/dag_${node}.txt" "/shared/dag_${node}.txt.tmp"

cd /opt/xia-core || die "failed to change directory to /opt/xia-core"

rsyslogd
rm -f /tmp/xsocket* /tmp/icid* /tmp/xcache* /tmp/click*
./bin/xianet kill || true

# ----------------------------------------------------------------------
# Nameserver vs. plain router startup
# ----------------------------------------------------------------------

if [ "${XIA_NAMESERVER:-}" = "1" ]; then
    rm -f etc/resolv.conf etc/resolv.conf.tmp \
          "/shared/resolv_${node}.conf" "/shared/resolv_${node}.conf.tmp" \
          "/shared/nameserver_${node}.ready"

    log "starting XIA router + nameserver..."
    ./bin/xianet -r -n start || warn "'xianet -r -n start' exited non-zero; checking for resolv.conf"

    wait_for_file "etc/resolv.conf" "$STARTUP_TIMEOUT" \
        || die "timed out after ${STARTUP_TIMEOUT}s waiting for etc/resolv.conf"

    cp etc/resolv.conf "/shared/resolv_${node}.conf.tmp"
    mv -f "/shared/resolv_${node}.conf.tmp" "/shared/resolv_${node}.conf"
    touch "/shared/nameserver_${node}.ready"

    log "published current resolv.conf:"
    cat "/shared/resolv_${node}.conf"
else
    [ -n "${EXPECTED_NAMESERVERS:-}" ] || die "EXPECTED_NAMESERVERS must be set for plain routers"
    read -r -a expected_ns_list <<< "$EXPECTED_NAMESERVERS"
    [ "${#expected_ns_list[@]}" -gt 0 ] || die "EXPECTED_NAMESERVERS contains no hostnames"

    log "starting XIA router..."
    log "waiting for at least one nameserver from: $EXPECTED_NAMESERVERS"

    ns_wait_start=$SECONDS
    ns_ready=0
    while [ "$ns_ready" -eq 0 ]; do
        for ns in "${expected_ns_list[@]}"; do
            if [ -f "/shared/nameserver_${ns}.ready" ] && [ -s "/shared/resolv_${ns}.conf" ]; then
                log "nameserver $ns is ready!"
                ns_ready=1
                break
            fi
        done
        if [ "$ns_ready" -eq 0 ]; then
            [ $((SECONDS - ns_wait_start)) -ge "$STARTUP_TIMEOUT" ] \
                && die "timed out after ${STARTUP_TIMEOUT}s waiting for nameservers: $EXPECTED_NAMESERVERS"
            sleep 1
        fi
    done

    : > etc/resolv.conf.tmp
    for ns in "${expected_ns_list[@]}"; do
        if [ -f "/shared/nameserver_${ns}.ready" ] && [ -s "/shared/resolv_${ns}.conf" ]; then
            cat "/shared/resolv_${ns}.conf" >> etc/resolv.conf.tmp 2>/dev/null || true
        fi
    done
    if [ ! -s etc/resolv.conf.tmp ]; then
        rm -f etc/resolv.conf.tmp
        die "no readable non-empty resolv.conf found for ready nameservers"
    fi
    mv -f etc/resolv.conf.tmp etc/resolv.conf

    log "using merged nameservers:"
    cat etc/resolv.conf

    ./bin/xianet -r start || warn "'xianet -r start' exited non-zero; checking for HID/DAG"
fi

# ----------------------------------------------------------------------
# Identify own HID and lock self-route
# ----------------------------------------------------------------------

router_hid=""
if [ -f etc/address.conf ]; then
    router_hid="$(awk '{ for (i = 1; i <= NF; i++) if ($i ~ /^HID:/) { sub(/\)$/, "", $i); print $i; exit } }' etc/address.conf)"
fi
[ -n "$router_hid" ] || die "unable to determine this router's own HID"

log "own router HID: $router_hid"
restore_self_route

# ----------------------------------------------------------------------
# Publish router DAG atomically
# ----------------------------------------------------------------------

# Ensure both own AD and HID self-routes exist (xdag requires both)
# Ensure both own AD and HID self-routes exist (xdag requires both)
own_ad="$(grep -oE 'AD:[0-9a-f]{40}' /opt/xia-core/etc/address.conf | head -n1)"
own_hid="$(grep -oE 'HID:[0-9a-f]{40}' /opt/xia-core/etc/address.conf | head -n1)"

# Wait for xdag to emit a non-empty DAG
dag_wait_start=$SECONDS
tmp_dag="$(mktemp)"
: > /tmp/xdag_err.log

until timeout 5 xdag > "$tmp_dag" 2>> /tmp/xdag_err.log && [ -s "$tmp_dag" ]; do
    rc=$?
    echo "[$node] xdag failed (rc=$rc, size=$(wc -c < "$tmp_dag" 2>/dev/null || echo 0))" >> /tmp/xdag_err.log

    # Re-assert self-routes if xrouted overwrote them
    if [ -n "$own_ad" ]; then
        xroute -a "AD,${own_ad},-2" 2>> /tmp/xdag_err.log || true
    fi
    if [ -n "$own_hid" ]; then
        xroute -a "HID,${own_hid},-2" 2>> /tmp/xdag_err.log || true
    fi

    if [ $((SECONDS - dag_wait_start)) -ge "$STARTUP_TIMEOUT" ]; then
        echo "[$node] ERROR: timed out after ${STARTUP_TIMEOUT}s waiting for xdag output" >&2
        echo "[$node] --- /tmp/xdag_err.log (last 20 lines) ---" >&2
        tail -n 20 /tmp/xdag_err.log >&2 || true
        echo "[$node] --- xroute -v --type=AD ---" >&2
        xroute -v --type=AD >&2 || true
        echo "[$node] --- xroute -v --type=HID ---" >&2
        xroute -v --type=HID >&2 || true
        echo "[$node] --- end diagnostics ---" >&2
        rm -f "$tmp_dag"
        exit 1
    fi
    sleep 1
done

mv -f "$tmp_dag" "/shared/dag_${node}.txt"
echo "[$node] published router DAG to /shared/dag_${node}.txt"
rebuild_hosts_xia 0

# ----------------------------------------------------------------------
# Wait for directly attached peer hosts (if any)
# ----------------------------------------------------------------------

if [ -n "${XIA_PEER_HOSTS:-}" ]; then
    read -r -a peer_host_list <<< "$XIA_PEER_HOSTS"
    log "waiting for local peer hosts: $XIA_PEER_HOSTS"
    for host in "${peer_host_list[@]}"; do
        wait_for_file "/shared/dag_${host}.txt" "$STARTUP_TIMEOUT" \
            || warn "timed out after ${STARTUP_TIMEOUT}s waiting for peer host DAG: $host"
    done
    log "finished waiting for local peer hosts"
    rebuild_hosts_xia 0
    restore_self_route "restored router self-route for $router_hid after host joins"
else
    log "no local peer hosts configured (transit router) -- skipping peer-host wait"
fi

# ----------------------------------------------------------------------
# Wait for AD route convergence
# ----------------------------------------------------------------------

log "waiting for $EXPECTED_ADS AD routes to converge..."
AD_CONVERGENCE_START=$SECONDS
while true; do
    AD_CONVERGENCE_COUNT="$(./bin/xroute | awk '$1 == "AD" && $2 ~ /^ad:/ {count++} END {print count+0}')"
    if [ "$AD_CONVERGENCE_COUNT" -ge "$EXPECTED_ADS" ]; then
        log "found $AD_CONVERGENCE_COUNT AD routes"
        break
    fi
    if [ $((SECONDS - AD_CONVERGENCE_START)) -ge "$AD_CONVERGENCE_TIMEOUT" ]; then
        warn "AD convergence timeout after ${AD_CONVERGENCE_TIMEOUT}s; found $AD_CONVERGENCE_COUNT of $EXPECTED_ADS AD routes"
        break
    fi
    sleep 1
done

# Brief grace period so neighboring routers also finish receiving LSAs.
sleep 5

# ----------------------------------------------------------------------
# Finalize hosts.xia with all expected hosts
# ----------------------------------------------------------------------

read -r -a all_host_list <<< "$ALL_HOSTS"
for h in "${all_host_list[@]}"; do
    wait_for_file "/shared/dag_${h}.txt" "$STARTUP_TIMEOUT" \
        || warn "timed out after ${STARTUP_TIMEOUT}s waiting for host DAG: $h"
done

rebuild_hosts_xia 1
restore_self_route "routes converged; locked self-route for $router_hid"

./bin/xianet check || true
exec tail -f /dev/null