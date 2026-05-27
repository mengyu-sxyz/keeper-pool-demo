# 去中心化全局 Keeper 集群方案

## 1. 问题

在去中心化的 Sentio 网络中，USER 数据需要跨 indexer 副本高可用。ClickHouse 的 `ReplicatedMergeTree` 是原生解决这个问题的方案，但它的前提是**所有 CH 节点共享同一个 Keeper 集群**。

过去认为 Keeper 不可行的理由是：

| 方案 | 问题 |
|------|------|
| 每个 replica set 自带 Keeper | ~~2 节点 replica set 无法组成 Raft quorum~~ |
| 2 台机器各跑 1 个 keeper | 任何一台挂 = quorum 丢，等于没有 HA |
| 专门第 3 台机器只跑 keeper | 中心化依赖——谁提供、谁控制、谁负责？ |

但这个逻辑的前提是**每个 replica set 各用各的 Keeper**。如果换成**全局一个 Keeper 池**，这些问题就不存在了：

**Raft 需要 3 个独立节点才能容忍 1 个故障。当 3+ 个 sentio node 各跑一个 keeper 组成全局 Raft 集群时，2 节点 replica set 的问题就不存在了。**

## 2. 方案概要

### Standalone Keeper 池

选取若干 sentio node。每个这样的 node 由 sentio-node 拉起一个**独立的 `clickhouse-keeper` 进程**（跟 `clickhouse-server` 完全分离），若干 keeper 进程组成一个 3 节点 Raft 集群。

> 全局实际由**多个这样的 Raft 集群分片**组成（见 §6）。§2–§5 先以单个集群为例说明配置与故障处理，这些流程在每个分片内独立执行。

ClickHouse 官方推荐生产环境使用 standalone keeper，原因：
- CH server 崩溃 / OOM / 升级不影响 keeper（进程隔离）
- keeper 可独立配置资源（CPU、内存、独立磁盘卷给 raft log）
- keeper 启停不依赖 `SYSTEM RELOAD CONFIG` 这种半可靠机制
- 滚动升级时 CH 和 keeper 可分别处理

```
Keeper Pool（3 节点 Raft quorum）:
┌──────────────────────┐  ┌──────────────────────┐  ┌──────────────────────┐
│ sentio node-A        │  │ sentio node-B        │  │ sentio node-C        │
│                      │  │                      │  │                      │
│ clickhouse-server    │  │ clickhouse-server    │  │ clickhouse-server    │
│ clickhouse-keeper    │  │ clickhouse-keeper    │  │ clickhouse-keeper    │
│   server_id=1        │  │   server_id=2        │  │   server_id=3        │
│   client_port=9181   │  │   client_port=9181   │  │   client_port=9181   │
│   raft_port=9234     │  │   raft_port=9234     │  │   raft_port=9234     │
└──────────┬───────────┘  └──────────┬───────────┘  └──────────┬───────────┘
           │                         │                         │
           └─────────────────────────┼─────────────────────────┘
                                     │ (Raft: server_id=1,2,3)
                                     ▼
                            全局 Keeper 集群
```

### 三个 keeper 节点配置示例

每个 keeper 节点拥有独立的 `clickhouse-keeper` 配置文件（以 node-A 为例）：

```xml
<!-- /etc/clickhouse-keeper/keeper_config.xml -->
<clickhouse>
    <keeper_server>
        <tcp_port>9181</tcp_port>
        <server_id>1</server_id>
        <log_storage_path>/var/lib/clickhouse-keeper/log</log_storage_path>
        <snapshot_storage_path>/var/lib/clickhouse-keeper/snapshots</snapshot_storage_path>
        <enable_reconfiguration>true</enable_reconfiguration>
        <!-- 默认 100000 会导致 reconfig add 新成员时同步卡住：
             leader 没有现成 snapshot 可以 ship，新成员追不上日志。
             降到 ~50 让 leader 频繁出快照，新成员能快速 catch up。 -->
        <coordination_settings>
            <snapshot_distance>50</snapshot_distance>
        </coordination_settings>
        <raft_configuration>
            <server><id>1</id><hostname>node-A</hostname><port>9234</port></server>
            <server><id>2</id><hostname>node-B</hostname><port>9234</port></server>
            <server><id>3</id><hostname>node-C</hostname><port>9234</port></server>
        </raft_configuration>
    </keeper_server>
</clickhouse>
```

