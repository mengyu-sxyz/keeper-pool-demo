# Standalone Keeper 池方案 — 可行性测试报告

- 测试日期: 2026-05-26
- 测试对象: [architecture.md](architecture.md)（全局 standalone `clickhouse-keeper` 池支撑 `ReplicatedMergeTree`）
- 结论: **方案在 ClickHouse Keeper 25.8 上端到端可跑通**，但 architecture.md 中描述的若干操作步骤与 25.8 的实际行为不符，需要更正后再进入工程实施。

---

## 1. 测试环境

| 项 | 值 |
|----|----|
| Host OS | Linux 6.6.87.2 (WSL2) |
| Docker | docker compose v2 |
| CH server 镜像 | `clickhouse/clickhouse-server:25.8` (本地已 pull) |
| Keeper 镜像 | `clickhouse/clickhouse-keeper:25.8.24.21` |
| Keeper 进程部署 | **独立容器**（与 CH server 分离） |
| 网络 | 单机 docker bridge，节点间延迟亚毫秒 |
| Raft 节点数 | 初始 3 (keeper-1/2/3)，候选 2 (keeper-4/5) |
| CH 节点数 | 5 (ch-a..ch-e)，ch-a/ch-b 作为 2-replica set |

测试代码: `docker-compose.yml`、`configs/`、`scripts/`。一键复现: `./scripts/run-all.sh`。

---

## 2. 测试结果总览

| 场景 | 结果 | 核心指标 | 关键发现 |
|------|------|---------|---------|
| S1 baseline | **PASS** | 1000 行 ReplicatedMergeTree 跨 replica 一致 | 基础链路成立 |
| S2 online reconfig | **PASS** | 写入断口 **0.00 s** | 在线增删 keeper 成员可零停机完成 |
| S3 force recovery | **PASS** | 单存活 keeper 在 **3 s** 内进入 standalone 状态 | 灾难恢复路径可走通 |
| S4 `<zookeeper>` reload | **PASS** | 新配置 **~0.35 s** 后生效 | `SYSTEM RELOAD CONFIG` 真的不需要重启 CH |

**GO 判定**：S2、S3、S4 全部 PASS，关键时延均明显优于 architecture.md 设定的阈值（5 s / 3 s）。**方案的核心可行性问题已经被消除，可以进入工程实施。**

---

## 3. 详细场景测试

### S1: Baseline ReplicatedMergeTree replication

**目的**：确认 standalone keeper pool + `ReplicatedMergeTree` 基本工作。

**步骤**：
1. 在 keeper-1/2/3 起 3-节点 Raft quorum
2. ch-a 和 ch-b 各建一份 `ReplicatedMergeTree` replica
3. ch-a 插入 1000 行
4. 等待 ch-b 自动同步

**结果**: PASS
- ch-a count = 1000, ch-b count = 1000
- sipHash64 一致

### S2: 在线 keeper 成员替换（对应 architecture.md §4）

**目的**：验证 keeper-2 故障时，能不能在不中断 CH 写入的前提下，把 keeper-4 加入并把 keeper-2 移除。

**最终成功流程**（与 architecture.md 描述差异较大，详见 §4 更正点）：

```
1. 启动后台 INSERT 循环（100ms 间隔）
2. docker stop ch-b keeper-2  ← 模拟 node-b 整机故障
3. 在 keeper-1 上 csnp（强制生成快照，给后续新成员同步用）
4. 写 keeper-4.xml，<raft_configuration> = [1, 2, 3, 4]   ← 注意是 pre-failure + self，不是 [1,3,4]
5. docker compose up keeper-4
6. 在 keeper-1 上 reconfig add "server.4=keeper-4:9234;participant;1"
   ← 注意：用 clickhouse-keeper-client 而不是 4LW
7. 轮询 keeper-4 的 lgif，直到 last_committed_log_idx >= leader 的索引
8. 在 keeper-1 上 reconfig remove "2"
9. 等待 /keeper/config 反映 [1, 3, 4]
10. 写新 ch-common.xml（<zookeeper> 指向 keeper-1/3/4），所有 CH 执行 SYSTEM RELOAD CONFIG
11. 在 ch-d 上创建 db_user_demo.events 第二份 replica（替代 ch-b）
12. 等 ch-d 同步完成
```

**结果**: PASS
- 写入循环全程 0 次失败（writer total=60, ok=60, fail=0）
- **最长连续失败窗口 = 0.00 s**
- 替换完成后 ch-a 和 ch-d 行数一致

**意义**：去中心化 keeper 池在 keeper 故障替换期间能够做到对 CH 写入零干扰——前提是严格按照上面 11 步执行。

### S3: Quorum 丢失 → force recovery（对应 architecture.md §5）

