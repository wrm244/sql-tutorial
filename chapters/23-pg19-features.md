# 第 23 章 PostgreSQL 19 新特性

> **版本基准**：PostgreSQL 19（Release 19，2026-11-19 发布）。
> 本章所有“PG19 新特性”均以官方 Release Notes 与 PostgreSQL 19 文档为准；涉及旧版本差异的地方会明确标注“自 PG X.Y 起支持”或“PG18 对比行为”。
> 验证环境：PG 19.0（Homebrew，端口 5433），部分行为与 PG 18.6（端口 5432）做了对照。示例数据库为 `pgbook`，第 2 章的 `shop` schema 已存在。

PostgreSQL 19 不是一个“推翻旧世界”的大版本，而是一次非常务实的能力升级：它把 DBA 日常最痛的**表膨胀整理**、复制场景的**读写一致性**、逻辑复制的**序列与启用门槛**、SQL 编写中的**幂等插入与空值处理**，以及**可观测性**补齐到了主线功能里。本章按“维护 → 一致性 → 复制 → SQL → 导入导出 → 监控与优化 → 实战”的顺序展开，每个特性都给出可运行 SQL、实测输出、适用场景与踩坑点。

```mermaid
flowchart LR
    A[PostgreSQL 19] --> B[维护与存储]
    A --> C[复制与一致性]
    A --> D[SQL 与数据导入导出]
    A --> E[监控与优化器]
    B --> B1[REPACK / REPACK CONCURRENTLY]
    B --> B2[并行 autovacuum 索引与评分]
    C --> C1[WAIT FOR LSN]
    C --> C2[序列逻辑复制]
    C --> C3[wal_level=replica 自动启用逻辑复制]
    D --> D1[ON CONFLICT DO SELECT]
    D --> D2[IGNORE NULLS / CHECK ENFORCED]
    D --> D3[COPY JSON / ON_ERROR / HEADER N]
    E --> E1[pg_stat_recovery / pg_stat_lock]
    E --> E2[pg_stat_progress_repack]
    E --> E3[EXPLAIN IO / pg_plan_advice]
```

## 23.1 版本定位、兼容性变化与实验环境

### 23.1.1 Release 19 的主要方向

官方 Release 19 的重点可以归为以下几组：

| 方向 | 关键变化 | 解决的问题 |
|---|---|---|
| 表维护 | `REPACK`、`REPACK CONCURRENTLY` | 替代 `VACUUM FULL` / `CLUSTER` 做整表重写，并支持在线重写 |
| 读写一致性 | `WAIT FOR LSN` | 应用在只读副本上等待指定 LSN 回放完成，实现 read-your-writes |
| 逻辑复制 | 序列值复制、`FOR ALL TABLES EXCEPT`、`wal_level=replica` 下自动启用逻辑复制、冲突保留选项 | 降低逻辑复制配置门槛，支持跨节点序列与部分表发布 |
| SQL 能力 | `ON CONFLICT DO SELECT`、窗口函数 `IGNORE NULLS`、`CHECK ... ENFORCED/NOT ENFORCED`、虚拟列 `SET EXPRESSION` | 把常见应用模式变成原生 SQL |
| 导入导出 | `COPY TO ... FORMAT json [FORCE_ARRAY]`、`COPY FROM ... ON_ERROR`、多行 `HEADER` | 让数据导入导出更可控 |
| 监控与性能 | `pg_stat_recovery`、`pg_stat_lock`、`pg_stat_progress_repack`、`pg_stat_autovacuum_scores`、`EXPLAIN (ANALYZE, IO)`、`pg_plan_advice` | 提升等待、恢复、维护与计划的可观测性 |
| 优化器 | NOT IN / LEFT JOIN 反连接、哈希连接 NULL 键、增量排序、扩展统计支持虚拟列、FK 检查加速 | 常见查询形态执行更高效 |
| 默认值调整 | `jit=off`、`max_locks_per_transaction=128`、TOAST 默认 `lz4`、`log_lock_waits=on` | 减少默认配置下的意外开销或盲区 |

### 23.1.2 升级前必须核对的不兼容变化

新特性之外，升级评估更重要的是**行为变化**。下面这些变化在 PG19 中会影响已有应用、监控脚本或备份恢复流程：

| 变化 | PG19 行为 | 影响与建议 |
|---|---|---|
| `standard_conforming_strings` | 服务器强制为 `on`，`escape_string_warning` 参数移除 | 旧 `pg_dump` 若输出 `SET standard_conforming_strings = off`，该 dump 在 PG19 上可能无法正确载入；升级前用新版本 `pg_dump` 重新导出 |
| `json_array()` 空子查询 | 空结果返回 `[]`，旧版本返回 `NULL` | 依赖 `NULL` 判断的 SQL 需检查；可显式处理 `COALESCE` / `CASE` |
| `inet`/`cidr` 默认索引操作符类 | 从 `btree_gist` 改为 GiST | 旧 `btree_gist` 的 inet/cidr 索引可能产生漏行；`pg_upgrade` 会拒绝此类升级，需先 `DROP INDEX`，升级后重建 |
| `max_locks_per_transaction` 默认值 | 64 → 128 | 锁表容量增加，共享内存需求略增；显式配置过的实例不受影响 |
| JIT 默认值 | `jit=off` | 默认不再自动 JIT 编译查询；需要 JIT 的 OLAP 场景显式开启 |
| `io_workers` | 移除，改为 `io_min_workers`、`io_max_workers`、`io_worker_idle_timeout`、`io_worker_launch_interval` | 旧配置文件/监控脚本若引用 `io_workers` 需迁移 |
| `pg_stat_subscription_stats` | `sync_error_count` 更名为 `sync_table_error_count`，新增 `sync_seq_error_count` | 监控查询需更新列名 |
| wait event | `BUFFERPIN` → `BUFFER`，`BufferPin` → `BufferCleanup`，`BufferContent` 移除并细化 | 事件等待分析脚本需要更新映射 |
| `COPY FROM ... WHERE` | 禁止引用系统列 | 旧脚本用 `WHERE` 过滤系统列会报错，改在查询或导入前处理 |
| MD5 认证与密码过期 | MD5 登录成功会发警告；`password_expiration_warning_threshold` 默认 7 天 | 建议迁移 `scram-sha-256`；监控过期告警日志 |
| RADIUS 认证 | 移除 | 使用 RADIUS 的环境必须迁移认证方式 |
| postgres_fdw 会话参数 | 自动传递 `READ ONLY` / `DEFERRABLE` | 依赖远程写操作的应用需检查事务设置 |
| `pg_stat_progress_vacuum` / `analyze` | 新增 `mode`、`started_by`（analyze 为 `started_by`） | 现有监控可增加“谁触发、以什么模式运行”的字段 |
| 全文检索 / pg_trgm 排序规则 | 使用数据库 locale provider | 非 C locale 下索引行为可能有差异，升级后重建相关索引并回归 |
| `fuzzystrmatch` | 非 ASCII 行为改变 | 含中文/重音字符的相似度结果需重测 |
| `MULE_INTERNAL` | 编码移除 | 使用该编码的旧库需先转换编码 |

完整的不兼容项、函数变化和性能改动以官方 Release 19 为准；生产升级前务必用 `pg_upgrade --check` 或逻辑复制的试升级环境验证。

### 23.1.3 实验环境与统一 setup

以下 SQL 建立本章使用的 `pg19` schema 和全部实验表。**本章后续 SQL 都默认从这份 setup 开始顺序执行**。表名均使用 `pg19.` 限定，单独复制某个 SQL 块到新会话也能运行。

```sql
DROP SCHEMA IF EXISTS pg19 CASCADE;
CREATE SCHEMA pg19;
SET search_path TO pg19, shop, public;

CREATE TABLE pg19.repack_demo (
    id int PRIMARY KEY,
    payload text
);
INSERT INTO pg19.repack_demo
SELECT g, repeat(md5(g::text), 8) FROM generate_series(1, 50000) AS g;
DELETE FROM pg19.repack_demo WHERE id % 5 <> 0;

CREATE TABLE pg19.upsert_demo (
    email text PRIMARY KEY,
    name text NOT NULL,
    login_count int NOT NULL DEFAULT 0
);

CREATE TABLE pg19.window_demo (
    id int PRIMARY KEY,
    val int
);
INSERT INTO pg19.window_demo VALUES
(1, 10), (2, NULL), (3, 30), (4, NULL), (5, 50), (6, 60);

CREATE TABLE pg19.check_demo (
    id int PRIMARY KEY,
    amount numeric CHECK (amount >= 0)
);
INSERT INTO pg19.check_demo VALUES (1, 10), (2, 20);

CREATE TABLE pg19.copy_demo (
    id int PRIMARY KEY,
    name text,
    amount numeric
);
INSERT INTO pg19.copy_demo VALUES
(1, 'Alice', 10.50), (2, 'Bob', NULL), (3, 'Carol', 30.00);

CREATE TABLE pg19.items (
    id int PRIMARY KEY,
    name text NOT NULL
);
INSERT INTO pg19.items VALUES (1, 'item-a'), (2, 'item-b');

CREATE SEQUENCE pg19.demo_seq START WITH 10;

CREATE TABLE pg19.no_pk (id integer);

CREATE TABLE pg19.copy_bad (
    id int PRIMARY KEY,
    amount numeric
);

CREATE TABLE pg19.virtual_demo (
    id int PRIMARY KEY,
    qty int,
    price int,
    total int GENERATED ALWAYS AS (qty * price) VIRTUAL,
    CHECK (total >= 0)
);
INSERT INTO pg19.virtual_demo (id, qty, price) VALUES (1, 2, 3);

ANALYZE pg19.repack_demo;
ANALYZE pg19.upsert_demo;
ANALYZE pg19.window_demo;
ANALYZE pg19.check_demo;
ANALYZE pg19.copy_demo;
ANALYZE pg19.items;
ANALYZE pg19.no_pk;
ANALYZE pg19.copy_bad;
ANALYZE pg19.virtual_demo;
```

