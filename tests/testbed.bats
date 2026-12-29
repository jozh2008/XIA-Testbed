#!/usr/bin/env bats

COMPOSE="docker compose"
XFTP_DIR="/opt/xia-core/applications/xftp"

# Clean up any leftover daemons or test files after each test
teardown() {
    $COMPOSE exec -T server0 pkill -f echoserver 2>/dev/null || true
    $COMPOSE exec -T server0 pkill -f xftpd 2>/dev/null || true
    $COMPOSE exec -T server0 rm -f /tmp/echoserver.log "${XFTP_DIR}/cid_test.txt" 2>/dev/null || true
    $COMPOSE exec -T host0 rm -f "${XFTP_DIR}/downloaded_test.txt" 2>/dev/null || true
}

# ============================================================
# 1. xping Connectivity Tests (All 42 Pairs)
# ============================================================

run_xping() {
    local expected="3 packets transmitted, 3 packets received, 0% packet loss"
    local src="$1"
    local dst="$2"
    run $COMPOSE exec -T "$src" xping -c 3 "$dst"
    if [ "$status" -ne 0 ] || [[ "$output" != *"$expected"* ]]; then
        printf 'FAIL [xping: %s -> %s] (status: %s)\n' "$src" "$dst" "$status"
        printf 'Expected to contain: %s\n' "$expected"
        printf -- '--- output ---\n%s\n--------------\n' "${output:-<empty>}"
        return 1
    fi
}

# --- From host0 (AD0, 172.20.0.10) ---
@test "xping: host0 -> server0" { run_xping host0 server0; }
@test "xping: host0 -> server1" { run_xping host0 server1; }
@test "xping: host0 -> router0" { run_xping host0 router0; }
@test "xping: host0 -> router1" { run_xping host0 router1; }
@test "xping: host0 -> router2" { run_xping host0 router2; }
@test "xping: host0 -> router3" { run_xping host0 router3; }

# --- From server0 (AD2, 172.20.3.10) ---
@test "xping: server0 -> host0"   { run_xping server0 host0; }
@test "xping: server0 -> server1" { run_xping server0 server1; }
@test "xping: server0 -> router0" { run_xping server0 router0; }
@test "xping: server0 -> router1" { run_xping server0 router1; }
@test "xping: server0 -> router2" { run_xping server0 router2; }
@test "xping: server0 -> router3" { run_xping server0 router3; }

# --- From server1 (AD2, 172.20.4.10) ---
@test "xping: server1 -> host0"   { run_xping server1 host0; }
@test "xping: server1 -> server0" { run_xping server1 server0; }
@test "xping: server1 -> router0" { run_xping server1 router0; }
@test "xping: server1 -> router1" { run_xping server1 router1; }
@test "xping: server1 -> router2" { run_xping server1 router2; }
@test "xping: server1 -> router3" { run_xping server1 router3; }

# --- From router0 (AD0 <-> AD1, 172.20.0.2 / 172.20.1.3 / 172.20.5.2) ---
@test "xping: router0 -> host0"   { run_xping router0 host0; }
@test "xping: router0 -> server0" { run_xping router0 server0; }
@test "xping: router0 -> server1" { run_xping router0 server1; }
@test "xping: router0 -> router1" { run_xping router0 router1; }
@test "xping: router0 -> router2" { run_xping router0 router2; }
@test "xping: router0 -> router3" { run_xping router0 router3; }

# --- From router1 (AD1 / nameserver, 172.20.1.2 / 172.20.2.2) ---
@test "xping: router1 -> host0"   { run_xping router1 host0; }
@test "xping: router1 -> server0" { run_xping router1 server0; }
@test "xping: router1 -> server1" { run_xping router1 server1; }
@test "xping: router1 -> router0" { run_xping router1 router0; }
@test "xping: router1 -> router2" { run_xping router1 router2; }
@test "xping: router1 -> router3" { run_xping router1 router3; }

# --- From router2 (AD1 <-> AD2, 172.20.2.3 / 172.20.3.2 / 172.20.4.2 / 172.20.6.3) ---
@test "xping: router2 -> host0"   { run_xping router2 host0; }
@test "xping: router2 -> server0" { run_xping router2 server0; }
@test "xping: router2 -> server1" { run_xping router2 server1; }
@test "xping: router2 -> router0" { run_xping router2 router0; }
@test "xping: router2 -> router1" { run_xping router2 router1; }
@test "xping: router2 -> router3" { run_xping router2 router3; }

# --- From router3 (AD0 <-> AD3 <-> AD2, 172.20.5.3 / 172.20.6.2) ---
@test "xping: router3 -> host0"   { run_xping router3 host0; }
@test "xping: router3 -> server0" { run_xping router3 server0; }
@test "xping: router3 -> server1" { run_xping router3 server1; }
@test "xping: router3 -> router0" { run_xping router3 router0; }
@test "xping: router3 -> router1" { run_xping router3 router1; }
@test "xping: router3 -> router2" { run_xping router3 router2; }

# ============================================================
# 2. Echo Client / Server Test
# ============================================================

