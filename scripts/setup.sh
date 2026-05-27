#!/usr/bin/env bash
set -euo pipefail
source "$(dirname "$0")/lib.sh"

cd "$REPO_DIR"

step "Resetting any prior state"
docker compose --profile candidate down -v --remove-orphans >/dev/null 2>&1 || true
# S3 creates keeper-1 via plain `docker run` (to inject --force-recovery), which
# compose doesn't track. Force-remove any leftovers explicitly.
for c in keeper-1 keeper-2 keeper-3 keeper-4 keeper-5 ch-a ch-b ch-c ch-d ch-e; do
    docker rm -f "$c" >/dev/null 2>&1 || true
done
# Also remove leftover volumes by name (compose names them keeper-pool-demo_<svc>-data).
for v in keeper-1-data keeper-2-data keeper-3-data keeper-4-data keeper-5-data \
         ch-a-data ch-b-data ch-c-data ch-d-data ch-e-data; do
    docker volume rm "keeper-pool-demo_${v}" >/dev/null 2>&1 || true
done

# Restore default ch-common.xml (in case previous run rewrote it).
write_zookeeper_config keeper-1 keeper-2 keeper-3

# Restore default keeper configs (in case previous runs rewrote them — S3
# rewrites keeper-1 to single-member).
write_keeper_config 1 "1:keeper-1" "2:keeper-2" "3:keeper-3"
write_keeper_config 2 "1:keeper-1" "2:keeper-2" "3:keeper-3"
write_keeper_config 3 "1:keeper-1" "2:keeper-2" "3:keeper-3"
write_keeper_config 4 "1:keeper-1" "3:keeper-3" "4:keeper-4"
write_keeper_config 5 "1:keeper-1" "4:keeper-4" "5:keeper-5"

step "Starting keeper-1, keeper-2, keeper-3"
docker compose up -d keeper-1 keeper-2 keeper-3

for k in keeper-1 keeper-2 keeper-3; do
    if wait_keeper_ready "$k" 30; then
        pass "$k is up"
    else
        fail "$k did not become ready"
        docker logs --tail 50 "$k"
        exit 1
    fi
done

step "Keeper cluster status"
keeper_conf keeper-1 | grep -E '^(server_id|server\.|leader)' || true
echo "Members: $(keeper_member_ids keeper-1)"

step "Starting ch-a ... ch-e"
docker compose up -d ch-a ch-b ch-c ch-d ch-e

for c in ch-a ch-b ch-c ch-d ch-e; do
    if wait_ch_ready "$c" 60; then
        pass "$c is up"
    else
        fail "$c did not become ready"
        docker logs --tail 50 "$c"
        exit 1
    fi
done

step "Verifying CH → Keeper connectivity"
for c in ch-a ch-b ch-c ch-d ch-e; do
    result=$(ch_sql "$c" "SELECT count() FROM system.zookeeper WHERE path='/'" 2>&1 || echo "ERR")
    if [[ "$result" =~ ^[0-9]+$ ]]; then
        pass "$c can talk to keeper pool"
    else
        fail "$c cannot reach keeper: $result"
    fi
done

green "Setup complete."
