# Keeper Pool Demo

Empirical validation of the standalone `clickhouse-keeper` pool design.

- **设计文档**: [architecture.md](architecture.md)
- **测试报告**: [TEST-REPORT.md](TEST-REPORT.md) ← read this for the findings and design-doc corrections
- **本文档**: 怎么跑、各 scenario 在测什么

Each scenario probes a specific unverified assumption from `architecture.md`.

## What this validates

| Scenario | Assumption from the design doc |
|----------|--------------------------------|
| S1 | `ReplicatedMergeTree` + Keeper pool baseline works |
| S2 | `rcfg add` / `rcfg remove` 4LW does live keeper member replacement (doc §4) |
| S3 | `rcvr` 4LW / `--force-recovery` restores quorum from a single survivor (doc §5) |
| S4 | `<zookeeper>` swap + `SYSTEM RELOAD CONFIG` actually rebinds CH to new keepers without restart |

## What this does NOT validate

- Cross-region Raft latency (single-host docker; sub-ms network)
- Byzantine / malicious keeper behavior
- Sentio-node orchestration logic (scripts model it with shell commands)
- Long-term stability or repeated rotation

## Topology

```
 logical node         containers                          images
 ────────────────    ───────────────────────────────    ─────────────────────
 node-a              ch-a   + keeper-1                   server + keeper 25.8
 node-b              ch-b   + keeper-2                   server + keeper 25.8
 node-c              ch-c   + keeper-3                   server + keeper 25.8
 node-d              ch-d                                server
 node-e              ch-e                                server

 candidate keepers (started on demand in S2/S3):
                     keeper-4                             keeper 25.8
                     keeper-5                             keeper 25.8
```

All containers share one bridge network. Bind-mounted configs live under
`configs/keeper/` and `configs/ch/`; volumes hold per-container data.

## Prerequisites

```
docker pull clickhouse/clickhouse-keeper:25.8
docker pull clickhouse/clickhouse-server:25.8   # likely already local
```

## Running

```
cd /home/river/s/keeper-pool-demo

# Bring up the base stack and verify CH<->Keeper.
./scripts/setup.sh

# Run each scenario in isolation:
./scripts/s1-baseline.sh
./scripts/s2-online-reconfig.sh
./scripts/s3-force-recovery.sh
./scripts/s4-zookeeper-reload.sh

# Or run all in sequence (each scenario gets a fresh setup):
./scripts/run-all.sh

# Inspect a keeper while running:
docker exec keeper-1 bash -c 'echo conf | nc -q1 localhost 9181'
docker exec keeper-1 bash -c 'echo mntr | nc -q1 localhost 9181'

# Tear down completely:
docker compose --profile candidate down -v
```

## Results (2026-05-26, clickhouse-keeper 25.8.24.21)

| Scenario | Result | Key metric |
|----------|--------|------------|
| S1 baseline        | PASS | - |
| S2 online reconfig | PASS | writer failure window = **0.00 s** |
| S3 force recovery  | PASS | survivor recovered as `standalone` leader in **3 s** |
| S4 zookeeper reload| PASS | new config visible in **~0.35 s**, writer window 0 s |

**Overall verdict**: The design in `replicated-merge-tree-keeper-architecture.md` is
**operationally feasible** on CH Keeper 25.8 — but only with the procedural caveats
below. The doc's high-level claims hold; the implementation details do not match
what the doc describes.

## What the demo learned that the architecture doc gets wrong

The demo went through many iterations before all four scenarios passed.
The corrections, all directly applicable to the production implementation:

1. **There is no `rcfg` 4LW command.** Membership changes go through
   `clickhouse-keeper-client -q "reconfig add|remove ..."`, which writes to
   the `/keeper/config` znode. The doc's `echo "rcfg add ..." | nc` syntax
   does not exist.

2. **There is no 4LW command that lists Raft members.** `conf` returns
   parameters only. To inspect membership, `get /keeper/config` via
   `clickhouse-keeper-client`. Quoted paths required.

3. **Online add: the new node must be running *before* the cluster issues
   `reconfig add`.** If the new node isn't up, the change goes into joint
   consensus and rolls back (the leader can't get the new member to
   acknowledge). The doc's flow ("write config → reconfig add → start node")
   is backwards.

4. **The new node's `<raft_configuration>` must list the *pre-change* cluster
   plus itself.** Listing only `[1, 3, 4]` (the target post-state) gets the
   new node rejected with "this node has been removed, stepping down".
   Listing `[1, 2, 3, 4]` (pre-failure state + self) works.

5. **`reconfig remove` must wait for the new node to catch up first.** Issuing
   `remove 2` immediately after the new node joins drops the new node too,
   because joint consensus needs the new node to be log-current to ratify the
   second change. S2 polls `lgif` until `last_committed_log_idx` matches the
   leader before issuing `remove`.

6. **`rcvr` 4LW alone does NOT recover quorum.** The survivor reports `imok`
   but stays in "not currently serving requests" state and rejects all client
   ops including `reconfig`.

7. **Force recovery requires three steps**: (a) rewrite the survivor's static
   `raft_configuration` to a single-member set, (b) restart the
   `clickhouse-keeper` binary with `--force-recovery`, (c) wait several
   seconds for it to self-elect as `standalone` leader. Then `reconfig add`
   for the new members works.

8. **`SYSTEM RELOAD CONFIG` does pick up `<zookeeper>` changes** — verified by
   observing `system.zookeeper_connection.host` change in ~350 ms. The doc's
   claim here is correct.

9. **`<snapshot_distance>` matters for online add.** With the default
   (100000), the leader has no snapshot to ship to a brand-new node, and
   incremental log catch-up takes a long time or hangs. The demo sets it to
   50 so catch-up via snapshot is fast.

## File layout

```
docker-compose.yml          # 5 ch-* + 5 keeper-* (3 default + 2 candidate)
configs/
  keeper/keeper-{1..5}.xml  # one per keeper, rewritten by scripts as needed
  ch/ch-common.xml          # zookeeper section + remote_servers (rewritten by scripts)
  ch/macros-{a..e}.xml      # per-CH macros
scripts/
  lib.sh                    # shared helpers (4LW, writers, member parsing)
  setup.sh                  # bring up base 3-keeper pool + 5 CH
  s1-baseline.sh
  s2-online-reconfig.sh
  s3-force-recovery.sh
  s4-zookeeper-reload.sh
  run-all.sh
```