@test "echo (stream): host0 <-> echoserver on server0 (client + server log)" {
    local log="/tmp/echoserver.log"

    # Start echoserver unbuffered so its output lands in the log file
    $COMPOSE exec -d server0 bash -c "stdbuf -o0 -e0 ./applications/example/echoserver > '$log' 2>&1"
    sleep 2

    # 1. Run stream client and verify echoed messages on host0
    run bash -c "printf 'Test\nMasterProject\n\n' | $COMPOSE exec -T host0 ./applications/example/echoclient-simple"
    [ "$status" -eq 0 ]
    [[ "$output" == *"Test"* ]]
    [[ "$output" == *"MasterProject"* ]]

    # 2. Wait up to 5s for the server to finish logging the session
    for i in 1 2 3 4 5; do
        run $COMPOSE exec -T server0 cat "$log"
        [[ "$output" == *"closing"* ]] && break
        sleep 1
    done

    [ "$status" -eq 0 ]
    [[ "$output" == *"XIA Echo Server (v1.0): started"* ]]
    [[ "$output" == *"Datagram service started"* ]]
    [[ "$output" == *"www_s.dgram_echo.aaa.xia"* ]]
    [[ "$output" == *"Stream service started"* ]]
    [[ "$output" == *"Dgram Server waiting"* ]]
    [[ "$output" == *"www_s.stream_echo.aaa.xia"* ]]
    [[ "$output" == *"waiting for a new connection"* ]]
    [[ "$output" == *"new session"* ]]
    [[ "$output" == *"peer:DAG"* ]]
    [[ "$output" == *"received 5 bytes"* ]]
    [[ "$output" == *"sent 5 bytes"* ]]
    [[ "$output" == *"received 14 bytes"* ]]
    [[ "$output" == *"sent 14 bytes"* ]]
    [[ "$output" == *"received 19 bytes in total"* ]]
    [[ "$output" == *"closing"* ]]
}

@test "echo (datagram): host0 sends 512 bytes to echoserver on server0" {
    # Start echoserver in detached mode (serves both stream and datagram)
    $COMPOSE exec -d server0 ./applications/example/echoserver
    sleep 2

    # Run datagram client (non-interactive; sends and receives 512 bytes)
    run $COMPOSE exec -T host0 ./applications/example/echoclient-datagram

    [ "$status" -eq 0 ]
    [[ "$output" == *"XIA Datagram Echo Client (v1.0): started"* ]]
    [[ "$output" == *"sent 512 bytes"* ]]
    [[ "$output" == *"received 512 bytes"* ]]
    [[ "$output" == *"closed"* ]]
}

# ============================================================
# 3. XFTP Content-Based Routing Test
# ============================================================

@test "xftp: host0 retrieves cid_test.txt from server0 by CID" {
    local expected="This file is routed by its hash, not its location."

    # Create test file and start xftpd on server0
    $COMPOSE exec -T -w "$XFTP_DIR" server0 bash -c "echo '$expected' > cid_test.txt"
    $COMPOSE exec -d -w "$XFTP_DIR" server0 ./xftpd
    sleep 2

    # Run xftp client on host0 non-interactively
    run bash -c "printf 'get cid_test.txt downloaded_test.txt\nquit\n' | $COMPOSE exec -T -w '$XFTP_DIR' host0 ./xftp -v"
    if [ "$status" -ne 0 ]; then
        printf 'FAIL [xftp: host0 -> server0 (xftp -v)] (status: %s)\n' "$status"
        printf -- '--- xftp -v output ---\n%s\n----------------------\n' "${xftp_output:-<empty>}"
        return 1
    fi

    # Verify downloaded file content on host0
    run $COMPOSE exec -T -w "$XFTP_DIR" host0 cat downloaded_test.txt
    if [ "$status" -ne 0 ] || [[ "$output" != "$expected" ]]; then
        printf 'FAIL [xftp: host0 -> server0 (cat downloaded_test.txt)] (status: %s)\n' "$status"
        printf 'Expected: %s\n' "$expected"
        printf -- '--- cat output ---\n%s\n------------------\n' "${output:-<empty>}"
        printf -- '--- xftp -v output ---\n%s\n----------------------\n' "${xftp_output:-<empty>}"
        return 1
    fi
}

@test "xftp: host0 retrieves file from server0 with correct content" {
    local expected="This file is routed by its hash, not its location."
    local xftp_output
    local source_hash
    local downloaded_hash

    # Remove any files left from previous runs
    $COMPOSE exec -T -w "$XFTP_DIR" host0 \
        rm -f downloaded_test.txt

    # Create source file on server0
    run $COMPOSE exec -T -w "$XFTP_DIR" server0 \
        bash -c "printf '%s\n' '$expected' > cid_test.txt"
    [ "$status" -eq 0 ]

    # Calculate source hash
    run $COMPOSE exec -T -w "$XFTP_DIR" server0 \
        sha256sum cid_test.txt
    [ "$status" -eq 0 ]
    source_hash="${output%% *}"

    # Start XFTP server
    $COMPOSE exec -d -w "$XFTP_DIR" server0 ./xftpd
    sleep 2

    # Retrieve file from host0
    run bash -c \
        "printf 'get cid_test.txt downloaded_test.txt\nquit\n' |
         $COMPOSE exec -T -w '$XFTP_DIR' host0 ./xftp -v"

    xftp_output="$output"

    if [ "$status" -ne 0 ]; then
        printf 'XFTP failed:\n%s\n' "$xftp_output"
        return 1
    fi

    # Calculate downloaded file hash
    run $COMPOSE exec -T -w "$XFTP_DIR" host0 \
        sha256sum downloaded_test.txt

    [ "$status" -eq 0 ]
    downloaded_hash="${output%% *}"

    # Verify content integrity
    [ "$source_hash" = "$downloaded_hash" ]

    # Verify downloaded file content on host0
    run $COMPOSE exec -T -w "$XFTP_DIR" host0 cat downloaded_test.txt
    if [ "$status" -ne 0 ] || [[ "$output" != "$expected" ]]; then
        printf 'FAIL [xftp: host0 -> server0 (cat downloaded_test.txt)] (status: %s)\n' "$status"
        printf 'Expected: %s\n' "$expected"
        printf -- '--- cat output ---\n%s\n------------------\n' "${output:-<empty>}"
        printf -- '--- xftp -v output ---\n%s\n----------------------\n' "${xftp_output:-<empty>}"
        return 1
    fi
}