启动：`clickhouse-keeper --config /etc/clickhouse-keeper/keeper_config.xml`（由 sentio-node 拉起并守护）。

### 所有 CH 连接到 Keeper 池

所有 sentio node 上的 clickhouse-server（无论本机是否跑 keeper）都通过 `<zookeeper>` 配置指向这个全局 Keeper 池：

```xml
<!-- /etc/clickhouse-server/config.d/keeper-address.xml -->
<clickhouse>
    <zookeeper>
        <node><host>node-A</host><port>9181</port></node>
        <node><host>node-B</host><port>9181</port></node>
        <node><host>node-C</host><port>9181</port></node>
    </zookeeper>
</clickhouse>
```

### 节点之间的区别

| 节点角色 | 运行的进程 |
|---------|-----------|
| **Keeper 节点**（如 A、B、C） | `clickhouse-server` + `clickhouse-keeper`（两个进程） |
| **纯 CH 节点**（如 D、E、F） | 只有 `clickhouse-server`，通过 `<zookeeper>` 配置连接 Keeper 池 |

Keeper 节点的两个进程各自有独立的配置文件、独立的数据目录、独立的 systemd unit（或 sentio-node 子进程）。CH server 重启不影响 keeper，反之亦然。

### USER 表使用 ReplicatedMergeTree

```sql
CREATE TABLE db_user_abc.events (
    ts DateTime,
    uid UInt64,
    data String
) ENGINE = ReplicatedMergeTree(
    '/clickhouse/tables/{shard}/db_user_abc/events',
    '{replica}'
)
ORDER BY (ts, uid)
```

CH 通过 Keeper 协调 part 复制，数据自动在 replica 间同步。

## 3. 架构图

```
                       Sentio Network
  ┌──────────────────────────────────────────────────────────┐
  │                                                          │
  │  ┌────────────────────┐  ┌────────────────────┐          │
  │  │ Node-A             │  │ Node-B             │          │
  │  │  ┌──────────────┐  │  │  ┌──────────────┐  │          │
  │  │  │clickhouse-srv│  │  │  │clickhouse-srv│  │          │
  │  │  └──────────────┘  │  │  └──────────────┘  │          │
  │  │  ┌──────────────┐  │  │  ┌──────────────┐  │          │
  │  │  │keeper-1      │  │  │  │keeper-2      │  │          │
  │  │  │9181 / 9234   │  │  │  │9181 / 9234   │  │          │
  │  │  └──────────────┘  │  │  └──────────────┘  │          │
  │  └─────────┬──────────┘  └─────────┬──────────┘          │
  │            │                       │                     │
  │            │  ┌────────────────────┐                     │
  │            │  │ Node-C             │                     │
  │            │  │  ┌──────────────┐  │                     │
  │            │  │  │clickhouse-srv│  │                     │
  │            │  │  └──────────────┘  │                     │
  │            └──│  ┌──────────────┐  │──┐                  │
  │               │  │keeper-3      │  │  │                  │
  │               │  │9181 / 9234   │  │  │                  │
  │               │  └──────────────┘  │  │                  │
  │               └─────────┬──────────┘  │ Raft quorum      │
  │                         │             │                  │
  │                         └─────────────┘                  │
  │                              Keeper 池                    │
  │                                                          │
  │  ┌────────────────────┐  ┌────────────────────┐          │
  │  │ Node-D             │  │ Node-E             │          │
  │  │  ┌──────────────┐  │  │  ┌──────────────┐  │          │
  │  │  │clickhouse-srv│  │  │  │clickhouse-srv│  │          │
  │  │  │（无 keeper） │  │  │  │（无 keeper） │  │          │
  │  │  └──────────────┘  │  │  └──────────────┘  │          │
  │  │  <zookeeper>:      │  │  <zookeeper>:      │          │
  │  │   A/B/C : 9181     │  │   A/B/C : 9181     │          │
  │  └────────────────────┘  └────────────────────┘          │
  │                                                          │
  └──────────────────────────────────────────────────────────┘
    所有 CH server 通过 <zookeeper> 连接同一 Keeper 池
    每个 CH 通过 ReplicatedMergeTree 自动同步
```

