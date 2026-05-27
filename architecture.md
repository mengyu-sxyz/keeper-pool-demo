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

选取若干 sentio node。每个这样的 node 由 sentio-node 拉起一个**独立的 `clickhouse-keeper` 进程**（跟 `clickhouse-server` 完全分离），所有 keeper 进程组成一个全局 Raft 集群。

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
阶段 2: 候选节点启动 standalone keeper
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
              <raft_configuration>
                  <server><id>1</id><hostname>node-A</hostname><port>9234</port></server>
                  <server><id>3</id><hostname>node-C</hostname><port>9234</port></server>
                  <server><id>4</id><hostname>node-D</hostname><port>9234</port></server>
              </raft_configuration>
          </keeper_server>
      </clickhouse>
      EOF
  - sentio-node 拉起 clickhouse-keeper 进程：
      systemctl start clickhouse-keeper        # 或 sentio-node 直接 spawn
  - keeper-4 启动后加入 Raft 集群，等待被 leader 识别
                              │
                              ▼
阶段 3: online reconfig（4LW 命令）
  - 在现存的 leader（A 或 C）上执行：
      echo "rcfg add server(id=4, hostname=node-D, port=9234)" | nc localhost 9181
      echo "rcfg remove server(id=2)" | nc localhost 9181
  - Raft 集群变为：keeper-1(A), keeper-3(C), keeper-4(D)
  - 新选 leader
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
- **阶段 4 的 `<zookeeper>` 更新不需要重启 CH。** `SYSTEM RELOAD CONFIG` 会重新连接 keeper 集群（会有秒级 session 抖动，写入短暂只读）。
- **整个替换过程接近零停机。** 写入通过存活的 replica 继续，不依赖故障节点；只有 zookeeper 地址切换时有秒级窗口。

### 配置持久化

`SYSTEM RELOAD CONFIG` 只会重新读取已存在的配置文件，不会自动修改它们。`<zookeeper>` 段更新的完整流程是：

- 写文件（`/etc/clickhouse-server/config.d/keeper-address.xml`）
- `SYSTEM RELOAD CONFIG` 让当前进程生效
- 持久化保证 CH 重启后仍然读到新地址

keeper 进程自己的配置文件（`/etc/clickhouse-keeper/keeper_config.xml`）也由 sentio-node 写入并持久化，但**不依赖 reload**：keeper 进程的成员变更走 `rcfg` 4LW 命令，配置文件只是用来保证进程重启后能正确加入集群。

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
     - 等 rcfg remove 完成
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

利用 ClickHouse Keeper 的 **force recovery** 模式：

```
# 向存活的 keeper 节点发送 rcvr 4LW 命令
echo "rcvr" | nc localhost 9181

# 或者重启 keeper 进程时带 force-recovery 参数
clickhouse-keeper --config /etc/clickhouse-keeper/keeper_config.xml --force-recovery
```

这会让存活的 keeper-3 单节点进入 recovery 模式，允许强制修改 raft 配置：

```
1. 在 keeper-3 (node-C) 上执行 force recovery
2. 选定 2 个候选节点（node-D, node-E）启动 standalone keeper：
   - D 和 E 上的 sentio-node 写入 keeper_config.xml（含 A、C、D、E）
   - sentio-node 拉起 clickhouse-keeper 进程
3. 在 keeper-3 上通过 rcfg 添加 D 和 E
4. quorum 恢复：keeper-3(C), keeper-4(D), keeper-5(E)
5. 退出 recovery 模式
6. 所有 CH 更新 <zookeeper> 配置 + SYSTEM RELOAD CONFIG
```

### 需要协议层面的保障

force recovery 是破坏性操作——恢复后以存活的那个节点的元数据为准，可能丢失故障节点上的最近写入（未同步的 part）。所以：

- force recovery 需要通过**链上治理或多签**授权
- 不应该由单个节点自动触发
- 恢复后应该对 replica 做一致性校验（对比 part checksum）

## 6. 与现有架构的关系

### 这个方案在解决什么

