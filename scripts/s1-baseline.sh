#!/usr/bin/env bash
set -euo pipefail
source "$(dirname "$0")/lib.sh"

step "S1: Baseline ReplicatedMergeTree replication"

step "Creating db_user_demo.events on ch-a and ch-b"
create_demo_table ch-a ch-b

step "Inserting 1000 rows into ch-a"
ch_sql ch-a "
    INSERT INTO db_user_demo.events
    SELECT now64(3), number, concat('data-', toString(number))
    FROM numbers(1000)
"

step "Waiting for replication"
for i in $(seq 1 30); do
    count_b=$(ch_sql ch-b "SELECT count() FROM db_user_demo.events" 2>/dev/null || echo 0)
    if [[ "$count_b" -ge 1000 ]]; then
        break
    fi
    sleep 1
done

count_a=$(ch_sql ch-a "SELECT count() FROM db_user_demo.events")
count_b=$(ch_sql ch-b "SELECT count() FROM db_user_demo.events")
hash_a=$(ch_sql ch-a "SELECT sipHash64(groupArray((ts, uid, data))) FROM (SELECT * FROM db_user_demo.events ORDER BY uid)")
hash_b=$(ch_sql ch-b "SELECT sipHash64(groupArray((ts, uid, data))) FROM (SELECT * FROM db_user_demo.events ORDER BY uid)")

echo "ch-a count = $count_a  hash = $hash_a"
echo "ch-b count = $count_b  hash = $hash_b"

if [[ "$count_a" == "$count_b" && "$count_a" == "1000" && "$hash_a" == "$hash_b" ]]; then
    pass "S1: replication works, both replicas have identical 1000 rows"
else
    fail "S1: replicas diverged (a=$count_a b=$count_b ha=$hash_a hb=$hash_b)"
    exit 1
fi