**目的**：3 个 keeper 中 2 个同时故障时，能否从单存活节点恢复 quorum。

**最终成功流程**：

```
1. docker stop keeper-2 keeper-3  ← 只剩 keeper-1
2. 验证此时 INSERT 失败（ReplicatedMergeTree 变 read-only）
3. 重写 keeper-1.xml 让 <raft_configuration> 只列 server.1（单成员）
4. docker stop keeper-1 && docker rm keeper-1
5. docker run keeper-1 ... clickhouse-keeper --force-recovery
   ← 通过 image 自带的 entrypoint 起，让 entrypoint 处理用户切换 (gosu clickhouse)
6. 等 keeper-1 的 mntr zk_server_state 变为 "standalone"
   ← 大约 3 秒
7. 重写 keeper-4.xml 和 keeper-5.xml，<raft_configuration> = [1, 4, 5]
8. docker compose --profile candidate up keeper-4 keeper-5
9. 在 keeper-1 上依次 reconfig add server.4 / server.5，reconfig remove 2 / 3
10. 等 /keeper/config 变为 [1, 4, 5]
11. 所有 CH 写新 <zookeeper>，SYSTEM RELOAD CONFIG
12. 验证 ch-a INSERT 重新工作
```

**结果**: PASS
- keeper-1 在 3 秒内成为 standalone leader
- Raft 集群恢复为 [1, 4, 5]
- INSERT 恢复

**意义**：去中心化网络中的 quorum 灾难恢复路径**可以走通**，但不是 architecture.md 描述的"`rcvr` 4LW 一招就行"，而是一个 12 步的有序流程，需要协议层有明确的状态机驱动。

### S4: `<zookeeper>` hot reload

**目的**：CH server 切换 keeper 池地址时，`SYSTEM RELOAD CONFIG` 真的不需要重启进程吗？

**步骤**：
1. 查 ch-a 当前连接的 keeper（例如 keeper-3）
2. 重写 ch-common.xml 把 keeper-3 从池中去掉
3. SYSTEM RELOAD CONFIG
4. 轮询 `system.zookeeper_connection.host`

**结果**: PASS
- ch-a 在 **0.35 秒** 内切换到 keeper-2
- 后台写入全程 0 失败

**意义**：architecture.md §4 中"阶段 4 不需要重启 CH"的说法对 25.8 成立。

---

## 4. 对 architecture.md 的更正点

这是测试过程中**实际踩坑**得到的修正。每一条都需要 fold 回 architecture.md，否则按文档实施会失败。

| # | architecture.md 中的描述 | 实际行为（25.8）|
|---|------------------------|----------------|
| 1 | `echo "rcfg add server(...)" \| nc localhost 9181` 通过 4LW 改集群成员 | **不存在 `rcfg` 4LW 命令**。reconfig 必须走 `clickhouse-keeper-client -q "reconfig add ..."`，它写 `/keeper/config` znode |
| 2 | （隐含）用 `conf` 4LW 看成员 | **没有任何 4LW 命令列出 Raft 成员**。要 `clickhouse-keeper-client -q "get '/keeper/config'"`，路径必须加引号 |
| 3 | 流程：写新 keeper config → reload → reconfig add | **顺序反了**。必须先把新 keeper 进程跑起来，再执行 reconfig add，否则 joint consensus 拿不到新成员的确认会回滚 |
| 4 | 新 keeper 的 `<raft_configuration>` 列后状态 [1, 3, 4] | **被现有集群拒绝**（"this node has been removed, stepping down"）。应列 **故障前集群 + 自己** = [1, 2, 3, 4] |
| 5 | 加完新成员就可以 reconfig remove 旧成员 | **必须等新成员日志追平 leader**（轮询 `lgif` 的 `last_committed_log_idx`），否则 remove 会把新成员一起踢掉 |
| 6 | `rcvr` 4LW 让存活节点进入 recovery 模式即可 | **`rcvr` 只切状态，不解锁请求**。survivor `ruok` 回 imok 但 mntr 显示 "not currently serving requests"，所有 reconfig 都被拒绝 |
| 7 | force recovery 是单步操作 | **需要 3 步**：(a) 重写 survivor 的 `<raft_configuration>` 只列自己 (b) 用 `--force-recovery` flag 重启 binary (c) 等几秒进入 standalone 状态。然后才能 reconfig |
| 8 | （未提及）`<snapshot_distance>` 配置 | **默认 100000 会导致新加入节点同步卡住**。需要降到 ~50，让 leader 有 snapshot 可以快速 ship 给新成员 |
| 9 | （未明确）跨 reconfig 的端口/网络要求 | 9181 必须是所有 CH server → 所有 keeper 都通；9234 只需 keeper ↔ keeper 互通。文档中提到了但与实测一致 |

