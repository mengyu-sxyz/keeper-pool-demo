#!/usr/bin/env bash
set -uo pipefail
source "$(dirname "$0")/lib.sh"

step "S4: <zookeeper> hot reload behavior"

create_demo_table ch-a ch-b

step "Recording which keeper ch-a is currently connected to"
before=$(ch_sql ch-a "SELECT host, port, index FROM system.zookeeper_connection FORMAT TSV")
echo "Before: $before"
before_host=$(echo "$before" | head -1 | cut -f1)
log "ch-a currently connected to: $before_host"

step "Rewriting ch-common.xml to exclude $before_host (forces reconnect)"
# Build a new pool that omits the currently-connected keeper.
new_pool=()
for k in keeper-1 keeper-2 keeper-3; do
    if [[ "$k" != "$before_host" ]]; then
        new_pool+=("$k")
    fi
done
log "New zookeeper pool: ${new_pool[*]}"
write_zookeeper_config "${new_pool[@]}"

step "Starting background writer"
WRITER_LOG=$(mktemp /tmp/writer-s4.XXXXXX.log)
WRITER_PID=$(start_writer "$WRITER_LOG")
sleep 1

step "SYSTEM RELOAD CONFIG on ch-a"
t0=$(date +%s.%N)
ch_reload ch-a
t1=""

# Poll for the new config to take effect — current connection host should change.
new_seen=0
for i in $(seq 1 20); do
    after_host=$(ch_sql ch-a "SELECT host FROM system.zookeeper_connection LIMIT 1 FORMAT TSV" 2>/dev/null || echo "")
    if [[ -n "$after_host" && "$after_host" != "$before_host" ]]; then
        new_seen=1
        t1=$(date +%s.%N)
        log "ch-a now connected to: $after_host (after $(echo "$t1-$t0" | bc -l) s)"
        break
    fi
    sleep 0.5
done

after=$(ch_sql ch-a "SELECT host, port, index FROM system.zookeeper_connection FORMAT TSV")
echo "After:  $after"

sleep 2
stop_writer "$WRITER_PID"

window=$(writer_max_failure_window "$WRITER_LOG")
elapsed="n/a"
[[ -n "$t1" ]] && elapsed=$(echo "$t1 - $t0" | bc -l)

echo "Reload-to-new-config-visible elapsed: ${elapsed}s"
echo "Writer max contiguous failure window: ${window}s"

S4_PASS=1
if [[ "$new_seen" -ne 1 ]]; then
    fail "S4: zookeeper_connection still shows $before_host after SYSTEM RELOAD CONFIG"
    S4_PASS=0
fi
if (( $(echo "$window > 3.0" | bc -l) )); then
    fail "S4: failure window ${window}s > 3s threshold"
    S4_PASS=0
fi

if [[ "$S4_PASS" -eq 1 ]]; then
    pass "S4: <zookeeper> hot reload works (visible in ${elapsed}s, writer window ${window}s)"
fi