`repack_demo` 先插入 50000 行、删除其中 40000 行，留下 10000 行和大量死元组，用来观察 `REPACK` 对物理空间与碎片的影响。`virtual_demo` 的 `VIRTUAL` 生成列自 PG18 起支持，但 PG19 进一步允许在带 `CHECK` 约束时使用 `ALTER COLUMN ... SET EXPRESSION`。

## 23.2 REPACK 与 REPACK CONCURRENTLY

### 23.2.1 VACUUM、VACUUM FULL、CLUSTER 与 REPACK 的区别

普通 `VACUUM` 只清理死元组、回收页内空间，通常不缩小表文件；`VACUUM FULL` 和 `CLUSTER` 会整表重写，但会持有强锁、耗时且对并发不友好。PG19 新增的 `REPACK` 把“重写表 + 重建索引”做成一条正式命令，并提供 `CONCURRENTLY` 模式，在大部分阶段只持有 `SHARE UPDATE EXCLUSIVE` 锁。

| 方式 | 是否重写表 | 是否重建索引 | 主要锁 | 在线程度 | 适用场景 |
|---|---|---|---|---|---|
| `VACUUM` | 否 | 否 | 较弱 | 高 | 日常回收死元组、冻结 |
| `VACUUM FULL` | 是 | 是 | `ACCESS EXCLUSIVE` | 低 | 停机维护、彻底回收空间 |
| `CLUSTER` | 是 | 是 | `ACCESS EXCLUSIVE` | 低 | 按索引重排物理顺序 |
| `REPACK` | 是 | 是 | 主要是 `ACCESS EXCLUSIVE` | 需维护窗口 | 替代 `VACUUM FULL` / `CLUSTER` |
| `REPACK CONCURRENTLY` | 是 | 是 | 大部分阶段 `SHARE UPDATE EXCLUSIVE`，收尾短暂强锁 | 较高 | 在线整理，有主键/identity index 的表 |

```mermaid
flowchart TD
    A[发现表/索引膨胀] --> B{允许维护窗口?}
    B -- 是 --> C[REPACK]
    B -- 否 --> D{表有主键或 identity index?}
    D -- 是 --> E[REPACK CONCURRENTLY]
    D -- 否 --> F[先补主键/唯一索引，或安排停机维护]
    C --> G[事后 ANALYZE 并观察 pg_stat_progress_repack]
    E --> G
```

### 23.2.2 语法、权限与选项

语法概览（示意，非完整可执行语句）：

```text
REPACK [ ( option [, ...] ) ] [ table_name [ ( column_name [, ...] ) ] ]
    [ USING INDEX index_name ]

option:
    VERBOSE
    ANALYZE
    CONCURRENTLY
```

- **权限**：需要对象上的 `MAINTAIN` 权限（表 owner 默认具备；也可 `GRANT MAINTAIN`）。
- **不写表名**：处理当前数据库中当前用户有 `MAINTAIN` 权限的所有表/物化视图；不能放在事务块中，也不能与 `CONCURRENTLY` 合用。
- `USING INDEX`：按指定索引的排序重排数据，相当于用新语法做 clustering；适合维护物理顺序。
- `VERBOSE`：输出重写与索引重建的详细 INFO；`ANALYZE`：重写后重新收集统计信息。
- `CONCURRENTLY`：在线重写；通过 logical decoding 捕获并发 DML，需要复制槽资源。

### 23.2.3 实测：REPACK 常规模式

```sql
SELECT count(*) FROM pg19.repack_demo;
SELECT pg_size_pretty(pg_relation_size('pg19.repack_demo')) AS table_size,
       pg_size_pretty(pg_total_relation_size('pg19.repack_demo')) AS total_size;

REPACK (VERBOSE, ANALYZE) pg19.repack_demo;

SELECT pg_size_pretty(pg_relation_size('pg19.repack_demo')) AS table_size,
       pg_size_pretty(pg_total_relation_size('pg19.repack_demo')) AS total_size;
```

示例输出（`VERBOSE` 的 INFO 在 psql 中显示在结果之间；具体行数、页数、耗时随环境和版本略有差异）：

```text
 count 
-------
 10000
(1 row)

 table_size | total_size 
------------+------------
 14 MB      | 16 MB
(1 row)

INFO:  repacking "pg19.repack_demo" in physical order
INFO:  "pg19.repack_demo": found 18 removable, 10000 nonremovable row versions in 1852 pages
DETAIL:  0 dead row versions cannot be removed yet.
INFO:  analyzing "pg19.repack_demo"
INFO:  "repack_demo": scanned 371 of 371 pages, containing 10000 live rows and 0 dead rows; 10000 rows in sample, 10000 estimated total rows
WAL usage: 10 records, 0 full page images, 4579 bytes, 0 full page image bytes, 0 buffers full
REPACK

 table_size | total_size 
------------+------------
 2968 kB    | 3216 kB
(1 row)
```

可以看到：重写前表占 14 MB、总占用 16 MB；重写后表降到 2968 kB、总占用 3216 kB。`REPACK` 还顺带清理了 dead tuples 并重建索引，因此“表 + 索引”的总空间都显著下降。

### 23.2.4 实测：REPACK CONCURRENTLY

先在剩余数据中再删除一半，然后执行在线重写：

```sql
DELETE FROM pg19.repack_demo WHERE id % 10 = 0;

REPACK (CONCURRENTLY, VERBOSE) pg19.repack_demo;

SELECT pg_size_pretty(pg_relation_size('pg19.repack_demo')) AS table_size,
       pg_size_pretty(pg_total_relation_size('pg19.repack_demo')) AS total_size;
```

示例输出：

```text
DELETE 5000
INFO:  repacking "pg19.repack_demo" in physical order
INFO:  "pg19.repack_demo": found 0 removable, 5000 nonremovable row versions in 371 pages
DETAIL:  0 dead row versions cannot be removed yet.
REPACK

 table_size | total_size 
------------+------------
 1536 kB    | 1696 kB
(1 row)
```

**没有主键/identity index 的表**不能做并发 REPACK。下面是对 `pg19.no_pk` 尝试时的真实报错（仅作展示，不放入可执行 SQL 块）：

```text
ERROR:  cannot execute REPACK (CONCURRENTLY) on relation "no_pk"
DETAIL:  Relation "no_pk" has no identity index.
```

### 23.2.5 观察进度：`pg_stat_progress_repack`

PG19 新增系统视图 `pg_stat_progress_repack`，在另一个会话执行 `REPACK` 时可查询：

```sql
SELECT pid, command, phase,
       heap_tuples_scanned, heap_tuples_inserted,
       heap_tuples_updated, heap_tuples_deleted,
       heap_blks_scanned, index_rebuild_count
FROM pg_stat_progress_repack;
```

当前没有 REPACK 运行时返回 0 行：

```text
 pid | command | phase | heap_tuples_scanned | heap_tuples_inserted | heap_tuples_updated | heap_tuples_deleted | heap_blks_scanned | index_rebuild_count 
-----+---------+-------+---------------------+----------------------+---------------------+---------------------+-------------------+---------------------
(0 rows)
```

该视图包含 `pid`、`datid`、`datname`、`relid`、`command`、`phase`、`repack_index_relid`、`heap_tuples_scanned`、`heap_tuples_inserted`、`heap_tuples_updated`、`heap_tuples_deleted`、`heap_blks_total`、`heap_blks_scanned`、`index_rebuild_count` 等列；结合 `pg_stat_activity` 可以判断 REPACK 处于扫描、复制还是索引重建阶段。

### 23.2.6 并发语义、限制与生产注意事项

`REPACK CONCURRENTLY` 的并发行为需要准确理解：

