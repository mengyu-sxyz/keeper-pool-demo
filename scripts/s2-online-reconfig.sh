#!/usr/bin/env bash
set -euo pipefail
source "$(dirname "$0")/lib.sh"

step "S2: Online keeper member replacement (kill B, add D)"

# Pre-req: setup already ran, table exists with some data.
create_demo_table ch-a ch-b

step "Confirming initial Raft members [1 2 3]"
members=$(keeper_member_ids keeper-1)
if [[ "$members" != "1 2 3" ]]; then
    fail "expected initial members '1 2 3', got '$members'"
    exit 1
fi
pass "initial members = [$members]"

step "Starting background writer to ch-a"
WRITER_LOG=$(mktemp /tmp/writer-s2.XXXXXX.log)
WRITER_PID=$(start_writer "$WRITER_LOG")
log "writer pid=$WRITER_PID log=$WRITER_LOG"
sleep 2

step "Killing node-b (ch-b + keeper-2) to simulate machine failure"
docker stop ch-b keeper-2 >/dev/null

sleep 3
log "Raft members now: $(keeper_member_ids keeper-1) (leader may have re-elected)"

# Find a working keeper to talk to for reconfig.
RCFG_TARGET=""
for k in keeper-1 keeper-3; do
    if [[ "$(keeper_4lw "$k" ruok 2>/dev/null)" == "imok" ]]; then
        RCFG_TARGET="$k"; break
    fi
done
[[ -z "$RCFG_TARGET" ]] && { fail "no working keeper to send reconfig to"; exit 1; }
log "Using $RCFG_TARGET for reconfig"

step "Force a snapshot on the leader so keeper-4 has a base to sync from"
keeper_4lw "$RCFG_TARGET" csnp || true
sleep 2

step "Start keeper-4 first (with config matching pre-failure cluster + self)"
# Tried two orderings; this one (start node BEFORE reconfig) is the only one that
# lets joint consensus complete — the new node is ready to acknowledge appendEntries
# as soon as the leader proposes the membership change.
write_keeper_config 4 "1:keeper-1" "2:keeper-2" "3:keeper-3" "4:keeper-4"
docker compose --profile candidate up -d keeper-4
# Don't fail on initial ruok timeout — keeper-4 will spin on pre-vote until reconfig commits.
sleep 5
log "keeper-4 started; cluster config still: $(keeper_member_ids "$RCFG_TARGET")"

step "Reconfig add server.4 (joint consensus should commit now that node 4 is up)"
log "reconfig add server.4=keeper-4:9234;participant;1 ..."
keeper_reconfig "$RCFG_TARGET" add "server.4=keeper-4:9234;participant;1" | tee -a "$WRITER_LOG.rcfg"
sleep 5

# Now check whether keeper-4 actually joined.
if wait_keeper_ready keeper-4 30; then
    pass "keeper-4 is responsive after reconfig"
else
    fail "keeper-4 still not ready"
    docker logs --tail 80 keeper-4
    exit 1
fi

log "members after add: $(keeper_member_ids "$RCFG_TARGET")"

step "Wait for keeper-4 to fully catch up on the log"
for i in $(seq 1 30); do
    k4_last=$(keeper_4lw keeper-4 lgif 2>/dev/null | awk '/^last_committed_log_idx/ {print $2}')
    leader_last=$(keeper_4lw "$RCFG_TARGET" lgif 2>/dev/null | awk '/^last_committed_log_idx/ {print $2}')
    log "catchup: keeper-4 at $k4_last, leader at $leader_last"
    if [[ -n "$k4_last" && -n "$leader_last" && "$k4_last" -gt 0 && "$k4_last" -ge "$leader_last" ]]; then
        pass "keeper-4 fully caught up at log idx $k4_last"
        break
    fi
    sleep 1
done

step "reconfig remove 2"
keeper_reconfig "$RCFG_TARGET" remove "2" | tee -a "$WRITER_LOG.rcfg"

if wait_raft_members "$RCFG_TARGET" "1 3 4" 30; then
    pass "Raft membership is now [1 3 4]"
else
    fail "reconfig did not change membership. Current: $(keeper_member_ids "$RCFG_TARGET")"
    log "keeper config znode:"
    keeper_conf "$RCFG_TARGET" || true
    log "reconfig log:"
    cat "$WRITER_LOG.rcfg"
    stop_writer "$WRITER_PID"
    exit 1
fi

step "Updating <zookeeper> config on all live CH and SYSTEM RELOAD CONFIG"
write_zookeeper_config keeper-1 keeper-3 keeper-4
ch_reload_all
sleep 2

step "Creating second replica on ch-d (taking over from ch-b)"
ch_sql ch-d "CREATE DATABASE IF NOT EXISTS db_user_demo"
ch_sql ch-d "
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

step "Stopping writer"
stop_writer "$WRITER_PID"

step "Waiting for ch-d to catch up to ch-a"
ch_sql ch-d "SYSTEM SYNC REPLICA db_user_demo.events" 2>&1 || true
for i in $(seq 1 30); do
    count_a=$(ch_sql ch-a "SELECT count() FROM db_user_demo.events")
    count_d=$(ch_sql ch-d "SELECT count() FROM db_user_demo.events")
    if [[ "$count_a" == "$count_d" ]]; then
        break
    fi
    sleep 1
done

total=$(wc -l < "$WRITER_LOG")
ok=$(grep -c ' OK ' "$WRITER_LOG" || true)
fails=$(grep -c ' FAIL ' "$WRITER_LOG" || true)
window=$(writer_max_failure_window "$WRITER_LOG")

echo "Writer: total=$total ok=$ok fail=$fails  max contiguous fail window = ${window}s"
echo "Post-replacement counts: ch-a=$count_a ch-d=$count_d"

S2_PASS=1
if (( $(echo "$window > 5.0" | bc -l) )); then
    fail "S2: failure window ${window}s > 5s threshold"
    S2_PASS=0
fi
if [[ "$count_a" != "$count_d" ]]; then
    fail "S2: ch-a and ch-d diverged ($count_a vs $count_d)"
    S2_PASS=0
fi
[[ "$S2_PASS" -eq 1 ]] && pass "S2: online reconfig succeeded (window=${window}s, counts match)"