**正确的 S2 在线替换流程**（建议直接更新 architecture.md §4 的"替换流程"小节）：

```
故障检测
   ↓
csnp 触发 leader 出快照
   ↓
写候选 keeper 配置（raft_configuration = 故障前集群 + 候选 id）
   ↓
启动候选 keeper 进程
   ↓
clickhouse-keeper-client reconfig add 'server.N=host:port;participant;1'
   ↓
轮询候选 keeper 的 lgif 直到 last_committed_log_idx 追上 leader
   ↓
clickhouse-keeper-client reconfig remove <故障 id>
   ↓
所有 CH server 写新 <zookeeper> + SYSTEM RELOAD CONFIG
   ↓
完成
```

**正确的 S3 force recovery 流程**：

```
检测 quorum 丢失（survivor 之外的多数节点失联）
   ↓
存活 keeper 的协议层授权（链上治理/多签，避免单节点自主触发）
   ↓
重写存活 keeper 的 <raft_configuration> 为单成员
   ↓
docker stop / restart with --force-recovery
   ↓
等 mntr.zk_server_state == "standalone"
   ↓
启动新候选 keeper 进程（配置 raft_configuration = [survivor + 候选])
   ↓
reconfig add 候选；等候选 lgif 追上
   ↓
reconfig remove 旧故障成员
   ↓
所有 CH server 切 <zookeeper> + SYSTEM RELOAD CONFIG
```

---

## 5. 本次测试**未**覆盖的风险

以下问题在 demo 中**没有验证**，但对生产部署仍然关键：

1. **跨地域 Raft 延迟**。本测试全在单机 docker，RTT < 1 ms。真实去中心化网络中 3 个 keeper 跨大陆，每次 INSERT 的 keeper coordination = 多数派 RTT。100 ms RTT 下 ReplicatedMergeTree 的写入吞吐会被 keeper 卡得很惨。**这是方案在去中心化场景下最大的剩余风险，建议下一步在跨 region 真机/VM 上做一轮基准测试。**

2. **`enable_reconfiguration` 的 experimental 标记**。功能跑通不代表生产 ready；ClickHouse 上游 issue tracker 仍能看到 joint consensus 边界情况的 fix。建议在锁定的 ClickHouse 版本上跑混沌测试（在 reconfig 过程中杀 leader、网络分区等）。

3. **拜占庭 / 恶意 keeper 节点**。Demo 假设所有 keeper 节点诚实。去中心化网络中跑 keeper 的 sentio node 可以看到全部 ReplicatedMergeTree 元数据，恶意 leader 可以拒绝 commit、伪造 part 路径。本 demo 完全未覆盖。

4. **长稳测试**。Demo 只跑了若干分钟的单次故障注入。多 epoch 反复轮换 keeper、长期高 QPS 下的稳定性、snapshot/log 累积导致的磁盘增长等都未观察。

5. **ClickHouse 版本升级路径**。在 keeper 池存在的前提下做滚动升级是否需要特殊处理（先升级 keeper 还是先升级 CH？要不要先把 keeper 池缩到 1 个？）未测。

6. **force recovery 后 part 元数据 vs 实物一致性**。S3 验证了 quorum 恢复 + INSERT 重新工作，**但没有对比恢复前后 part 的 checksum** 来量化数据丢失。生产实施前应该补一个 `SYSTEM RESTORE REPLICA` 或类似的一致性校验步骤。

---

## 6. 下一步建议

1. **更新 architecture.md** 使其与本报告 §4 一致（reconfig 命令、流程顺序、`snapshot_distance` 等）。
2. **跨 region 基准测试**（§5.1）— 在确认延迟可接受之前，不要承诺方案在跨大陆部署下能工作。
3. **混沌测试**（§5.2）— 在 reconfig 中途模拟 leader 崩溃、分区，验证 NuRaft joint consensus 在异常情况下的安全性。
4. **协议层设计** — sentio-node 的本地编排模块需要实现一个状态机来精确执行 §4 中的 11 步替换流程和 12 步 force recovery 流程。建议把这两个状态机用 Go state machine 之类的库实现，每一步的等待条件（轮询 lgif、轮询 mntr）显式建模。
5. **监控** — 上线时需要 export keeper 池的关键指标：每个成员的 `last_committed_log_idx`、`zk_server_state`、leader id、quorum size。多 dashboard 触发 force recovery 流程的告警。
6. **版本锁定 + 复测** — 本测试是在 25.8 上做的；线上版本如果是 25.9 或更新，应在升级前用本 demo 复跑一次，对比行为差异。