- 启动和收尾的短暂阶段需要 `ACCESS EXCLUSIVE` 锁；中间大量工作使用 `SHARE UPDATE EXCLUSIVE`。因此它不能完全替代停机维护，但比 `VACUUM FULL` 对在线业务更友好。
- 重写期间发生的并发变化由 logical decoding 捕获并重放到新表，因此需要**复制槽/逻辑解码**；相关资源上限由 `max_repack_replication_slots` 控制（默认 5）。
- 它**不是 MVCC-safe 的**：在 REPACK 提交之后、REPACK 事务开始之前已经启动的 REPEATABLE READ / SERIALIZABLE 快照，可能看到“空表”或旧数据。长事务应用要避免与并发 REPACK 同时存在。
- 不能在事务块内执行（常规和并发模式都不行）；`CONCURRENTLY` 不能用于非表对象、UNLOGGED 表、分区表、没有主键或 identity index 的表、系统/TOAST 表、非 heap 表、标记为 `user_catalog_table` 的表等。
- 并发模式需要额外磁盘空间存放新表/索引；并发变化的追踪不占用 `maintenance_work_mem`，但变更过多会失败（官方给出约 1.04 亿行变更的上限），DDL 与特殊表状态也可能导致失败；重试前需检查残留对象。
- `REPACK` 会拒绝无效索引；执行时内部会把 `search_path` 临时设为 `pg_catalog, pg_temp`，避免被用户对象干扰。
- 旧命令 `VACUUM FULL`、`CLUSTER` 仍然保留，并没有被移除；常规 `VACUUM` 仍是日常维护的基础。

**生产建议**：

1. 维护前记录 `pg_relation_size` / `pg_total_relation_size`，执行后对比效果；
2. 为 `REPACK` 预留足够的磁盘空间（约等于表加索引大小）；
3. 适当调大 `maintenance_work_mem`，但不要把 `REPACK CONCURRENTLY` 的内存估算等同于 `VACUUM FULL`；
4. 大表在线重写前检查长事务、复制槽、`max_repack_replication_slots` 与业务 DDL；
5. 完成后检查 `ANALYZE`，必要时重建统计信息；并在监控中纳入 `pg_stat_progress_repack`。

## 23.3 INSERT ... ON CONFLICT DO SELECT

### 23.3.1 原子 get-or-create

在“先查再插”的写法里，两个并发请求可能同时查不到，然后一个插入成功、另一个唯一键冲突。过去的变通通常是：

- `INSERT ... ON CONFLICT DO NOTHING RETURNING ...`：冲突时返回 0 行，应用还要再 `SELECT`，期间可能有并发修改；
- `INSERT ... ON CONFLICT DO UPDATE SET ... = excluded...`：能返回行，但即使值没变也会产生一次真实 UPDATE，带来死元组、WAL 和行锁，长期造成表膨胀。

PG19 新增 `ON CONFLICT DO SELECT`：冲突时**不修改行、不产生新元组**，直接返回冲突行，并且必须带 `RETURNING`。它把“存在就返回，不存在就插入”的组合变成一条原子语句。

### 23.3.2 实测：首次插入、冲突返回与锁行为

```sql
INSERT INTO pg19.upsert_demo (email, name, login_count)
VALUES ('alice@example.com', 'Alice', 1)
RETURNING email, name, login_count, ctid;

INSERT INTO pg19.upsert_demo (email, name, login_count)
VALUES ('alice@example.com', 'Alice-again', 99)
ON CONFLICT (email) DO SELECT
RETURNING email, name, login_count, ctid;

INSERT INTO pg19.upsert_demo (email, name)
VALUES ('bob@example.com', 'Bob')
RETURNING email, name, login_count, ctid;

SELECT email, name, login_count
FROM pg19.upsert_demo
ORDER BY email;
```

示例输出（`ctid` 展示物理位置；验证环境为 fresh schema）：

```text
       email       |  name   | login_count | ctid  
-------------------+---------+-------------+-------
 alice@example.com | Alice   |           1 | (0,1)
(1 row)

INSERT 0 1
       email       |  name   | login_count | ctid  
-------------------+---------+-------------+-------
 alice@example.com | Alice   |           1 | (0,1)
(1 row)

INSERT 0 1
      email       | name | login_count | ctid  
------------------+------+-------------+-------
 bob@example.com  | Bob  |           0 | (0,2)
(1 row)

INSERT 0 1
       email       |  name   | login_count 
-------------------+---------+-------------
 alice@example.com | Alice   |           1
 bob@example.com   | Bob     |           0
(2 rows)
```

注意冲突插入返回的是**原有的** `Alice / 1 / (0,1)`，不是请求中的 `Alice-again / 99`；`ctid` 未变化，说明没有产生新元组。`DO SELECT` 只在冲突分支生效，新插入仍按正常 INSERT 执行。

还可以在 `DO SELECT` 上添加 `WHERE` 与行锁：

```sql
INSERT INTO pg19.upsert_demo (email, name)
VALUES ('alice@example.com', 'ignored')
ON CONFLICT (email) DO SELECT
WHERE pg19.upsert_demo.login_count > 100
RETURNING email, name, login_count;

INSERT INTO pg19.upsert_demo (email, name)
VALUES ('alice@example.com', 'ignored')
ON CONFLICT (email) DO SELECT FOR UPDATE
RETURNING email, name, login_count;
```

示例输出：

```text
 email | name | login_count 
-------+------+-------------
(0 rows)

INSERT 0 0
       email       | name  | login_count 
-------------------+-------+-------------
 alice@example.com | Alice |           1
(1 row)

INSERT 0 1
```

`DO SELECT` 后不加 `RETURNING` 会直接报错（展示用，不执行）：

```text
ERROR:  ON CONFLICT DO SELECT requires a RETURNING clause
```

### 23.3.3 语义、权限和限制

- **必须带 `RETURNING`**；否则语句无法返回冲突行，也没有其他效果。
- 冲突行可以使用 `FOR UPDATE`、`FOR NO KEY UPDATE`、`FOR SHARE`、`FOR KEY SHARE`，并可配合 `WHERE` 筛选；这会影响冲突行的锁模式，使用时注意与业务事务的锁等待关系。
- 权限要求：需要表上的 `SELECT` 权限；如果锁定模式需要更新锁（如 `FOR UPDATE` / `FOR NO KEY UPDATE`），还需要 `UPDATE` 权限。
- 排除约束（`EXCLUSION CONSTRAINT`）不能作为 `ON CONFLICT` 的仲裁器；这一点与普通 `ON CONFLICT` 的限制一致。
- `DO SELECT` 适合“存在即返回”“幂等注册”“首次创建配置行”等场景；需要递增计数、更新时间戳等**仍然应该用 `DO UPDATE`**，不要为了避免写而把业务更新省掉。
- 与 `DO NOTHING` 相比，它避免了二次查询和查询与插入之间的竞态；与“空更新” `DO UPDATE` 相比，它避免了无意义的行版本和膨胀。

| 写法 | 冲突时返回行 | 是否写新行版本 | 额外查询 | 适用 |
|---|---|---|---|---|
| `DO NOTHING RETURNING` | 否 | 否 | 需要 | 只关心插入是否成功 |
| `DO UPDATE SET ...` | 是 | 是 | 不需要 | 需要更新计数/时间戳 |
| `DO SELECT RETURNING` | 是 | 否 | 不需要 | get-or-create、幂等返回 |

## 23.4 WAIT FOR LSN：只读副本上的 read-your-writes

### 23.4.1 要解决的问题

在异步或半同步流复制中，主库提交成功后，只读副本可能还没回放到对应 LSN。如果应用刚在主库写入，立刻路由到副本读取，就会读到旧值。传统做法是固定 `pg_sleep` 或让应用自己轮询 `pg_last_wal_replay_lsn()`；PG19 把“等待某个 LSN 回放完成”做成 SQL 语句 `WAIT FOR LSN`。

```mermaid
sequenceDiagram
    participant App as 应用
    participant P as 主库
    participant S as 只读副本
    App->>P: INSERT/UPDATE + COMMIT
    P-->>App: 返回写入 LSN
    App->>S: WAIT FOR LSN '...' (standby_replay)
    S->>S: 等待 recovery 回放到该 LSN
    S-->>App: status = success / timeout / not in recovery
    App->>S: SELECT 读取刚写入的数据
```

### 23.4.2 语法与模式

```text
WAIT FOR LSN 'lsn'
    [ WITH ( MODE 'mode' [, TIMEOUT 'timeout'] [, NO_THROW] ) ]
```

- `MODE`：
  - `standby_replay`（默认）：只在 recovery 中允许，等待 WAL 被回放至目标 LSN 或更远；
  - `standby_write`：等待 WAL 写入 standby 文件系统；
  - `standby_flush`：等待 standby 刷盘；
  - `primary_flush`：只在主库（非 recovery）允许，等待 WAL 在 primary 刷盘；
- `TIMEOUT`：默认 0 表示无限等待；可写毫秒数或带单位字符串（如 `'100ms'`、`'1s'`），最大 2147483647 毫秒；小于 0.5 毫秒会舍入为 0 即无限等待；
- `NO_THROW`：超时或处于错误角色时不抛错，而是返回 `status` 行（`success`、`timeout`、`not in recovery`）；不带 `NO_THROW` 则超时/角色不匹配直接报错；
- `WAIT` 是顶层 SQL 语句：不能写在函数、过程、`DO` 块内；不能持有快照（例如在 REPEATABLE READ/SERIALIZABLE 首次快照之前，或持有游标/导出快照期间）执行；
- 在 standby 模式等待期间会持有锁，如果目标 LSN 长时间达不到且持有锁，可能阻塞恢复；因此目标 LSN 无法到达的情况应使用 `TIMEOUT` 或检查复制状态。
- 时间线不会做身份验证：`WAIT FOR LSN` 只是数值比较，不校验 timeline；跨时间线恢复或提升后要由应用/运维确认。

