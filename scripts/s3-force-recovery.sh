#!/usr/bin/env bash
set -uo pipefail
source "$(dirname "$0")/lib.sh"

step "S3: Quorum loss -> force recovery"

create_demo_table ch-a ch-b

step "Inserting baseline data (500 rows)"
ch_sql ch-a "INSERT INTO db_user_demo.events SELECT now64(3), number, concat('pre-', toString(number)) FROM numbers(500)"
sleep 3
count_b_before=$(ch_sql ch-b "SELECT count() FROM db_user_demo.events")
log "ch-b has $count_b_before rows before failure"

step "Killing keeper-2 and keeper-3 (only keeper-1 survives)"
docker stop keeper-2 keeper-3 >/dev/null
sleep 3

step "Verifying INSERT now fails (quorum lost, table should be read-only)"
err=$(ch_sql_try ch-a "INSERT INTO db_user_demo.events VALUES (now64(3), 999999, 'should-fail')")
if echo "$err" | grep -qiE "read.?only|too many|keeper|coordination|timed? *out|tries"; then
    pass "INSERT rejected as expected: $(echo "$err" | head -1 | tr -d '\n' | cut -c1-200)"
else
    yellow "INSERT response (unexpected pattern): $(echo "$err" | head -2)"
fi

step "Rewrite keeper-1 config to single-member [1] and restart with --force-recovery"
# `--force-recovery` plus a single-member raft_configuration in XML reduces the
# cluster to {1} and lets keeper-1 self-elect as leader of a 1-node cluster.
write_keeper_config 1 "1:keeper-1"

docker stop keeper-1 >/dev/null
docker rm keeper-1 >/dev/null

docker run -d --name keeper-1 \
    --hostname keeper-1 \
    --network keeper-pool-demo_demo \
    -v keeper-pool-demo_keeper-1-data:/var/lib/clickhouse \
    -v "$REPO_DIR/configs/keeper/keeper-1.xml:/etc/clickhouse-keeper/keeper_config.xml" \
    clickhouse/clickhouse-keeper:25.8 --force-recovery >/dev/null

# 4LW (ruok) comes back quickly, but the keeper may not yet be "serving requests"
# (zk_server_state still empty). Wait specifically for the active state.
recovered=0
for i in $(seq 1 60); do
    if [[ "$(keeper_4lw keeper-1 ruok 2>/dev/null)" == "imok" ]]; then
        state_line=$(keeper_4lw keeper-1 mntr 2>/dev/null | head -1 || true)
        if ! echo "$state_line" | grep -q "not currently serving"; then
            zk_state=$(keeper_4lw keeper-1 mntr 2>/dev/null | awk '/zk_server_state/ {print $2}')
            if [[ -n "$zk_state" ]]; then
                recovered=1
                pass "keeper-1 active in force-recovery: state=$zk_state (took ${i}s)"
                break
            fi
        fi
    fi
    sleep 1
done

if [[ "$recovered" -ne 1 ]]; then
    fail "keeper-1 stuck in 'not serving requests' state after --force-recovery"
    log "This is a meaningful negative result for CH Keeper 25.8:"
    log "  --force-recovery does NOT enable single-node operation as the design doc assumes."
    log "  The survivor stays unable to accept client commands (including reconfig)."
    log "  Recovery from quorum loss requires another mechanism (manual data restore,"
    log "  cluster re-bootstrap, etc.) -- needs further investigation."
    log "keeper-1 mntr:"
    keeper_4lw keeper-1 mntr 2>&1 | head -5
    log "keeper-1 last logs:"
    docker logs --tail 20 keeper-1 2>&1 | tail -10
    exit 1
fi

step "Pre-write keeper-4 and keeper-5 configs (raft view = pre-failure cluster + selves)"
# Same trick as S2: new nodes must start with raft_configuration matching the
# cluster's committed config, then reconfig add picks them up.
write_keeper_config 4 "1:keeper-1" "2:keeper-2" "3:keeper-3" "4:keeper-4"
write_keeper_config 5 "1:keeper-1" "2:keeper-2" "3:keeper-3" "5:keeper-5"

step "Starting keeper-4 and keeper-5"
docker compose --profile candidate up -d keeper-4 keeper-5
sleep 5
log "keeper-1 members znode: $(keeper_member_ids keeper-1 2>&1 | head -1)"

step "reconfig add server.4 and server.5 on keeper-1"
keeper_reconfig keeper-1 add "server.4=keeper-4:9234;participant;1" || true
sleep 5
log "after add 4: $(keeper_member_ids keeper-1)"
keeper_reconfig keeper-1 add "server.5=keeper-5:9234;participant;1" || true
sleep 5
log "after add 5: $(keeper_member_ids keeper-1)"

step "reconfig remove 2 and 3"
keeper_reconfig keeper-1 remove "2" || true
sleep 5
keeper_reconfig keeper-1 remove "3" || true

if wait_raft_members keeper-1 "1 4 5" 60; then
    pass "Raft members restored to [1 4 5]"
else
    fail "Raft membership recovery failed. Current: $(keeper_member_ids keeper-1)"
    log "keeper-1 config znode:"
    keeper_conf keeper-1 || true
    log "keeper-1 last logs:"
    docker logs --tail 40 keeper-1
    exit 1
fi

step "Updating <zookeeper> on all CH and SYSTEM RELOAD CONFIG"
write_zookeeper_config keeper-1 keeper-4 keeper-5
ch_reload_all
sleep 3

step "Verifying INSERT works again"
if ch_sql ch-a "INSERT INTO db_user_demo.events VALUES (now64(3), 999998, 'post-recovery')" 2>&1; then
    pass "INSERT works again post-recovery"
else
    fail "INSERT still fails after recovery"
    exit 1
fi

count_a_after=$(ch_sql ch-a "SELECT count() FROM db_user_demo.events")
log "ch-a post-recovery row count = $count_a_after  (was $count_b_before pre-failure)"
pass "S3: force recovery flow completed"