## 4. Keeper 节点故障替换

这是整个方案的核心——Keeper 节点是全局依赖，必须能够在去中心化条件下自动替换。

### 前置条件

Keeper 配置中必须开启 reconfiguration：

```xml
<keeper_server>
    <enable_reconfiguration>true</enable_reconfiguration>
    ...
</keeper_server>
```

### 替换流程

```
正常状态：quorum = keeper-1(A), keeper-2(B), keeper-3(C)
                              │
           node-B 机器故障 ── CH 与 keeper-2 进程一同失联
                              │
                              ▼
阶段 1: 检测故障
  - 其他 keeper 发现 follower B 心跳超时
  - network p2p 层也检测到 B 整体失联
  - 链上或 p2p 共识决定需要替换 keeper-2
                              │
                              ▼
阶段 1.5: 在 leader 上强制出快照
  - 在现存 leader（A 或 C）上执行 csnp，强制生成一份 snapshot，
    供后续新成员加入时快速同步：
      clickhouse-keeper-client -h node-A -p 9181 -q "csnp"
  - 配合 <snapshot_distance>=50，新成员能在秒级 catch up
                              │
                              ▼
阶段 2: 候选节点启动 standalone keeper（必须先于 reconfig add）
  - 选定 Node-D（已有 CH server，之前没跑 keeper）
  - D 上的 sentio-node 写入独立的 keeper 配置文件：
      cat > /etc/clickhouse-keeper/keeper_config.xml <<EOF
      <clickhouse>
          <keeper_server>
              <tcp_port>9181</tcp_port>
              <server_id>4</server_id>
              <log_storage_path>/var/lib/clickhouse-keeper/log</log_storage_path>
              <snapshot_storage_path>/var/lib/clickhouse-keeper/snapshots</snapshot_storage_path>
              <enable_reconfiguration>true</enable_reconfiguration>
              <coordination_settings>
                  <snapshot_distance>50</snapshot_distance>
              </coordination_settings>
              <!-- 注意：raft_configuration 必须列「故障前集群 + 自己」=[1,2,3,4]，
                   不能列移除后的目标状态 [1,3,4]。否则新成员启动后会被现有
                   集群以 "this node has been removed, stepping down" 拒绝。 -->
              <raft_configuration>
                  <server><id>1</id><hostname>node-A</hostname><port>9234</port></server>
                  <server><id>2</id><hostname>node-B</hostname><port>9234</port></server>
                  <server><id>3</id><hostname>node-C</hostname><port>9234</port></server>
                  <server><id>4</id><hostname>node-D</hostname><port>9234</port></server>
              </raft_configuration>
          </keeper_server>
      </clickhouse>
      EOF
  - sentio-node 拉起 clickhouse-keeper 进程：
      systemctl start clickhouse-keeper        # 或 sentio-node 直接 spawn
  - 进程必须先跑起来，reconfig add 才能拿到新成员的确认；
    顺序反了（先 reconfig 再起进程）会因 joint consensus 拿不到
    新成员确认而回滚
                              │
                              ▼
阶段 3: online reconfig（clickhouse-keeper-client，非 4LW）
  - 25.8 不存在 rcfg 4LW 命令；reconfig 必须走 keeper-client，
    它写 /keeper/config znode。在现存 leader（A 或 C）上执行：
      clickhouse-keeper-client -h node-A -p 9181 \
          -q "reconfig add 'server.4=node-D:9234;participant;1'"
  - 等新成员日志追平 leader 后再移除旧成员（关键，否则 remove 会
    把还没追上的新成员一起踢掉）。轮询新成员的 lgif：
      while clickhouse-keeper-client -h node-D -p 9181 -q "lgif" \
            | <last_committed_log_idx 未追上 leader>; do sleep 0.2; done
  - 追平后再移除故障成员：
      clickhouse-keeper-client -h node-A -p 9181 -q "reconfig remove '2'"
  - 查看当前成员（没有任何 4LW 命令能列 Raft 成员，路径必须加引号）：
      clickhouse-keeper-client -h node-A -p 9181 -q "get '/keeper/config'"
  - 等 /keeper/config 反映 [1, 3, 4]
  - Raft 集群变为：keeper-1(A), keeper-3(C), keeper-4(D)
                              │
                              ▼
阶段 4: 更新所有 CH 的 <zookeeper> 配置
  - 每个 sentio node（包括 D）收到链上/p2p 通知：keeper 集群成员变了
  - 每个 sentio node 执行：
      a) 写入本地配置文件
         cat > /etc/clickhouse-server/config.d/keeper-address.xml <<EOF
         <clickhouse>
             <zookeeper>
                 <node><host>node-A</host><port>9181</port></node>
                 <node><host>node-C</host><port>9181</port></node>
                 <node><host>node-D</host><port>9181</port></node>
             </zookeeper>
         </clickhouse>
         EOF
      b) 触发 CH 重新加载
         curl -u sentio:pass http://localhost:8123/?query=SYSTEM+RELOAD+CONFIG
                              │
                              ▼
恢复完成：quorum = keeper-1(A), keeper-3(C), keeper-4(D)
          所有 CH 已指向新配置
```