| 问题 | 之前的方案（user-data-ha.md） | 本方案 |
|------|---------------------------|--------|
| USER 数据如何跨节点同步 | housegate 多路写入 | **ReplicatedMergeTree 自动同步** |
| 数据一致性 | housegate 应用层保障 | ClickHouse 内部 Raft + deduplication 保障 |
| 写入延迟 | 最慢 replica 决定 | Keeper 协调 + 并行复制 |
| 跨节点网络 | housegate 连所有 CH，不需 CH 间互联 | **CH 间需要互联**（复制走 CH 内部协议） |
| Keeper 依赖 | 不需要 | **需要全局 Keeper 池**（standalone 进程） |

### 选择依据

本方案和 housegate 多路写是**互斥的两种方案**。选择哪个取决于对以下因素的权衡：

| 因素 | ReplicatedMergeTree + Keeper 池 | housegate 多路写 |
|------|-------------------------------|-----------------|
| CH 间网络要求 | 需要（part 复制走 CH 内部 9009 端口） | 不需要 |
| 全局依赖 | 全局 Keeper 池（standalone 进程） | 无（housegate 直接管理所有 CH） |
| 一致性保证 | ClickHouse 内置 dedup + quorum | 应用层控制 |
| 实现成本 | 低（利用 CH 原生能力） | 高（自建多路同步逻辑） |
| 运维复杂度 | 需管理 Keeper 池 + force-recovery | 纯应用层，无需协调服务 |
| 去中心化程度 | 🟡 全局 Keeper 池是共享依赖 | ✅ 每个节点完全自治 |

### 共存方案（推荐）

```
PROCESSOR 数据 → 确定性冗余（不变）
USER 数据     → ReplicatedMergeTree（本方案）
                ←→ 但需要 CH 间网络互通 + 全局 Keeper 池
```

如果网络不允许 CH 间互通（防火墙、NAT），则回退到 housegate 多路写（user-data-ha.md 的方案）。

## 7. 网络拓扑要求

启用本方案后，每个 sentio node 涉及以下端口：

| 端口 | 进程 | 互通范围 | 用途 |
|------|------|---------|------|
| 9000 (TCP) | clickhouse-server | 客户端 → CH | CH native 协议 |
| 9009 (TCP) | clickhouse-server | **CH ↔ CH** | interserver 协议（part 复制） |
| 8123 (HTTP) | clickhouse-server | 客户端 → CH | CH HTTP 接口 |
| 9181 (TCP) | clickhouse-keeper | **所有 CH → 所有 keeper** | keeper client 端口（CH 连 keeper，接受 `rcfg` 4LW） |
| 9234 (TCP) | clickhouse-keeper | **keeper ↔ keeper** | keeper Raft 端口（选举、日志复制） |

**9009 端口必须在 replica 之间互通。** part 数据通过 CH 内部的 interserver HTTP 协议在节点间直接传输，不走 Keeper。

**9181 端口必须从所有 CH server 可达到所有 keeper 节点。** 否则纯 CH 节点（D、E）无法连上 keeper。

**9234 端口只需在 keeper 节点之间互通。** Raft 选举和日志复制走这个端口，与 CH server 无关。

## 8. Keeper 池成员选择

在去中心化网络中，哪些 node 运行 keeper 不能由中心化指定。节点成为 keeper 提供者就是**写一份 keeper 配置文件，由 sentio-node 拉起 clickhouse-keeper 进程**。

### 方案 A：随机选取 + 轮换

- 每 N 个 epoch，从活跃 indexer 中随机选 3 个作为 keeper 提供者
- 选中节点写入 keeper_config.xml 并启动 clickhouse-keeper 进程
- 未选中节点先等 rcfg remove 完成，再停止 clickhouse-keeper 进程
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

## 9. 与 user-data-ha.md 的关系

本方案是对 user-data-ha.md 的补充方案。两个文档描述了两种可选的 USER 数据 HA 路径：

| 条件 | 适用方案 | 文档 |
|------|---------|------|
| CH 间 9009 互通 + 接受全局 Keeper 池 | ReplicatedMergeTree | 本文档 |
| CH 间网络隔离 / 不接受全局依赖 | housegate 多路写 | user-data-ha.md |

两个方案可以共存——不同用户可以选择不同的 HA 模式。