### 23.4.3 主库上的实测

在主库上只能使用 `primary_flush`；`standby_*` 模式会返回 `not in recovery`。

```sql
SELECT pg_current_wal_flush_lsn() AS current_lsn;

WAIT FOR LSN '0/0' WITH (MODE 'primary_flush');

WAIT FOR LSN 'FFFFFFFF/FFFFFFFF'
WITH (MODE 'primary_flush', TIMEOUT '100ms', NO_THROW);

WAIT FOR LSN '0/0'
WITH (MODE 'standby_replay', NO_THROW);
```

示例输出（`current_lsn` 每次不同，下面只是示例值）：

```text
 current_lsn  
--------------
 0/44AECB60
(1 row)

 status  
---------
 success
(1 row)

 status  
---------
 timeout
(1 row)

   status      
---------------
 not in recovery
(1 row)
```

### 23.4.4 应用端 read-your-writes 模式

1. 主库事务提交后获取 LSN。若要求“已经写入 WAL”可用 `pg_current_wal_insert_lsn()`；若要求“已经刷盘”可用 `pg_current_wal_flush_lsn()`，取决于业务一致性要求。
2. 应用把 LSN 带入后续读取请求（例如会话变量、请求上下文或返回给客户端）。
3. 路由到只读副本后，在执行读取前运行：
   ```text
   -- 应用端示意：lsn 为提交后保存的值
   WAIT FOR LSN :'lsn' WITH (MODE 'standby_replay', TIMEOUT '500ms', NO_THROW);
   ```
4. 检查返回的 `status`：`success` 后读取；`timeout` 可选择降级到主库、重试或返回“暂时不可读”；`not in recovery` 说明连接到了非副本（或副本已提升），需要按架构重新路由。

对于异步复制，等待可能因复制延迟而超时；对于级联复制或多节点读，要针对每个读取目标分别等待。`WAIT` 不能代替复制监控：请结合 `pg_stat_replication`、`pg_last_wal_replay_lsn()`、`pg_last_wal_receive_lsn()` 与告警一起使用。

### 23.4.5 局限性小结

- 只比较 LSN 数值，不验证 timeline；故障切换后应用需要重新获取/换算 LSN；
- 只能用于顶层语句，不能嵌进 PL/pgSQL 函数里“顺便等一等”；
- 等待期间持锁，长等待会影响恢复和清理；
- `primary_flush` 仅主库、`standby_*` 仅恢复中的副本；错误角色用 `NO_THROW` 才能拿到状态而不报错；
- 等待成功只保证回放到 LSN 或更远，不保证没有后续恢复冲突或事务可见性变化。

## 23.5 逻辑复制增强：序列、EXCEPT 与免重启启用

### 23.5.1 `wal_level=replica` 下自动启用逻辑复制

PG18 及更早版本，创建订阅或发布前通常需要把 `wal_level` 调成 `logical` 并重启实例。PG19 允许实例在 `wal_level=replica` 下创建逻辑复制对象，并在真正需要时自动提升有效级别（通过 `effective_wal_level` 暴露实际生效的级别）。这显著降低了“先把逻辑复制配置好”的操作门槛，但生产环境仍建议显式配置 `wal_level=logical`，便于容量规划、复制槽管理和升级一致性。

```sql
SHOW wal_level;
SHOW effective_wal_level;
```

示例输出（本章环境尚未需要逻辑复制，实际级别仍为 `replica`）：

```text
 wal_level 
-----------
 replica
(1 row)

 effective_wal_level 
---------------------
 replica
(1 row)
```

### 23.5.2 序列值的逻辑复制

序列值长期是逻辑复制的痛点：表数据可以复制，`nextval()` 生成的序列却不会自动跟随。PG19 支持在发布中声明序列，并新增 `pg_publication_sequences` 与 `pg_get_sequence_data()`，让序列值可以被发布、初始复制和按需刷新。

```sql
SELECT nextval('pg19.demo_seq') AS seq_val;

SELECT * FROM pg_get_sequence_data('pg19.demo_seq');

CREATE PUBLICATION pg19_pub_seq FOR ALL SEQUENCES;

SELECT pubname, puballtables, puballsequences
FROM pg_publication
WHERE pubname LIKE 'pg19_%'
ORDER BY pubname;

SELECT schemaname, sequencename
FROM pg_publication_sequences
WHERE pubname = 'pg19_pub_seq' AND schemaname = 'pg19'
ORDER BY 1;

DROP PUBLICATION pg19_pub_seq;
```

示例输出（`page_lsn` 为当前 WAL 位置，每次不同）：

```text
 seq_val 
---------
      10
(1 row)

 last_value | is_called |  page_lsn  
------------+-----------+------------
         10 | t         | 0/44B25978
(1 row)

CREATE PUBLICATION
     pubname     | puballtables | puballsequences 
-----------------+--------------+-----------------
 pg19_pub_seq    | f            | t
(1 row)

 schemaname | sequencename 
------------+--------------
 pg19       | demo_seq
(1 row)

DROP PUBLICATION
```

要点：

- `FOR ALL SEQUENCES` 发布**当前数据库中的所有序列**，而不是只发布某一个 schema 的序列；只想发布特定序列时，需要在发布定义中按语法显式列出或通过建库/发布边界拆开。
- `pg_get_sequence_data(regclass)` 返回 `last_value`、`is_called`、`page_lsn`；发布端通过它读取序列的持久化状态。
- 订阅端在 `CREATE SUBSCRIPTION ... WITH (copy_data = true)` 时会复制序列初始值；后续可用 `ALTER SUBSCRIPTION ... REFRESH SEQUENCES` 重新同步所有序列，`REFRESH PUBLICATION` 也会处理新增的序列对象。
- **序列定义必须匹配**（类型、增量、起始值等），否则订阅端的序列同步 worker 会报错并重试；上线前应把序列 DDL 纳入结构迁移核对。
- 序列有 cache（默认 32），同一批 cached 值可能不会推进 `page_lsn`，因此用 `pg_get_sequence_data().page_lsn` 对比 publisher/standby 时，不能期望每次 `nextval()` 都导致 LSN 变化；跨节点序列同步的严格性需要结合业务容忍度设计。

发布与订阅的端到端 DDL 示意（需要额外的 publisher/subscriber 实例，本章不执行）：

```text
-- publisher (PG19+)
CREATE PUBLICATION app_pub FOR ALL SEQUENCES, TABLE orders, TABLE customers;

-- subscriber (PG19+)
CREATE SUBSCRIPTION app_sub
    CONNECTION 'host=primary-host port=5432 dbname=app user=repl'
    PUBLICATION app_pub
    WITH (copy_data = true);

-- 结构核对/重同步序列
ALTER SUBSCRIPTION app_sub REFRESH SEQUENCES;
```

### 23.5.3 `FOR ALL TABLES EXCEPT`、保留选项与统计

逻辑复制支持在“发布所有表”时排除指定表，避免为了排除一张表而手工列出大量表名；同时新增/调整了冲突保留相关选项与订阅统计列。

```sql
CREATE PUBLICATION pg19_pub_tables
    FOR ALL TABLES EXCEPT (TABLE pg19.no_pk);

SELECT pubname, puballtables, puballsequences
FROM pg_publication
WHERE pubname = 'pg19_pub_tables';

SELECT schemaname, tablename
FROM pg_publication_tables
WHERE pubname = 'pg19_pub_tables' AND schemaname = 'pg19'
ORDER BY 2;

DROP PUBLICATION pg19_pub_tables;
```

示例输出：

```text
CREATE PUBLICATION
     pubname      | puballtables | puballsequences 
------------------+--------------+-----------------
 pg19_pub_tables  | t            | f
(1 row)

 schemaname |    tablename    
------------+-----------------
 pg19       | check_demo
 pg19       | copy_bad
 pg19       | copy_demo
 pg19       | items
 pg19       | repack_demo
 pg19       | upsert_demo
 pg19       | virtual_demo
 pg19       | window_demo
(8 rows)

DROP PUBLICATION
```

注意：`FOR ALL TABLES` 是**数据库级**的，不只是 `pg19` schema。因为发布对象只记录发布定义，不会立刻复制数据或锁表，本示例为了展示 `EXCEPT pg19.no_pk` 才使用；生产环境创建前应确认没有意外把敏感或不需要复制的表加入发布，并可结合 `ALTER PUBLICATION ... SET ALL TABLES EXCEPT (...)` 调整排除列表。

相关特性：

| 特性 | 说明 |
|---|---|
| `ALL TABLES EXCEPT (...)` | 发布所有表但排除指定表；会检查被发布表是否有可用 replica identity，排除无主键表可避免报错 |
| `retain_dead_tuples` | 订阅端保留被删除行的旧元组，便于检测更新/删除冲突；默认开启 |
| `max_retention_duration` | 控制保留死元组的最长时间（默认约 1 周），避免无限堆积 |
| `CREATE SUBSCRIPTION ... SERVER` | 订阅可用已存在的 foreign server 提供连接参数，减少重复维护连接字符串 |
| `sync_table_error_count` / `sync_seq_error_count` | `pg_stat_subscription_stats` 拆分表同步与序列同步错误计数 |