### 替换流程要点

- **阶段 2 不影响任何现存 CH 或 keeper。** 启动一个新进程而已，跟全局其它服务隔离。
- **阶段 4 的 `<zookeeper>` 更新不需要重启 CH。** `SYSTEM RELOAD CONFIG` 会重新连接 keeper 集群（会有秒级 session 抖动，写入短暂只读）。实测 25.8 上单个 CH 切换 keeper 池地址在 ~0.35 s 内完成，后台写入零失败。
- **整个替换过程接近零停机。** 写入通过存活的 replica 继续，不依赖故障节点；只有 zookeeper 地址切换时有秒级窗口。实测在线替换全程写入断口 0.00 s。
- **reconfig 的关键约束**（25.8 实测，详见可行性测试报告 §4）：
  - 成员变更走 `clickhouse-keeper-client -q "reconfig add/remove ..."`，**不存在 `rcfg` 4LW 命令**；它写 `/keeper/config` znode。
  - 新成员的 `<raft_configuration>` 必须列「故障前集群 + 自己」，不能列移除后的目标状态。
  - 必须**先启动新成员进程，再 reconfig add**；顺序反了 joint consensus 会回滚。
  - reconfig add 之后必须**等新成员日志追平 leader**（轮询 `lgif`）才能 reconfig remove，否则 remove 会把新成员一起踢掉。
  - 配 `<snapshot_distance>≈50` + 阶段 1.5 的 `csnp`，避免新成员同步卡住。

### 配置持久化

`SYSTEM RELOAD CONFIG` 只会重新读取已存在的配置文件，不会自动修改它们。`<zookeeper>` 段更新的完整流程是：

- 写文件（`/etc/clickhouse-server/config.d/keeper-address.xml`）
- `SYSTEM RELOAD CONFIG` 让当前进程生效
- 持久化保证 CH 重启后仍然读到新地址

