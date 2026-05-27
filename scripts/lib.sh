#!/usr/bin/env bash
# Shared helpers for demo scripts.

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export REPO_DIR

red()    { printf '\033[31m%s\033[0m\n' "$*"; }
green()  { printf '\033[32m%s\033[0m\n' "$*"; }
yellow() { printf '\033[33m%s\033[0m\n' "$*"; }
blue()   { printf '\033[34m%s\033[0m\n' "$*"; }

log()  { echo "[$(date +%H:%M:%S)] $*"; }
step() { blue "==> $*"; }
pass() { green "[PASS] $*"; }
fail() { red   "[FAIL] $*"; FAIL_COUNT=$((${FAIL_COUNT:-0}+1)); }

# Send a 4LW command to a keeper container.
# Uses bash's /dev/tcp because busybox nc doesn't half-close properly for the 4LW protocol.
# Usage: keeper_4lw <container> <cmd>
keeper_4lw() {
    local container="$1" cmd="$2"
    docker exec "$container" bash -c "
        exec 3<>/dev/tcp/localhost/9181 || exit 1
        printf %s '$cmd' >&3
        timeout 2 cat <&3
    " 2>/dev/null
}

# Wait for a keeper container to respond to "ruok".
wait_keeper_ready() {
    local container="$1" timeout="${2:-30}"
    for i in $(seq 1 "$timeout"); do
        local resp
        resp=$(keeper_4lw "$container" ruok 2>/dev/null || true)
        if [[ "$resp" == *"imok"* ]]; then
            return 0
        fi
        sleep 1
    done
    return 1
}

# Wait for a CH server to accept SELECT 1.
wait_ch_ready() {
    local container="$1" timeout="${2:-30}"
    for i in $(seq 1 "$timeout"); do
        if docker exec "$container" clickhouse-client --query "SELECT 1" >/dev/null 2>&1; then
            return 0
        fi
        sleep 1
    done
    return 1
}

# Print the /keeper/config znode — the canonical source of Raft membership in CH Keeper 25+.
# (The `conf` 4LW does NOT include member list; only the znode does.)
keeper_conf() {
    local container="${1:-keeper-1}"
    docker exec "$container" clickhouse-keeper-client -h "$container" -p 9181 \
        -q "get '/keeper/config'" 2>/dev/null
}

# Get current keeper raft members as a sorted, space-separated list of ids.
keeper_member_ids() {
    local container="${1:-keeper-1}"
    keeper_conf "$container" \
        | grep -E '^server\.[0-9]+=' \
        | sed -E 's/^server\.([0-9]+)=.*/\1/' \
        | sort -n \
        | tr '\n' ' ' \
        | sed 's/ $//'
}

# Issue a reconfig (add/remove/set) on a keeper.
# Usage:
#   keeper_reconfig <container> add    "server.4=keeper-4:9234;participant;1"
#   keeper_reconfig <container> remove "4"
keeper_reconfig() {
    local container="$1" op="$2" arg="$3"
    docker exec "$container" clickhouse-keeper-client -h "$container" -p 9181 \
        -q "reconfig $op \"$arg\"" 2>&1
}

# Issue a SQL statement against a CH container.
ch_sql() {
    local container="$1" sql="$2"
    docker exec "$container" clickhouse-client --query "$sql"
}

# Issue a SQL statement and tolerate failure, print the error.
ch_sql_try() {
    local container="$1" sql="$2"
    docker exec "$container" clickhouse-client --query "$sql" 2>&1 || true
}

# Replace the host-side ch-common.xml zookeeper section with the given keeper hosts.
# Usage: write_zookeeper_config keeper-1 keeper-3 keeper-4
write_zookeeper_config() {
    local file="$REPO_DIR/configs/ch/ch-common.xml"
    local hosts=("$@")
    {
        echo '<clickhouse>'
        echo '    <zookeeper>'
        for h in "${hosts[@]}"; do
            echo "        <node><host>${h}</host><port>9181</port></node>"
        done
        echo '        <session_timeout_ms>30000</session_timeout_ms>'
        echo '    </zookeeper>'
        echo '    <listen_host>0.0.0.0</listen_host>'
        echo '    <remote_servers>'
        echo '        <demo_cluster>'
        echo '            <shard>'
        echo '                <internal_replication>true</internal_replication>'
        for r in ch-a ch-b ch-c ch-d ch-e; do
            echo "                <replica><host>${r}</host><port>9000</port></replica>"
        done
        echo '            </shard>'
        echo '        </demo_cluster>'
        echo '    </remote_servers>'
        echo '</clickhouse>'
    } > "$file"
}