### 23.5.4 逻辑复制排错与升级提示

- 发布端与订阅端版本：序列复制要求发布端和订阅端都支持 PG19 的协议与目录；混合版本集群应先在测试环境验证。
- `pg_stat_subscription_stats` 的 `sync_error_count` 已更名，旧监控查询会失败或取到错误列，升级前应更新 SQL。
- `pg_publication_tables` 只列出表；序列要从 `pg_publication_sequences` 查。订阅关系状态在 `pg_subscription_rel`，序列同步进度可对比 `srsublsn` 与 `pg_get_sequence_data()` 的 `page_lsn`。
- 发布端 `wal_level` 自动升级是便利功能，不是容量与安全规划的替代品；复制槽仍可能因订阅断开、长事务、网络阻塞而积压 WAL，需监控 `pg_replication_slots` 与磁盘空间。

## 23.6 SQL 与查询能力增强

### 23.6.1 窗口函数 `IGNORE NULLS`

PG19 为 `lag()`、`lead()`、`first_value()`、`last_value()`、`nth_value()` 增加了 `IGNORE NULLS` 选项；默认仍是 `RESPECT NULLS`。它可以直接跳过 NULL 找前一个/后一个/第 N 个非空值，常用于补齐时间序列、找最近有效价格、计算“上一次非空事件”。

```sql
SELECT id, val,
       lag(val) IGNORE NULLS OVER (ORDER BY id) AS prev_nonnull,
       lead(val) IGNORE NULLS OVER (ORDER BY id) AS next_nonnull,
       first_value(val) IGNORE NULLS OVER (
           ORDER BY id ROWS BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW
       ) AS first_nonnull,
       last_value(val) IGNORE NULLS OVER (
           ORDER BY id ROWS BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW
       ) AS last_nonnull,
       nth_value(val, 2) IGNORE NULLS OVER (
           ORDER BY id ROWS BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW
       ) AS second_nonnull
FROM pg19.window_demo
ORDER BY id;
```

示例输出：

```text
 id | val | prev_nonnull | next_nonnull | first_nonnull | last_nonnull | second_nonnull 
----+-----+--------------+--------------+---------------+--------------+----------------
  1 |  10 |              |           30 |            10 |           10 |               
  2 |     |           10 |           30 |            10 |           10 |               
  3 |  30 |           10 |           50 |            10 |           30 |             30
  4 |     |           30 |           50 |            10 |           30 |             30
  5 |  50 |           30 |           60 |            10 |           50 |             30
  6 |  60 |           50 |              |            10 |           60 |             30
(6 rows)
```

注意：

- `IGNORE NULLS` 写在函数参数之后、`OVER` 之前；上面 `nth_value(val, 2)` 的第二个参数是 N，然后是 `IGNORE NULLS`。
- 窗口帧对 `first_value`/`last_value`/`nth_value` 影响很大：默认帧到当前行，`last_value` 需要显式 `ROWS BETWEEN ... CURRENT ROW` 才有意义；不要把它和整分区帧混用。
- `lag`/`lead` 的偏移量仍按行号计算，不是按非空值的个数；如果业务要求“第 k 个非空值”，需要结合聚合或递归/子查询。

### 23.6.2 `CHECK` 约束的 `ENFORCED` / `NOT ENFORCED`

PG19 允许对 `CHECK` 约束切换执行状态：`NOT ENFORCED` 不再检查后续插入/更新，但保留约束定义；重新 `ENFORCED` 会重新验证现有行。它与 `NOT VALID` 的语义不同：`NOT VALID` 是“先不验证现有行”，而 `NOT ENFORCED` 是“完全不强制执行”。

```sql
ALTER TABLE pg19.check_demo
    ALTER CONSTRAINT check_demo_amount_check NOT ENFORCED;

INSERT INTO pg19.check_demo (id, amount) VALUES (3, -5);
SELECT id, amount FROM pg19.check_demo ORDER BY id;

DELETE FROM pg19.check_demo WHERE id = 3;

ALTER TABLE pg19.check_demo
    ALTER CONSTRAINT check_demo_amount_check ENFORCED;
```

示例输出（`NOT ENFORCED` 时负金额成功写入；恢复 `ENFORCED` 时表内已无违规行）：

```text
ALTER TABLE
INSERT 0 1
 id | amount 
----+--------
  1 |     10
  2 |     20
  3 |     -5
(3 rows)

DELETE 1
ALTER TABLE
```

使用建议：

- 适合历史遗留约束暂时降级、或导入过程的“观察模式”；**不应把 `NOT ENFORCED` 当作修复脏数据的长期方案**，否则约束只存在于文档层面。
- 重新 `ENFORCED` 会扫描表验证现有行，大表会产生扫描与锁；建议在低峰期执行，并先用 `NOT VALID` 加临时清理/回填流程。
- 现有外键约束的 `ENFORCED`/`NOT ENFORCED` 支持早于 PG19；PG19 把该能力扩展到 `CHECK`。

### 23.6.3 虚拟生成列与 `SET EXPRESSION`

虚拟生成列在查询时计算，不占存储；自 PG18 起支持 `GENERATED ALWAYS AS (...) VIRTUAL`。PG19 允许对有 `CHECK` 约束的虚拟列使用 `ALTER COLUMN ... SET EXPRESSION`（旧版本对带约束的虚拟列限制更多）。修改表达式前请确认约束仍满足，避免 DDL 报错或约束失效。

```sql
ALTER TABLE pg19.virtual_demo
    ALTER COLUMN total SET EXPRESSION AS ((qty * price) + 1);

SELECT id, qty, price, total
FROM pg19.virtual_demo
ORDER BY id;
```

示例输出：

```text
ALTER TABLE
 id | qty | price | total 
----+-----+-------+-------
  1 |   2 |     3 |     7
(1 row)
```

补充：PG19 还允许对虚拟生成列建立扩展统计（`CREATE STATISTICS ... ON ... FROM ...`），让优化器在包含虚拟列的多列相关性/唯一性估计上获得更多信息；具体是否被使用可结合 `EXPLAIN` 与扩展统计目录观察。

### 23.6.4 SQL/JSON：`json_array()` 空结果变更与 jsonpath 字符串方法

**行为变更**：`json_array(SELECT ...)` 在子查询返回 0 行时，PG19 返回空数组 `[]`；PG18 返回 `NULL`。这是不兼容变化，依赖旧行为的应用需要修改。

```sql
SELECT json_array(SELECT * FROM (SELECT 1 WHERE false) AS t) AS empty_json_array;

SELECT jsonb_path_query('"  hello  "', '$.btrim().upper()');

SELECT jsonb_path_query('"alpha-beta-gamma"', '$.split_part("-", 2)');
```

示例输出：

```text
 empty_json_array 
------------------
 []
(1 row)

 jsonb_path_query 
------------------
 "HELLO"
(1 row)

 jsonb_path_query 
------------------
 "beta"
(1 row)
```

PG19 为 jsonpath 增加了与 SQL 字符串函数类似的不可变方法：`ltrim()`、`rtrim()`、`btrim()`、`lower()`、`upper()`、`initcap()`、`replace()`、`split_part()`。它们可链式组合，如 `$.btrim().upper()`；与 SQL `trim` 一样，`btrim`/`ltrim`/`rtrim` 可带字符集参数，例如 `$.ltrim("xyz")`。

### 23.6.5 其他新函数与类型小增强

```sql
SELECT error_on_null('ok'::text) AS non_null;

SELECT range_minus_multi(
    int4range '[1,10)'::int4range,
    int4range '[3,5)'::int4range
) AS remainder;

SELECT encode('\x48656c6c6f'::bytea, 'base64url') AS b64url;

SELECT random(date '2026-01-01', date '2026-01-03') AS random_date;
SELECT random(timestamp '2026-01-01 00:00:00',
              timestamp '2026-01-01 00:00:02') AS random_ts;

SELECT '12345678-1234-5678-1234-567812345678'::uuid::bytea AS uuid_bytes;
SELECT '\x12345678123456781234567812345678'::bytea::uuid AS uuid_value;
```

示例输出（`random*` 每次随机，下面只是某次运行结果）：

```text
 non_null 
----------
 ok
(1 row)

 remainder 
-----------
 [1,3)
 [5,10)
(2 rows)

 b64url  
---------
 SGVsbG8
(1 row)

 random_date 
-------------
 2026-01-03
(1 row)

         random_ts          
----------------------------
 2026-01-01 00:00:01.029017
(1 row)

             uuid_bytes             
------------------------------------
 \x12345678123456781234567812345678
(1 row)

              uuid_value              
--------------------------------------
 12345678-1234-5678-1234-567812345678
(1 row)
```

其他值得关注的 SQL/数据类型新增（不逐一建表示例）：