keeper 进程自己的配置文件（`/etc/clickhouse-keeper/keeper_config.xml`）也由 sentio-node 写入并持久化，但**不依赖 reload**：keeper 进程的成员变更走 `clickhouse-keeper-client -q "reconfig ..."`（写 `/keeper/config` znode），配置文件只是用来保证进程重启后能正确加入集群。

### 谁负责写文件、拉起进程

每个 sentio-node 自己管理本机的两类资源：CH 配置文件 + keeper 进程。sentio-node 有本地文件系统权限和进程启动权限，所以：

```
链上事件 "keeper_pool_changed: [A, C, D]"
        │
        ▼
sentio-node 的本地编排模块：
  1. 收到事件
  2. 如果本机变成 keeper 节点：
     - 写 /etc/clickhouse-keeper/keeper_config.xml
     - systemctl start clickhouse-keeper（或拉起子进程）
  3. 如果本机退出 keeper 角色：
     - 等 reconfig remove 完成（clickhouse-keeper-client）
     - systemctl stop clickhouse-keeper
  4. 所有节点：
     - 写 /etc/clickhouse-server/config.d/keeper-address.xml
     - 调用 CH HTTP API: SYSTEM RELOAD CONFIG
  5. 记录当前配置 sha256 到本地状态（用于验证）
```

**没有中心化组件写别人的文件、起别人的进程。** 每个节点自主管理。

## 5. Quorum 丢失时的兜底

### 场景

3 个 keeper 中同时 2 个故障（例如 node-A 和 node-B 同时断网），只剩 1 个 keeper 存活。Raft 无法 commit 任何操作，所有 `ReplicatedMergeTree` 表变成 read-only。

```
3→1, quorum 丢失
现有节点无法执行 reconfig（reconfig 本身需要 quorum）
```

### 恢复方案

利用 ClickHouse Keeper 的 **force recovery** 模式。

> **注意（25.8 实测）**：`rcvr` 4LW 命令**只切换状态、不解锁请求**——发完之后 survivor 的 `ruok` 仍回 `imok`，但 `mntr` 显示 "not currently serving requests"，所有 reconfig 都被拒绝。因此 force recovery **不是单步操作**，而是「重写单成员配置 + 带 `--force-recovery` flag 重启 binary + 等进入 standalone」三步。

force recovery 必须按以下三步让 survivor 进入可写的 standalone 状态：

```
(a) 重写 survivor 的 <raft_configuration>，只列它自己（单成员）：
      cat > /etc/clickhouse-keeper/keeper_config.xml <<EOF
      <clickhouse><keeper_server>
          <tcp_port>9181</tcp_port><server_id>3</server_id>
          ...
          <coordination_settings><snapshot_distance>50</snapshot_distance></coordination_settings>
          <raft_configuration>
              <server><id>3</id><hostname>node-C</hostname><port>9234</port></server>
          </raft_configuration>
      </keeper_server></clickhouse>
      EOF
(b) 带 --force-recovery flag 重启 keeper 进程（经 image entrypoint 起，
    让它处理用户切换）：
      clickhouse-keeper --config /etc/clickhouse-keeper/keeper_config.xml --force-recovery
(c) 等 mntr 的 zk_server_state 变为 "standalone"（实测 ~3 秒）：
      while [ "$(echo mntr | nc node-C 9181 | grep zk_server_state)" != standalone ]; do sleep 1; done
```

进入 standalone 之后才能扩回 quorum：