# Rewrite a keeper-N.xml with the given member list.
# Usage: write_keeper_config 4 "1:keeper-1 3:keeper-3 4:keeper-4"
write_keeper_config() {
    local id="$1"
    shift
    local members=("$@")
    local file="$REPO_DIR/configs/keeper/keeper-${id}.xml"
    {
        echo '<clickhouse>'
        echo '    <logger><level>information</level><console>1</console></logger>'
        echo '    <listen_host>0.0.0.0</listen_host>'
        echo '    <keeper_server>'
        echo '        <tcp_port>9181</tcp_port>'
        echo "        <server_id>${id}</server_id>"
        echo '        <log_storage_path>/var/lib/clickhouse/coordination/logs</log_storage_path>'
        echo '        <snapshot_storage_path>/var/lib/clickhouse/coordination/snapshots</snapshot_storage_path>'
        echo '        <enable_reconfiguration>true</enable_reconfiguration>'
        echo '        <four_letter_word_white_list>*</four_letter_word_white_list>'
        echo '        <coordination_settings>'
        echo '            <operation_timeout_ms>10000</operation_timeout_ms>'
        echo '            <session_timeout_ms>30000</session_timeout_ms>'
        echo '            <raft_logs_level>information</raft_logs_level>'
        echo '            <snapshot_distance>50</snapshot_distance>'
        echo '            <reserved_log_items>50</reserved_log_items>'
        echo '        </coordination_settings>'
        echo '        <hostname_checks_enabled>false</hostname_checks_enabled>'
        echo '        <raft_configuration>'
        for m in "${members[@]}"; do
            local mid="${m%%:*}"
            local mhost="${m##*:}"
            echo '            <server>'
            echo "                <id>${mid}</id>"
            echo "                <hostname>${mhost}</hostname>"
            echo '                <port>9234</port>'
            echo '            </server>'
        done
        echo '        </raft_configuration>'
        echo '    </keeper_server>'
        echo '</clickhouse>'
    } > "$file"
}

# Trigger SYSTEM RELOAD CONFIG on a CH container.
ch_reload() {
    docker exec "$1" clickhouse-client --query "SYSTEM RELOAD CONFIG"
}

# Reload all live CH containers.
ch_reload_all() {
    for c in ch-a ch-b ch-c ch-d ch-e; do
        if docker ps --format '{{.Names}}' | grep -q "^${c}$"; then
            ch_reload "$c" 2>/dev/null || log "reload failed on $c (continuing)"
        fi
    done
}

# Start a background writer that inserts every 100ms into ch-a.
# Records timestamps of success/failure to a file. Returns the bg PID.
# Uses setsid so the subshell is in its own process group — stop_writer can
# kill the whole group, including in-flight `docker exec` children.
start_writer() {
    local logfile="$1"
    : > "$logfile"
    # Use envsubst-style param passing to avoid quoting hell.
    setsid env WRITER_LOG="$logfile" bash -c '
        i=0
        while :; do
            i=$((i+1))
            ts=$(date +%s.%N)
            if docker exec ch-a clickhouse-client --query "INSERT INTO db_user_demo.events(ts, uid, data) VALUES (now(), $i, toString($i))" >/dev/null 2>&1; then
                echo "$ts OK $i" >> "$WRITER_LOG"
            else
                echo "$ts FAIL $i" >> "$WRITER_LOG"
            fi
            sleep 0.1
        done
    ' </dev/null >/dev/null 2>&1 &
    echo $!
}

stop_writer() {
    local pid="$1"
    # Kill the entire process group (negative pid).
    kill -TERM "-$pid" 2>/dev/null || true
    sleep 0.2
    kill -KILL "-$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
}

# Compute the longest contiguous FAIL window from a writer log.
# Output: seconds (float).
writer_max_failure_window() {
    local logfile="$1"
    awk '
        BEGIN { max = 0; start = 0; in_fail = 0 }
        $2 == "FAIL" {
            if (!in_fail) { start = $1; in_fail = 1 }
            last_fail = $1
        }
        $2 == "OK" {
            if (in_fail) {
                dur = last_fail - start
                if (dur > max) max = dur
                in_fail = 0
            }
        }
        END {
            if (in_fail) {
                dur = last_fail - start
                if (dur > max) max = dur
            }
            printf "%.2f\n", max
        }
    ' "$logfile"
}

# Wait for raft membership on `container` to equal `expected` (space-separated ids).
wait_raft_members() {
    local container="$1" expected="$2" timeout="${3:-30}"
    for i in $(seq 1 "$timeout"); do
        local got
        got=$(keeper_member_ids "$container" 2>/dev/null || true)
        if [[ "$got" == "$expected" ]]; then
            return 0
        fi
        sleep 1
    done
    log "expected raft members [$expected], got [$got]"
    return 1
}

# Create the demo table on the given replicas (2 replicas: ch-a, ch-b).
# Idempotent (uses IF NOT EXISTS).
create_demo_table() {
    local replicas=("$@")
    for r in "${replicas[@]}"; do
        ch_sql "$r" "CREATE DATABASE IF NOT EXISTS db_user_demo"
        ch_sql "$r" "
            CREATE TABLE IF NOT EXISTS db_user_demo.events (
                ts DateTime64(3),
                uid UInt64,
                data String
            ) ENGINE = ReplicatedMergeTree(
                '/clickhouse/tables/{shard}/db_user_demo/events',
                '{replica}'
            )
            ORDER BY (ts, uid)
        "
    done
}