| 新增 | 用途 | 备注 |
|---|---|---|
| `oid8` | 8 字节 OID 类型 | 适用于更大对象编号空间 |
| `regdatabase` | 数据库名↔OID 转换 | 类似 `regclass`，可按数据库名做类型安全引用 |
| `tid_block()` / `tid_offset()` | 从 `tid` 提取块号/偏移 | 物理页调试、数据布局分析 |
| `encode()`/`decode()` 新格式 | `base64url`、`base32hex` | URL 安全编码、可排序编码 |
| `error_on_null()` | 参数为 NULL 直接报错 | 在约束/表达式内做显式非空断言 |
| `range_minus_multi()` / `multirange_minus_multi()` | 返回范围差集（多段） | 解决范围相减产生多段结果的问题 |
| `IS JSON` 支持域 | 对 `text/json/jsonb/bytea` 域生效 | 域类型也可用 JSON 断言 |
| 波兰语/世界语全文 stemmer | 多语言 FTS | 需选择对应文本搜索配置 |

## 23.7 COPY 增强：JSON 输出、错误策略与多行表头

### 23.7.1 `COPY TO ... FORMAT json` 与 `FORCE_ARRAY`

`COPY ... TO STDOUT` 新增 JSON 格式，每行一个 JSON 对象；加 `FORCE_ARRAY` 后整体输出为一个 JSON 数组，便于下游直接 `json.load()`/`JSON.parse()`。

```sql
COPY (
    SELECT id, name, amount
    FROM pg19.copy_demo
    ORDER BY id
) TO STDOUT WITH (FORMAT json);

COPY (
    SELECT id, name, amount
    FROM pg19.copy_demo
    ORDER BY id
) TO STDOUT WITH (FORMAT json, FORCE_ARRAY);
```

示例输出：

```text
{"id":1,"name":"Alice","amount":10.50}
{"id":2,"name":"Bob","amount":null}
{"id":3,"name":"Carol","amount":30.00}
[
 {"id":1,"name":"Alice","amount":10.50}
,{"id":2,"name":"Bob","amount":null}
,{"id":3,"name":"Carol","amount":30.00}
]
```

注意：

- `FORMAT json` **只支持 COPY TO**，不支持 `COPY FROM ... FORMAT json`；
- SQL 的 `NULL` 与 JSON 的 `null` 在输出中都表现为 `null`，如果下游需要区分“列不存在/空值/JSON null”，应在查询中显式构造字段；
- `FORCE_ARRAY` 也只能用于 COPY TO 且 `FORMAT json`；
- 列名默认来自查询列名/别名，重复列名或特殊字符可能造成下游解析歧义，建议显式取别名。

### 23.7.2 `COPY FROM ... ON_ERROR` 与 `HEADER N`

PG19 的 `COPY FROM` 增加了更细的错误处理：`ON_ERROR 'stop' | 'ignore' | 'set_null'`、`LOG_VERBOSITY`、`REJECT_LIMIT`（仅 `ignore`）以及多行 `HEADER`（整数或 `MATCH`）。`ignore`/`set_null` 仅支持 `text`/`csv` 格式；遇到坏行时发 `NOTICE`，默认 `LOG_VERBOSITY` 为 `verbose`。

下面演示跳过两行表头、把无法转换为数字的金额字段设为 NULL：

```sql
COPY pg19.copy_bad (id, amount) FROM STDIN WITH (
    FORMAT csv,
    HEADER 2,
    ON_ERROR 'set_null'
);
id,amount
第二行表头会被 HEADER 2 跳过
1,10
2,bad
3,30
\.

SELECT id, amount
FROM pg19.copy_bad
ORDER BY id;
```

示例输出：

```text
NOTICE:  in 1 row, columns were set to null due to data type incompatibility
COPY 3
 id | amount 
----+--------
  1 |     10
  2 |       
  3 |     30
(3 rows)
```

补充说明：

- `HEADER 0/1/true/false` 是旧行为；整数 N 表示跳过前 N 行。`HEADER MATCH` 用文件第一行与列名精确匹配，复杂 CSV 中更安全。
- `ON_ERROR 'ignore'` 完全跳过坏行，`'set_null'` 只把出错的列置 NULL，其余列仍导入；`'stop'` 是默认值，遇到错误回滚整个 COPY。
- `REJECT_LIMIT` 限制忽略的错误行数，防止导入有问题的文件时静默丢失大量数据；只有 `ignore` 支持。
- 上面含 `COPY ... FROM STDIN` 与数据行的 SQL 块需要在 psql 中执行；如果使用驱动/客户端，应使用驱动的 COPY 协议接口，而不是把数据行拼在普通 SQL 文本里。
- 默认 `ON_ERROR stop` 在事务内会回滚整条 COPY；即使 `ignore`/`set_null`，也建议在事务中导入并核对计数，或导入临时表后再合并，避免把脏数据直接写进核心表。

### 23.7.3 COPY TO 分区表与兼容性限制

PG19 允许 `COPY TO` 直接作用于分区表（把分区数据按分区并集输出），便于导出逻辑上的整表。但需注意：

- `COPY FROM` 的 `WHERE` 子句不允许引用系统列（这也是 23.1.2 列出的兼容性变化）；过滤条件应写在导入前的数据准备或外部脚本中。
- `COPY ... TO` 的 JSON 输出不保留 SQL 类型信息，下游做日期/数值/嵌套 JSON 解析时要自行校验。
- 大表导出时 `COPY TO` 会流式输出，但不带一致性快照保证跨多表的原子性；需要一致快照时，在一个 REPEATABLE READ 事务内执行多个 COPY，或使用 `pg_dump`/逻辑备份。

## 23.8 可观测性、性能与运维变化

### 23.8.1 新增与变化的系统视图

PG19 对等待、恢复、维护和统计视图做了成体系补充。下表列出最值得纳入监控的面板项：

| 视图/字段 | 用途 | 备注 |
|---|---|---|
| `pg_stat_recovery` | 恢复进度与暂停状态 | PG19 新增；主库查询为 0 行，副本上显示 promote、replay LSN、timeline、chunk 起点等 |
| `pg_stat_lock` | 按锁类型聚合等待 | 仅统计成功获得但等待时间超过 `deadlock_timeout` 的锁请求；已经等过的锁即使最终成功也会计入 |
| `pg_stat_progress_repack` | REPACK 进度 | PG19 新增；扫描/插入/更新/删除元组数、页数、索引重建次数 |
| `pg_stat_progress_vacuum` | 增加 `mode`、`started_by` | 可区分 manual / parallel 等模式及触发来源 |
| `pg_stat_progress_analyze` | 增加 `started_by` | 追踪谁触发 ANALYZE |
| `pg_stat_autovacuum_scores` | 自动清理优先级评分 | PG19 新增；观察哪些表更迫切需要 autovacuum |
| `pg_stat_wal` | 增加 FPI 字节等字段 | 配合 `wal_compression` 评估 WAL 内容 |
| `pg_stat_all_tables` 等 | 多视图增加 `stats_reset` | 明确统计重置时间，避免跨重置误解读数 |
| `pg_stat_subscription_stats` | 错误计数拆分 | `sync_error_count` → `sync_table_error_count`，新增 `sync_seq_error_count` |
| `pg_stat_io` / `pg_stat_checkpointer` | I/O 与检查点 | 结合 IO worker 新参数分析后台写放大 |

下面的查询验证 `pg_stat_recovery` 在 primary 上的行为，并确认 progress 视图的新列已存在：

```sql
SELECT * FROM pg_stat_recovery;

SELECT column_name
FROM information_schema.columns
WHERE table_schema = 'pg_catalog'
  AND table_name = 'pg_stat_progress_vacuum'
  AND column_name IN ('mode', 'started_by')
ORDER BY column_name;

SELECT column_name
FROM information_schema.columns
WHERE table_schema = 'pg_catalog'
  AND table_name = 'pg_stat_progress_analyze'
  AND column_name = 'started_by';
```

示例输出（主库上 `pg_stat_recovery` 为空；列查询与 PG19 目录一致）：

```text
 promote_triggered | last_replayed_read_lsn | last_replayed_end_lsn | last_replayed_tli | replay_end_lsn | replay_end_tli | recovery_last_xact_time | current_chunk_start_time | pause_state 
-------------------+------------------------+-----------------------+-------------------+----------------+----------------+-------------------------+--------------------------+-------------
(0 rows)

 column_name 
-------------
 mode
 started_by
(2 rows)

 column_name 
-------------
 started_by
(1 row)
```

### 23.8.2 自动清理与并行维护

PG19 给 autovacuum 增加了更细的控制能力：

- **并行 autovacuum 索引处理**：`autovacuum_max_parallel_workers` 控制单个 autovacuum worker 在索引 vacuum/cleanup 阶段可用的最大并行 worker 数（默认 0，即禁用；还受 `max_parallel_workers` 限制）；表/索引存储参数 `autovacuum_parallel_workers` 可进一步按表限制。大表索引 vacuum 可以并行，减少单个 autovacuum worker 的清理延迟。
- **autovacuum 评分优先级**：`pg_stat_autovacuum_scores` 给出表的 vacuum/analyze 紧迫程度评分与 `do_vacuum`/`do_analyze` 标记，运维可以把高评分表纳入告警或手工优先处理；评分的具体阈值和参数以官方文档为准。
- **并行 vacuum 成本延迟**：VACUUM 的并行 worker 与 leader 可共享成本延迟，避免并行时整体速度与成本控制脱节。
- **日志与默认值**：`log_lock_waits` 默认开启，锁等待更容易被发现；`log_autoanalyze_min_duration` 可按耗时过滤自动 ANALYZE 日志；`log_min_messages` 支持按进程类型设置（如 autovacuum、checkpointer）。