```
1. survivor keeper-3 (node-C) 完成上面三步，进入 standalone
2. 选定 2 个候选节点（node-D, node-E）启动 standalone keeper：
   - D 和 E 上的 sentio-node 写入 keeper_config.xml
     （raft_configuration = [survivor + 候选] = [3, 4, 5]）
   - sentio-node 拉起 clickhouse-keeper 进程
3. 在 keeper-3 上用 clickhouse-keeper-client 依次 reconfig add D / E，
   每加一个都等其 lgif 追上 leader（同 §4 的约束）：
      clickhouse-keeper-client -h node-C -p 9181 -q "reconfig add 'server.4=node-D:9234;participant;1'"
      clickhouse-keeper-client -h node-C -p 9181 -q "reconfig add 'server.5=node-E:9234;participant;1'"
4. 等 /keeper/config 变为 [3, 4, 5]，quorum 恢复
5. 所有 CH 更新 <zookeeper> 配置 + SYSTEM RELOAD CONFIG
6. 验证 ReplicatedMergeTree 的 INSERT 重新工作
```

### 需要协议层面的保障

force recovery 是破坏性操作——恢复后以存活的那个节点的元数据为准，可能丢失故障节点上的最近写入（未同步的 part）。所以：

- force recovery 需要通过**链上治理或多签**授权
- 不应该由单个节点自动触发
- 恢复后应该对 replica 做一致性校验（对比 part checksum）

## 6. 多 Keeper 集群分片

全局不是单一一个 Keeper 集群，而是 **M 个互相独立的 3 节点 Raft 集群（shard）**，用户按确定性规则分散到这些 shard 上。

单一 quorum 扛不住全网：所有表的写入协调都挤在一个 Raft group（每次 INSERT = 多数派 RTT），且一个 quorum 丢失会让全网 `ReplicatedMergeTree` 变 read-only。分片把**写吞吐、爆炸半径、跨地域 RTT** 都按 shard 收敛——一个 shard 故障只影响落在它上面的用户，还能把某用户的 keeper shard 放在其 replica 同 region 以降低协调延迟。

§2–§5 描述的就是其中一个 shard 的配置与生命周期；§4 的成员替换、§5 的 force recovery 在每个 shard 内独立执行。

### 用 auxiliary_zookeepers 接线

一个 CH server 同时连多个 keeper 集群：默认 `<zookeeper>` + 若干 `<auxiliary_zookeepers>`（CH 原生能力，非 experimental）。

```xml
<!-- config.d/keeper-address.xml -->
<clickhouse>
    <zookeeper>                          <!-- shard_1 -->
        <node><host>node-A</host><port>9181</port></node>
        <node><host>node-B</host><port>9181</port></node>
        <node><host>node-C</host><port>9181</port></node>
    </zookeeper>
    <auxiliary_zookeepers>
        <keeper_shard_2>
            <node><host>node-F</host><port>9181</port></node>
            <node><host>node-G</host><port>9181</port></node>
            <node><host>node-H</host><port>9181</port></node>
        </keeper_shard_2>
    </auxiliary_zookeepers>
</clickhouse>
```

建表时用 ensemble 名前缀把表路由到指定 shard，无前缀走默认：

```sql
ENGINE = ReplicatedMergeTree('keeper_shard_2:/clickhouse/tables/{shard}/db_user_xyz/events', '{replica}')
```

**为什么用 auxiliary_zookeepers，而不是让每个 CH 只连一个集群**：一个 indexer 同时服务很多用户，这些用户落在不同 shard 上。auxiliary_zookeepers 让同一个节点跨多个 shard 托管表，replica set 可以跨 shard 自由组合。若每个 CH 只连一个集群，就得把机群按 shard 切成互不相交的孤岛——一个 indexer 没法同时属于两个孤岛，等于退回「每个 replica set 自带 keeper」的老问题（2 节点 replica set 凑不出 quorum）。

### 实施约束

- **表→shard 映射必须确定性且全网一致。** 一张表的所有 replica 必须用同一个 ensemble（路径写死在表定义里）；映射规则需上链/p2p 共识，且各节点本地 `auxiliary_zookeepers` 的「名字→物理节点」解析要一致。
- **跨 shard 迁移代价高。** rebalance 时把表从一个 shard 挪到另一个 = 改 zk 路径 = detach + 新 ensemble 重建元数据 + re-fetch part，不是 reconfig 能做的。shard 内换成员（§4/§5）和表换 shard 是两件事。
- **每个 shard 独立运维。** §4 替换、§5 force recovery、监控指标都按 shard 维度各跑一套。