### 23.8.3 优化器与执行器改进概览

PG19 的优化器改动主要围绕反连接、连接顺序、统计信息与执行参数：

| 改进 | 说明 |
|---|---|
| NOT IN / LEFT JOIN 反连接 | 更容易把 `NOT IN`、`LEFT JOIN ... IS NULL` 转成 anti join，减少不必要的排序/聚合开销 |
| 哈希连接 NULL 键 | 扩展哈希连接对 NULL 键的处理能力，让包含 NULL 的等值连接有更多计划选择 |
| Memoize anti / 聚合前推 | 缓存反连接结果、把聚合尽早下推，减少重复计算与中间结果 |
| 增量排序扩展 | Append/MergeAppend 等路径可使用 incremental sort |
| 部分路径启动成本 | 改进带 LIMIT/OFFSET 的部分路径成本估算 |
| 外键检查加速 | 外键约束检查的内部执行更高效，批量写入受益 |
| 扩展统计增强 | 统计信息支持虚拟生成列，新增 `pg_restore_extended_stats()`、`pg_clear_extended_stats()` |
| `IS DISTINCT FROM` 优化 | 对部分表达式做更简洁的等价转换，减少执行开销 |

这些优化不需要改 SQL 就能受益，但执行计划形状可能变化；升级后应回归关键查询的 `EXPLAIN (ANALYZE, BUFFERS)`，不要只看单次耗时。

### 23.8.4 `EXPLAIN (ANALYZE, IO)`

PG19 的 `EXPLAIN` 新增 `IO` 选项，在原有 `BUFFERS` 基础上按读/写/扩展/命中/临时文件等维度展示 I/O 明细。示例：

```sql
EXPLAIN (ANALYZE, IO, COSTS OFF)
SELECT count(*) FROM pg19.repack_demo WHERE id < 100;
```

示例输出（实际 Buffers/Planning 数值随缓存状态变化）：

```text
                                                QUERY PLAN                                                 
-----------------------------------------------------------------------------------------------------------
 Aggregate (actual time=0.006..0.007 rows=1 rows=1 loops=1)
   Buffers: shared hit=3
   ->  Index Only Scan using repack_demo_pkey on repack_demo (actual time=0.001..0.002 rows=10 rows=10 loops=1)
         Index Cond: (id < 100)
         Heap Fetches: 0
         Index Searches: 1
         Buffers: shared hit=3
 Planning:
   Buffers: shared hit=70 read=2
 Planning Time: 0.218 ms
 Execution Time: 0.026 ms
(11 rows)
```

`IO` 对分析“计划阶段预读”“执行阶段读放大”“临时文件写”特别有用；注意 `EXPLAIN ANALYZE` 会真实执行语句，DML 请在事务中测试并回滚。

### 23.8.5 `pg_plan_advice` 与 `pg_stash_advice`

PG19 提供了规划器提示（plan advice）机制，允许 DBA 在不修改 SQL 文本的情况下约束优化器的部分选择（例如连接顺序、是否哈希连接、是否顺序扫描）：

- `pg_plan_advice` 是核心模块，需要预加载后才能使用（`shared_preload_libraries` 全局加载并重启，或 `session_preload_libraries`，或在会话中 `LOAD 'pg_plan_advice'`）。当前实验库未把它加入预加载列表；部署前需修改配置并重启。
- 加载后可用 `EXPLAIN (PLAN_ADVICE)` 生成建议，例如：
  ```text
  EXPLAIN (COSTS OFF, PLAN_ADVICE)
  SELECT ...
  -- 可能生成：
  -- Generated Plan Advice: JOIN_ORDER(f d)
  ```
- 通过 `SET pg_plan_advice.advice = 'JOIN_ORDER(f d)'` 让后续查询按建议执行；`EXPLAIN` 中可看到 `Supplied Plan Advice: ... /* matched */`。`pg_plan_advice.always_explain_supplied_advice` 可控制即使未匹配也显示建议。
- 它只能约束优化器原本会考虑的计划，不能强行生成优化器认为不合法/不安全的计划；建议也不是“性能银弹”，仍需用 `EXPLAIN (ANALYZE, BUFFERS)` 验证。
- `pg_stash_advice` 是配套扩展（本环境 `pg_available_extensions` 可见 1.0 版本，尚未安装），用于按 query id 保存并在后续执行时自动应用 advice；其预加载要求与使用方式以官方文档为准。

### 23.8.6 默认配置与安全相关变化

| 项目 | PG19 行为 | 建议 |
|---|---|---|
| JIT | `jit=off` | 分析型实例如需要 JIT 再显式开启，避免默认编译开销 |
| `max_locks_per_transaction` | 默认 128 | 大型 DDL/分区操作需关注锁内存 |
| `default_toast_compression` | `lz4` | 新表默认更偏向压缩速度；旧表设置不变 |
| `log_lock_waits` | `on` | 关注日志量，必要时配合 `deadlock_timeout` |
| I/O worker | 移除 `io_workers`，使用 `io_min_workers`/`io_max_workers` 等 | 迁移 postgresql.conf 与监控 |
| 认证 | MD5 成功登录发警告、密码过期告警默认 7 天、RADIUS 移除 | 迁移 `scram-sha-256`，检查认证配置 |
| 权限 | `pg_read_all_data`/`pg_write_all_data` 对 large object 的覆盖调整 | 复核大对象读写权限；OAuth 认证为 PG19 新增能力，按文档配置 |
| `standard_conforming_strings` | 强制 `on` | 重新导出旧 dump，检查依赖反斜杠转义的字符串 |

## 23.9 综合实战：用 PG19 新特性完成一次幂等导入

场景：从外部系统导入一批用户金额，要求：

1. 坏金额不要中断整个文件，而是置 NULL 并在后续补齐；
2. 用户记录幂等写入，已存在用户不覆盖、不产生空更新；
3. 导出时直接产出 JSON 数组供下游消费；
4. 导出前等待指定 LSN 刷盘，确保主库数据可被后续读取链使用。

```mermaid
flowchart LR
    A[CSV 文件] --> B[COPY FROM ON_ERROR set_null]
    B --> C[import_stage 临时表]
    C --> D[INSERT ON CONFLICT DO SELECT 幂等写 upsert_demo]
    C --> E[窗口 IGNORE NULLS 填补坏金额]
    C --> F[COPY TO JSON FORCE_ARRAY 导出]
    B --> G[WAIT FOR LSN primary_flush]
```

```sql
CREATE TABLE pg19.import_stage (
    id int PRIMARY KEY,
    email text,
    name text,
    amount numeric
);

COPY pg19.import_stage (id, email, name, amount) FROM STDIN WITH (
    FORMAT csv,
    HEADER 1,
    ON_ERROR 'set_null'
);
id,email,name,amount
1,alice@example.com,Alice,10.50
2,bob@example.com,Bob,bad
3,carol@example.com,Carol,30.00
\.

SELECT id, email, name, amount
FROM pg19.import_stage
ORDER BY id;
```

示例输出（`bob` 的坏金额被置 NULL）：

```text
NOTICE:  in 1 row, columns were set to null due to data type incompatibility
COPY 3
 id |       email       | name  | amount 
----+-------------------+-------+--------
  1 | alice@example.com | Alice |  10.50
  2 | bob@example.com   | Bob   |       
  3 | carol@example.com | Carol |  30.00
(3 rows)
```

接下来幂等写入用户表。`alice` 已存在，`bob` 已存在，`carol` 是新用户：

```sql
INSERT INTO pg19.upsert_demo (email, name)
SELECT email, name
FROM pg19.import_stage
WHERE email IS NOT NULL
ON CONFLICT (email) DO SELECT
RETURNING email, name, login_count;

SELECT id, email, amount,
       COALESCE(amount, lag(amount) IGNORE NULLS OVER (ORDER BY id)) AS filled_amount
FROM pg19.import_stage
ORDER BY id;
```

示例输出（`RETURNING` 的顺序不保证，实际行顺序可能不同；`alice` 保留原 `login_count=1`，没有被覆盖）：

```text
       email       | name  | login_count 
-------------------+-------+-------------
 alice@example.com | Alice |           1
 bob@example.com   | Bob   |           0
 carol@example.com | Carol |           0
(3 rows)

INSERT 0 3
 id |       email       | name  | amount | filled_amount 
----+-------------------+-------+--------+---------------
  1 | alice@example.com | Alice |  10.50 |         10.50
  2 | bob@example.com   | Bob   |        |         10.50
  3 | carol@example.com | Carol |  30.00 |         30.00
(3 rows)
```

然后导出 JSON 数组，并等待主库 WAL 刷盘：

```sql
COPY (
    SELECT id, email, name, amount
    FROM pg19.import_stage
    ORDER BY id
) TO STDOUT WITH (FORMAT json, FORCE_ARRAY);

WAIT FOR LSN '0/0' WITH (MODE 'primary_flush', TIMEOUT '1s', NO_THROW);

DROP TABLE pg19.import_stage;
```

示例输出：

```text
[
 {"id":1,"email":"alice@example.com","name":"Alice","amount":10.50}
,{"id":2,"email":"bob@example.com","name":"Bob","amount":null}
,{"id":3,"email":"carol@example.com","name":"Carol","amount":30.00}
]
 status  
---------
 success
(1 row)

DROP TABLE
```

这个案例把“容错导入 → 幂等写入 → 空值补齐 → JSON 导出 → 一致性等待”串成一个完整闭环。生产中还可以把整个导入放进事务或分批次（每批记录检查点），对 `import_stage` 增加批次号与校验列，避免重复导入；`COPY` 的坏行提示应进入日志或告警，而不是只看最终行数。

## 23.10 常见误区与排错

| 误区 | 正确理解 |
|---|---|
| `REPACK CONCURRENTLY` 可以替代一切 `VACUUM`/停机维护 | 它仍需短暂强锁，不是 MVCC-safe，要求主键/identity index，且受复制槽和逻辑解码资源约束；日常死元组回收仍靠 `VACUUM` |
| `ON CONFLICT DO SELECT` 会返回新插入的值 | 冲突时返回**已存在的行**；新插入才返回新值。需要更新仍用 `DO UPDATE` |
| `DO SELECT` 不需要 `RETURNING` | 必须带 `RETURNING`，否则报 `ON CONFLICT DO SELECT requires a RETURNING clause` |
| `WAIT FOR LSN` 可以放在 PL/pgSQL 函数里或长事务中 | 只能顶层执行，且不能在持有快照/游标时使用；standby 等待持锁，需设 `TIMEOUT` |
| `WAIT` 会验证时间线 | 只比较数值 LSN，不校验 timeline；故障切换后需应用重新取 LSN |
| 序列复制不需要核对结构 | 订阅端序列类型、增量、起始值必须匹配，否则序列同步 worker 会持续报错重试 |
| `FOR ALL TABLES` 只发布一个 schema | 是数据库级发布；用 `EXCEPT (TABLE ...)` 排除，并检查是否误包含敏感表 |
| `COPY FROM` 的 `ON_ERROR 'ignore'` 可以直接用于核心表 | 会静默跳过坏行，应配合临时表、`REJECT_LIMIT`、计数与日志核对 |
| `json_array()` 空结果还是 NULL | PG19 起返回 `[]`；旧应用依赖 NULL 的要改 |
| `NOT ENFORCED` 是修复脏数据的方案 | 它只是暂时关闭强制执行；重新 `ENFORCED` 会验证现有数据，治本仍需数据清理与约束设计 |
| `pg_plan_advice` 能强制任何计划 | 只能约束优化器可生成的合法计划；需预加载模块并用 `EXPLAIN` 验证 |
| 监控脚本不用改 | `pg_stat_subscription_stats` 列名、wait event 名称、`io_workers` 配置都有变化，升级前必须检查 |

## 23.11 练习

1. 用 `ON CONFLICT DO SELECT` 为 `dave@example.com` 幂等注册两次，第二次故意传不同的名字和 `login_count=99`，确认返回原记录且 `ctid` 没变。
2. 查询 `pg19.window_demo`，用 `lag(val) IGNORE NULLS` 生成 `filled` 列，使 NULL 行显示“前一个非空值”。
3. 把 `pg19.copy_demo` 按 `id` 降序导出为 JSON 数组（`FORMAT json, FORCE_ARRAY`）。
4. 查询 `pg19.check_demo` 的 CHECK 约束在 `pg_constraint` 中的 `conenforced` 状态，并解释 `NOT ENFORCED` 与 `NOT VALID` 的区别。
5. 对没有主键的 `pg19.no_pk` 执行 `REPACK (ANALYZE)`，并说明为什么它对 `REPACK CONCURRENTLY` 不适用。

### 练习 1 答案

```sql
INSERT INTO pg19.upsert_demo (email, name, login_count)
VALUES ('dave@example.com', 'Dave', 1)
RETURNING email, name, login_count, ctid;

INSERT INTO pg19.upsert_demo (email, name, login_count)
VALUES ('dave@example.com', 'Dave-again', 99)
ON CONFLICT (email) DO SELECT
RETURNING email, name, login_count, ctid;
```

示例输出：

```text
      email       | name | login_count | ctid  
------------------+------+-------------+-------
 dave@example.com | Dave |           1 | (0,4)
(1 row)

INSERT 0 1
      email       | name | login_count | ctid  
------------------+------+-------------+-------
 dave@example.com | Dave |           1 | (0,4)
(1 row)

INSERT 0 1
```

### 练习 2 答案

```sql
SELECT id, val,
       COALESCE(val, lag(val) IGNORE NULLS OVER (ORDER BY id)) AS filled
FROM pg19.window_demo
ORDER BY id;
```

示例输出：

```text
 id | val | filled 
----+-----+--------
  1 |  10 |     10
  2 |     |     10
  3 |  30 |     30
  4 |     |     30
  5 |  50 |     50
  6 |  60 |     60
(6 rows)
```

### 练习 3 答案

```sql
COPY (
    SELECT id, name, amount
    FROM pg19.copy_demo
    ORDER BY id DESC
) TO STDOUT WITH (FORMAT json, FORCE_ARRAY);
```

示例输出：

```text
[
 {"id":3,"name":"Carol","amount":30.00}
,{"id":2,"name":"Bob","amount":null}
,{"id":1,"name":"Alice","amount":10.50}
]
```

### 练习 4 答案

```sql
SELECT conname, contype, convalidated, conenforced
FROM pg_constraint
WHERE conrelid = 'pg19.check_demo'::regclass
  AND contype = 'c';
```

示例输出：

```text
         conname         | contype | convalidated | conenforced 
-------------------------+---------+--------------+-------------
 check_demo_amount_check | c       | t            | t
(1 row)
```

`NOT VALID` 表示约束已存在但尚未验证历史行，新写入仍会检查；`NOT ENFORCED` 表示约束对后续写入也不强制执行（PG19 扩展到 CHECK），重新 `ENFORCED` 时才验证现有行。两者解决的问题不同。

### 练习 5 答案

```sql
REPACK (ANALYZE) pg19.no_pk;
```

示例输出：

```text
REPACK
```

`no_pk` 没有主键或 identity index，`REPACK CONCURRENTLY` 需要用它捕获并发变更并定位行，因此会报 `cannot execute REPACK (CONCURRENTLY) on relation "no_pk"`；常规 `REPACK` 不要求该索引，可以用但会持有强锁。

## 23.12 清理

本章的发布对象在前文已删除；最后清理 schema，并确认没有残留：

```sql
DROP SCHEMA IF EXISTS pg19 CASCADE;

SELECT count(*) AS pg19_schema_count
FROM pg_namespace
WHERE nspname = 'pg19';

SELECT count(*) AS pg19_pub_count
FROM pg_publication
WHERE pubname LIKE 'pg19_%';
```

示例输出（级联删除的对象数随实际对象略有差异；计数为 0）：

```text
NOTICE:  drop cascades to 10 other objects
DROP SCHEMA
 pg19_schema_count 
-------------------
                 0
(1 row)

 pg19_pub_count 
----------------
              0
(1 row)
```

## 23.13 本章小结

| 主题 | 你现在应该掌握 |
|---|---|
| REPACK | 常规 `REPACK` 可替代 `VACUUM FULL`/`CLUSTER` 做重写；`CONCURRENTLY` 在线但要求主键/identity index、需要逻辑解码与额外磁盘、不是 MVCC-safe；进度看 `pg_stat_progress_repack` |
| `ON CONFLICT DO SELECT` | 原子 get-or-create，不写新元组，必须 `RETURNING`，可配合 `WHERE` 与行锁；需要更新时用 `DO UPDATE` |
| `WAIT FOR LSN` | 只读副本 read-your-writes；理解 `standby_replay`/`standby_write`/`standby_flush`/`primary_flush`、`TIMEOUT`、`NO_THROW`、顶层与快照限制、timeline 不验证 |
| 逻辑复制 | 序列发布/初始复制/刷新、`ALL TABLES EXCEPT`、`wal_level=replica` 自动提升、保留选项与统计列改名 |
| SQL 增强 | `IGNORE NULLS`、CHECK `ENFORCED/NOT ENFORCED`、虚拟列 `SET EXPRESSION`、jsonpath 字符串方法、`json_array()` 空结果变更、新函数/类型 |
| COPY | JSON 输出与 `FORCE_ARRAY`；`ON_ERROR`、`HEADER N`、`REJECT_LIMIT` 的适用范围与风险控制 |
| 监控与优化 | 新系统视图、并行 autovacuum/评分、优化器改进、`EXPLAIN (ANALYZE, IO)`、`pg_plan_advice` 的预加载要求 |
| 升级兼容 | `standard_conforming_strings`、inet/cidr 索引、JIT 默认关闭、`io_workers` 移除、wait event 与订阅统计改名等 |

PostgreSQL 19 的这些特性，核心都在“让日常运维与应用写法更直接”：能在线整理的就不停机硬扛，能一条 SQL 幂等完成的就不靠应用重试，能在副本上等待 LSN 的就不靠 `sleep`，能容错导入的就不整批失败，能观测的就不靠猜。掌握它们的行为边界，比记住语法本身更重要。