## 7. 备选架构:本地集群 + 代理(两层复制)

> 这是一个**自洽的备选架构**,不是当前采用的方案。当「节点内 CH 级容错 + 本地恢复不污染全局 + 全局只算一份 replica」成为硬需求时,可以考虑它。

### 设计

- **节点内**:多个 CH 实例 + 本地 keeper,组成一个本地 replicated 集群(一张表在本机有多份)。
- **代理**:对上跟全局 keeper 通信,把整个本地集群**伪装成全局视角里的一个 replica**。
- **结果**:同一张表,**节点内 replicated(本地 keeper)+ 节点间 replicated(全局 keeper)**,两层复制并存。

```
全局 keeper ── 把每个 node 当成「一个 replica」
   │
   ├── node-A 的代理  ─┐ (本地 keeper + CH×N,本地 replicated)
   ├── node-B 的代理  ─┤  ← 代理对上是一个 replica,对下是一个集群
   └── node-C 的代理  ─┘
```

### 核心收益

相对单 CH / node,它唯一独有的价值是:**把节点内的复制/恢复完全留在本地,同时对全局只暴露一个干净的 replica。** 具体:

1. **节点内 CH 级容错,恢复走 LAN 不走全局。** 本地某实例崩溃/单盘故障,代理切到存活实例,全局层无感;坏实例从本地兄弟重新同步(loopback/LAN),不需要跨节点、跨 region 拉整份数据。单 CH 方案里 CH 进程一崩,该 node-replica 整体下线,回来还要从别的 node 跨网络追平。
2. **节点内零停机维护。** 本地实例逐个升级/重启,对全局暴露的逻辑 replica 始终在线。
3. **全局账目诚实。** 同机多份不是独立故障域,藏在一个逻辑 replica 后,全局 `insert_quorum`/replica 计数不被同机副本虚高误导。

### 成本:代理是一座「跨两个 ensemble 的 part 级桥」

铁律——一张表的所有 replica 必须共享同一个 ensemble——决定了代理**不可能是薄壳**。本地实例没法既属于本地 keeper 又属于全局 keeper 的同一张表,现实只能是:

- 本地集群是表 `T_local`(本地 ensemble),全局视角是表 `T_global`(全局 ensemble);
- **代理在两者之间双向搬 part**,自己保证:跨域 dedup(本地插入的 part 推到全局后不能弹回重插)、block-id/part-name 对账、两边 log_pointer 映射、桥在传输中途崩溃的两侧一致性;
- 前置实例上至少有一份**数据双存**。

这等于把 ClickHouse 最难的复制逻辑在边界上重写一遍,是本方案真正昂贵、且容易出一致性 bug 的地方。

### 何时值得 / 更便宜的替代

- 只想扛**单盘故障** → 存储层冗余(RAID / 复制卷)垫在单 CH 下面即可,**不用桥**。
- 只想要**节点内多份 + 读扩展** → 本地实例**直接注册成全局 replica**(不要本地 keeper、不要桥),代价是全局复制日志带上节点内 part 流动、quorum 记账要手动扣掉同机副本。
- **只有当「节点内 CH 进程级容错 + 本地恢复不污染全局 + 全局只算一份」整组都要**时,本架构才是唯一能干净拿到的方案。

### 不变的事实

节点级 HA 仍然来自**别的 node**(全局层);本地这层**不增加抗整机宕的能力**,它增加的是「抗节点内故障 + 本地运维优雅 + 全局视图干净」。

### 选型结论:推荐当前方案,本架构仅作备选

权衡下来,**默认应选当前方案(单 CH / node + 全局 keeper),本架构只在很窄的条件下才值得**。理由:

- **收益窄**:本架构多给的全是**节点内**的优雅(CH 级容错、LAN 内恢复、本地零停机升级、账目干净),一个都**不增加抗整机宕的 HA**;QPS 也不涨(瓶颈是全局协调 + 跨节点数据搬运,两个方案共享)。
- **成本巨大**:代理是一座跨两个 ensemble 的 part 级桥,等于把 ClickHouse 最难、最易出一致性 bug 的复制逻辑在边界上**重写一遍**。这恰恰违背了 §1 选 ReplicatedMergeTree 的初衷——**就是为了不自建复制层**。
- **收益大多有更便宜的拿法**:抗单盘故障用 RAID / 复制卷;节点重启抖动本就被别的 node 兜住;读扩展跨 node 加 replica(顺带给 HA)或本地实例直接挂全局 keeper(不要本地 keeper、不要桥)。

**仅当以下三条同时成立**才考虑本架构:① 一个 node 本身就是高配大机、内部必须多 CH 做进程级隔离/升级;② 跨节点副本很少、任何 node-replica 的短暂掉线都不可接受;③ 团队有能力长期维护一个正确的 part 级桥。对节点是普通 indexer 的去中心化网络,这三条基本不会同时成立。

> 原则:**当原生复制够用时,别在它上面再叠一层自己的复制。** 当前方案就是"够用"的那种情况。

## 8. 网络拓扑要求

启用本方案后，每个 sentio node 涉及以下端口：

| 端口 | 进程 | 互通范围 | 用途 |
|------|------|---------|------|
| 9000 (TCP) | clickhouse-server | 客户端 → CH | CH native 协议 |
| 9009 (TCP) | clickhouse-server | **CH ↔ CH** | interserver 协议（part 复制） |
| 8123 (HTTP) | clickhouse-server | 客户端 → CH | CH HTTP 接口 |
| 9181 (TCP) | clickhouse-keeper | **所有 CH → 所有 keeper** | keeper client 端口（CH 连 keeper，也是 `clickhouse-keeper-client` 执行 reconfig 的端口） |
| 9234 (TCP) | clickhouse-keeper | **keeper ↔ keeper** | keeper Raft 端口（选举、日志复制） |

**9009 端口必须在 replica 之间互通。** part 数据通过 CH 内部的 interserver HTTP 协议在节点间直接传输，不走 Keeper。

**9181 端口必须从所有 CH server 可达到所有 keeper 节点。** 否则纯 CH 节点（D、E）无法连上 keeper。

**9234 端口只需在 keeper 节点之间互通。** Raft 选举和日志复制走这个端口，与 CH server 无关。

## 9. Keeper 池成员选择

在去中心化网络中，哪些 node 运行 keeper 不能由中心化指定。节点成为 keeper 提供者就是**写一份 keeper 配置文件，由 sentio-node 拉起 clickhouse-keeper 进程**。

### 方案 A：随机选取 + 轮换

- 每 N 个 epoch，从活跃 indexer 中随机选 3 个作为 keeper 提供者
- 选中节点写入 keeper_config.xml 并启动 clickhouse-keeper 进程
- 未选中节点先等 reconfig remove 完成，再停止 clickhouse-keeper 进程
- 所有 CH 的 `<zookeeper>` 配置随之更新
- 优点：公平，无中心化指定
- 缺点：频繁换 keeper 会导致 CH 频繁断连重连 Keeper

### 方案 B：质押押金排名选取

- 按 indexer 的 `$ST` 质押量排序，前 3 名自动成为 keeper 提供者
- keeper 节点获得额外的手续费分成作为激励
- 节点退出时，质押排名第 4 补上——第 4 名自动写入 keeper.xml + reload
- 优点：经济激励自然选择最可靠的节点
- 缺点：强者恒强，小节点没机会

### 方案 C：志愿者制

- 节点自愿报名成为 keeper 提供者
- 网络从报名的节点中选取 3 个
- 被选中的节点获得额外奖励
