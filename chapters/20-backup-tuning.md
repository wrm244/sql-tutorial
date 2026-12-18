# 第 20 章 备份恢复、监控与性能调优

> **版本基线**：本章以 **PostgreSQL 19.0** 为准。涉及新视图、新工具或版本差异的地方会标注“自 PG X.Y 起支持”；示例中的具体数值来自本地测试实例，生产环境的数字会随硬件、数据分布和配置变化。
>
> **本章定位**：第 11 章介绍了事务、MVCC、VACUUM 与 REPACK，第 13 章介绍了索引和 `EXPLAIN` 基础。本章把视角提升到“运维一个 PostgreSQL 实例”：如何备份、如何恢复到任意时间点、如何用系统视图观察实例状态、如何定位锁等待和慢查询，以及如何形成“测量—诊断—修改—验证”的性能优化闭环。

---

## 本章学习目标

读完本章，你应该能够：

1. 说清 **RPO、RTO、逻辑备份、物理备份、WAL 归档、PITR、主从复制** 之间的区别，不再把“有备份”当成“能恢复”。
2. 使用 `pg_dump`、`pg_dumpall`、`pg_restore` 完成单库、单模式、单表、角色与全局对象的逻辑备份和恢复，并理解各格式与并行选项的适用场景。
3. 使用 `pg_basebackup` 完成物理基础备份，使用 `pg_verifybackup` 校验备份，理解增量备份、`pg_combinebackup` 与 WAL 摘要（`summarize_wal`）的要求。
4. 独立搭建一个带 WAL 归档的测试集群，完成“基础备份 + 归档 + 还原点 + 时间点恢复（PITR）”的完整实验，并能解释时间线（timeline）的变化。
5. 使用 `pg_stat_activity`、`pg_stat_database`、`pg_stat_io`、`pg_stat_wal`、`pg_stat_checkpointer`、`pg_stat_archiver`、`pg_stat_user_tables`、`pg_stat_autovacuum_scores`、`pg_stat_lock` 等视图监控实例、数据库、表、WAL、I/O、自动清理和锁等待。
6. 使用 `pg_blocking_pids()`、`pg_locks`、`pg_stat_activity` 与超时参数诊断阻塞，能够区分“慢查询”和“等锁”。
7. 熟练阅读 `EXPLAIN (ANALYZE, BUFFERS, SETTINGS, WAL)` 输出，能够从扫描方式、连接方式、行数估算、缓冲区命中、排序落盘、并行执行等角度定位问题。
8. 通过索引设计、统计信息、`work_mem`、`ANALYZE`、SQL 改写和配置调整完成一个可复现的优化案例，并知道哪些参数不能盲目改大。
9. 设计一份包含全量备份、增量/WAL 归档、保留策略、校验和定期恢复演练的备份方案。

---

## 20.1 备份恢复与监控的全景

### 20.1.1 先定义两个指标：RPO 与 RTO

在讨论任何备份工具之前，先和业务方确认两个指标：

| 指标 | 含义 | 例子 |
|---|---|---|
| **RPO**（Recovery Point Objective） | 最多能容忍丢失多长时间的数据 | RPO = 5 分钟，表示故障后最多丢最近 5 分钟的数据 |
| **RTO**（Recovery Time Objective） | 从故障发生到服务恢复，最多允许多久 | RTO = 30 分钟，表示 30 分钟内必须恢复可写服务 |

不同指标对应不同方案：

- 只做每天一次的 `pg_dump`：RPO 最长可达 24 小时，RTO 取决于恢复耗时。
- 每天一次基础备份 + 持续 WAL 归档：可以把 RPO 缩短到分钟级，并能恢复到某个时间点或还原点。
- 流复制备库：可以缩短 RTO，但**备库会同步复制错误操作**（例如误删表），所以备库不能替代备份与 PITR。
- 逻辑备份中的 `--clean` 或“备份前先删库”更不是容灾方案，只是恢复流程的一部分。

> **一句话原则**：备份的价值不在于“备份文件存在”，而在于“在需要时能恢复出可用数据”。没有经过恢复演练的备份，只能算一份占空间的未知文件。

### 20.1.2 逻辑备份、物理备份与 PITR 的区别

```mermaid
flowchart TB
    subgraph Logical["逻辑备份（pg_dump / pg_dumpall）"]
        L1["读取表数据与 DDL<br/>生成 SQL 或自定义归档"] --> L2["可跨版本、跨架构恢复<br/>可选择库/模式/表"]
        L2 --> L3["不能做任意时间点恢复<br/>恢复期间需要重建对象"]
    end
    subgraph Physical["物理备份（pg_basebackup / 文件系统快照）"]
        P1["复制整个集群的数据文件<br/>包含系统目录、表文件、WAL 起点"] --> P2["配合 WAL 归档可做 PITR"]
        P2 --> P3["通常要求相同主版本、相似平台<br/>恢复速度快"]
    end
    subgraph PITR["PITR（时间点恢复）"]
        W1["基础备份"] --> W2["重放 WAL 到目标时间/还原点/LSN"]
        W3["持续归档的 WAL"] --> W2
        W2 --> W3b["提升（promote）为新时间线"]
    end
    Logical -. "逻辑级恢复" .-> DB["可用数据库"]
    Physical --> DB
    PITR --> DB
```

| 维度 | `pg_dump` / `pg_restore` | `pg_basebackup` + WAL 归档 | 流复制备库 |
|---|---|---|---|
| 备份对象 | 数据库对象和数据（逻辑） | 整个数据库集群文件（物理） | 集群实时副本 |
| 能否恢复到任意时间点 | 不能 | 能（PITR） | 通常用于故障切换，不用于回到过去 |
| 跨主版本 | 一般可以 | 通常不可以 | 通常要求相同主版本 |
| 单表/单模式恢复 | 方便 | 不方便，通常要恢复整个集群 | 不方便 |
| 恢复速度 | 较慢（重建索引、导入数据） | 较快（文件级恢复 + 重放 WAL） | 快（实时同步） |
| 主要用途 | 升级迁移、逻辑备份、单对象恢复 | 灾难恢复、PITR、搭建备库 | 高可用、读扩展 |

### 20.1.3 监控与性能调优的关系

监控不是“把视图都查一遍”，而是回答三个问题：

1. **系统现在健康吗？** —— 有没有长事务、锁等待、归档失败、复制延迟、WAL 堆积、I/O 异常？
2. **慢在哪里？** —— 是 SQL 本身慢、执行计划选错、统计信息过期、排序/哈希落盘、等锁，还是 I/O 瓶颈？
3. **改完之后真的变好了吗？** —— 用同一组查询、同一份数据、同一个 `EXPLAIN (ANALYZE, BUFFERS)` 对比前后差异。

```mermaid
flowchart LR
    A["监控发现异常<br/>pg_stat_activity / pg_stat_statements / 日志"] --> B["定位类型<br/>等锁？慢 SQL？I/O？自动清理？"]
    B --> C["获取证据<br/>EXPLAIN (ANALYZE, BUFFERS)<br/>pg_locks / pg_stat_io / pg_stat_wal"]
    C --> D["提出假设<br/>缺索引？统计过期？work_mem 不足？"]
    D --> E["最小化修改<br/>建索引 / ANALYZE / 改写 SQL / 调参数"]
    E --> F["用相同负载验证<br/>对比耗时、Buffers、Rows"]
    F -->|未达预期| C
    F -->|达到预期| G["记录变更并持续观察"]
```

---

## 20.2 实验环境准备

本章的性能实验使用独立模式 `tune`，不会修改 `shop` 示例库。请在 PostgreSQL 19 的 `pgbook` 数据库中执行。

```sql
DROP SCHEMA IF EXISTS tune CASCADE;
CREATE SCHEMA tune;

CREATE TABLE tune.tune_customers (
    customer_id integer PRIMARY KEY,
    name text NOT NULL,
    region text NOT NULL
);

INSERT INTO tune.tune_customers (customer_id, name, region)
SELECT g,
       '客户' || g,
       (ARRAY['华东','华北','华南','西南','东北'])[1 + (g % 5)]
FROM generate_series(1, 5000) AS g;

CREATE TABLE tune.tune_orders (
    order_id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    customer_id integer NOT NULL REFERENCES tune.tune_customers(customer_id),
    status text NOT NULL,
    amount numeric(10,2) NOT NULL,
    created_at timestamptz NOT NULL,
    note text NOT NULL
);

INSERT INTO tune.tune_orders (customer_id, status, amount, created_at, note)
SELECT 1 + (g % 5000),
       CASE WHEN g % 100 = 0 THEN 'cancelled'
            WHEN g % 10 = 0 THEN 'pending'
            WHEN g % 3 = 0 THEN 'shipped'
            ELSE 'paid' END,
       round((10 + (g % 9000) / 100.0)::numeric, 2),
       timestamptz '2026-01-01 00:00:00+08' - (g % 31536000) * interval '1 second',
       repeat(md5(g::text), 4)
FROM generate_series(1, 200000) AS g;

CREATE TABLE tune.tune_jobs (
    job_id integer PRIMARY KEY,
    status text NOT NULL
);
INSERT INTO tune.tune_jobs VALUES (1, 'queued'), (2, 'queued'), (3, 'done');

ANALYZE tune.tune_customers;
ANALYZE tune.tune_orders;
ANALYZE tune.tune_jobs;
```

查看各表占用空间：

```sql
SELECT relname,
       pg_size_pretty(pg_total_relation_size(relid)) AS total_size
FROM pg_catalog.pg_statio_user_tables
WHERE schemaname = 'tune'
ORDER BY pg_total_relation_size(relid) DESC;
```

示例输出（数据文件和索引大小会随版本、对齐和页面填充略有差异）：

```text
      relname      | total_size 
-------------------+------------
 tune_orders       | 43 MB
 tune_customers    | 424 kB
 tune_jobs         | 32 kB
```

> 本章的 SQL 示例默认连接到 `pgbook` 数据库。命令行工具示例使用环境变量简化连接参数：
>
> ```bash
> export PGHOST=127.0.0.1
> export PGPORT=5433
> export PGUSER=root
> export PGDATABASE=pgbook
> export PGPASSWORD='你的密码'
> ```
>
> 请按你的实际环境修改端口、用户和密码；不要把真实密码提交到版本库或写进公开文档。

---

## 20.3 逻辑备份：pg_dump、pg_dumpall 与 pg_restore

### 20.3.1 pg_dump 的四种输出格式

`pg_dump` 只备份**单个数据库**，不会备份角色、表空间定义等集群级对象（这些由 `pg_dumpall` 负责）。它的一致性来自一个可重复读快照：备份期间其他会话可以继续读写，不会看到半截事务的数据。

| 格式 | 参数 | 特点 | 适用场景 |
|---|---|---|---|
| 纯 SQL 文本 | `-Fp`（默认） | 可读、可用 `psql` 直接执行；不支持并行恢复 | 小库、审查 DDL、迁移到其他数据库 |
| 自定义归档 | `-Fc` | 二进制、默认压缩、支持 `pg_restore` 选择对象和并行恢复 | 最常用的单库备份 |
| 目录格式 | `-Fd` | 每个表/对象一个文件，支持 `-j` 并行导出与并行恢复 | 大库、需要并行加速 |
| tar 格式 | `-Ft` | 单个 tar 文件，不能选择性恢复，`pg_restore` 支持有限 | 归档打包、简单传输 |

常用选项：

- `-f file`：输出文件或目录。
- `-j N`：并行导出，仅目录格式支持。
- `-Z level`：压缩级别；自定义/目录格式默认使用 gzip 压缩，也可指定 `zstd` 等（取决于编译支持）。
- `-n schema` / `-N schema`：包含/排除模式。
- `-t pattern` / `-T pattern`：包含/排除表；`-t` 支持通配符。
- `--no-owner` / `--no-privileges`：恢复时不设置对象所有者、不恢复 GRANT/REVOKE；跨用户恢复时常用。
- `--clean --if-exists`：在恢复前生成 `DROP` 语句；对生产库要格外谨慎，因为会删除目标库中的同名对象。
- `--lock-wait-timeout=5s`：获取表锁时最多等待多久，避免备份被长事务卡住。
- `--serializable-deferrable`：要求快照可串行化且可延迟，适用于对一致性有严格要求的场景（可能等待或失败）。
- `--inserts` / `--column-inserts`：用 INSERT 而不是 COPY 输出数据，可读性更好但通常更慢、文件更大。

### 20.3.2 单库备份与查看归档内容

先做一次自定义格式备份和一次目录格式并行备份：

```bash
# 自定义格式：最常用的单库备份
pg_dump -Fc -f /tmp/ch20_pgbook.dump

# 目录格式 + 2 个并行 worker
pg_dump -Fd -j 2 -f /tmp/ch20_pgbook_dir

# 只备份 tune 模式
pg_dump -n tune -Fc -f /tmp/ch20_tune.dump

# 只导出单表数据与结构为纯 SQL
pg_dump -t 'tune.tune_jobs' -Fp -f /tmp/ch20_tune_jobs.sql
```

查看归档的目录（TOC）：

```bash
pg_restore -l /tmp/ch20_pgbook.dump | head -40
```

示例输出（节选）：

```text
;
; Archive created at 2026-12-18 11:25:44 CST
;     dbname: pgbook
;     TOC Entries: 238
;     Compression: gzip
;     Dump Version: 1.16-0
;     Format: CUSTOM
;     Integer: 4 bytes
;     Offset: 8 bytes
;     Dumped from database version: 19.0 (Homebrew)
;     Dumped by pg_dump version: 19.0 (Homebrew)
;
; Selected TOC Entries:
;
...
```

`pg_restore -l` 输出中的每一项都有 TOC 编号，恢复时可以配合 `-L list_file` 只恢复选中的对象，例如只恢复某张表的数据：

```bash
pg_restore -l /tmp/ch20_pgbook.dump > /tmp/ch20_toc.txt
# 编辑 /tmp/ch20_toc.txt，只保留需要的条目（例如 TABLE DATA tune tune_jobs）
pg_restore -L /tmp/ch20_toc.txt -d pgbook_restore /tmp/ch20_pgbook.dump
```

> **注意**：使用 `-L` 选择性恢复时，表结构、约束、序列、索引等依赖对象必须一并考虑；只恢复 `TABLE DATA` 而目标表不存在会失败。

### 20.3.3 恢复到新数据库

最安全的恢复方式是恢复到**新数据库**，确认数据无误后再决定是否切换流量：

```bash
# 1. 创建空数据库（用 template0 避免模板库中的对象干扰）
psql -d postgres -c "DROP DATABASE IF EXISTS ch20_restore;"
psql -d postgres -c "CREATE DATABASE ch20_restore TEMPLATE template0;"

# 2. 恢复：跨用户/跨环境时常用 --no-owner --no-privileges
pg_restore -d ch20_restore --no-owner --no-privileges /tmp/ch20_pgbook.dump

# 3. 验证关键行数与对象
psql -d ch20_restore -c "SELECT count(*) AS orders FROM tune.tune_orders;"
psql -d ch20_restore -c "SELECT count(*) AS books FROM shop.books;"

# 4. 清理测试库
psql -d postgres -c "DROP DATABASE ch20_restore;"
```

示例验证结果：

```text
 orders 
--------
 200000
(1 row)

 books 
-------
    32
(1 row)
```

`pg_restore` 常用选项：

- `-j N`：并行恢复，要求归档为目录格式（自定义格式也支持并行恢复数据，但某些步骤仍串行）。
- `--single-transaction`：把整个恢复放在一个事务中；适合小库，失败时整体回滚。
- `--clean --if-exists`：先删除同名对象；只在确认目标库可以覆盖时使用。
- `--no-owner` / `--no-privileges`：不恢复所有权和权限，适合把备份恢复到不同用户/环境。
- `--role=role_name`：以指定角色执行恢复，用于权限切换。
- `--exit-on-error`：遇到第一个错误即停止，便于脚本化检查。
- `--section=pre-data|data|post-data`：分阶段恢复；例如先 `pre-data`，再 `data`，最后 `post-data` 创建索引和约束，可缩短导入窗口（但要注意约束失败的处理）。
- `--disable-triggers`：恢复数据时禁用目标表上的用户触发器；仅超级用户可用，且需要自行承担一致性风险。

### 20.3.4 pg_dumpall：角色、表空间与全局对象

`pg_dumpall` 备份整个集群的逻辑内容，包括：

- 所有数据库（除非用 `--globals-only` 只导出全局对象）；
- 角色与角色属性（包括密码哈希、成员关系）；
- 表空间定义；
- 每个数据库中的对象和数据。

常用方式：

```bash
# 只导出全局对象：角色、表空间等
pg_dumpall --globals-only -f /tmp/ch20_globals.sql

# 导出整个集群（包含所有数据库），纯 SQL
pg_dumpall -f /tmp/ch20_all.sql

# 只导出某个数据库的全局对象 + 该库（实际生产更常用 pg_dumpall --globals-only + pg_dump 逐库）
```

`pg_dumpall --globals-only` 的输出包含 `CREATE ROLE` / `ALTER ROLE` 等语句，其中可能包含密码哈希。示例中应脱敏：

```text
-- pg_dumpall --globals-only 的输出片段（已脱敏）
CREATE ROLE app_user;
ALTER ROLE app_user WITH LOGIN PASSWORD '<password-hash>';
GRANT pg_read_all_data TO app_user;
```

> **安全提醒**：
> 1. 备份文件可能包含业务数据、密码哈希、个人身份信息，必须限制文件权限并加密存储/传输。
> 2. 不要把 `pg_dumpall` 输出直接贴到工单、聊天或公开仓库。
> 3. 恢复全局对象前确认目标集群没有同名角色冲突；`pg_dumpall` 默认不会自动清理已有角色。
> 4. `pg_dump` 备份的数据库中如果使用了扩展，目标环境必须安装对应扩展；否则恢复会失败或留下未创建的对象。

### 20.3.5 逻辑备份的边界

逻辑备份适合：

- 跨主版本升级、迁移到不同平台/云数据库；
- 单库、单模式、单表或少量对象的恢复；
- 需要审查 DDL 或做数据脱敏导出；
- 作为物理备份的补充（例如防止误删单表后快速恢复）。

逻辑备份不适合：

- 需要恢复到“今天 10:23:45 删除之前”的状态——`pg_dump` 没有时间维度，必须依赖 PITR；
- 超大数据库的高频备份——导出/重建索引可能耗时很长，且会消耗大量 I/O；
- 需要保证 RPO 为秒级/分钟级的核心业务——需要 WAL 归档或物理复制。

---

## 20.4 物理备份、WAL 归档与时间点恢复（PITR）

### 20.4.1 物理备份的基本概念

物理备份直接复制数据库集群的数据文件（`base/`、`global/`、`pg_wal/` 等），通常有两种方式：

1. **在线基础备份**：使用 `pg_basebackup` 或底层 API（`pg_backup_start` / `pg_backup_stop`）在数据库运行时复制整个集群，并记录备份开始/结束的 WAL 位置。
2. **文件系统快照**：先调用 `pg_backup_start`，再对数据目录所在文件系统做原子快照，最后调用 `pg_backup_stop`；要求存储支持一致性快照，且必须正确归档快照期间的 WAL。

物理备份恢复的关键是：**数据文件必须与备份期间及之后生成的 WAL 一致**。因此：

- 仅复制数据文件而不保留备份期间/之后的 WAL，可能无法恢复到一个一致状态，更无法做 PITR；
- 备份必须包含 `backup_label`、`backup_manifest`（`pg_basebackup` 生成）等元数据；
- WAL 归档必须连续，且包含基础备份开始到目标恢复点之间的所有 WAL 段和历史文件。

### 20.4.2 查看 WAL 归档相关配置

先观察当前实例的 WAL 与归档设置：

```sql
SELECT name, setting, unit, context, short_desc
FROM pg_settings
WHERE name IN ('wal_level', 'archive_mode', 'archive_command',
               'archive_timeout', 'summarize_wal')
ORDER BY name;
```

示例输出（本地测试实例未开启归档）：

```text
     name       | setting | unit | context |                        short_desc                        
----------------+---------+------+---------+----------------------------------------------------------
 archive_command | (disabled) |  | sighup  | Sets the shell command that will be called to archive a WAL file.
 archive_mode    | off     |      | postmaster | Allows archiving of WAL files using archive_command.
 archive_timeout | 0       | s    | sighup  | Forces a switch to the next WAL file if a new file has not been started within N seconds.
 summarize_wal   | off     |      | sighup  | Enables WAL summarization for incremental backups.
 wal_level       | replica |      | postmaster | Sets the level of information written to the WAL.
```

关键参数：

| 参数 | 作用 | 注意 |
|---|---|---|
| `wal_level` | 决定 WAL 记录的信息量；`replica` 是开启归档/复制的最低常用级别 | 修改需要重启 |
| `archive_mode` | 开启/关闭 WAL 归档；`on` 表示持续归档，`always` 用于备库也归档 | 修改需要重启 |
| `archive_command` | 每归档一个 WAL 段时执行的 shell 命令；用 `%p` 表示 WAL 文件路径、`%f` 表示文件名 | 命令返回 0 才算成功；失败会重试并阻塞后续段 |
| `archive_library` | 使用动态库归档（PostgreSQL 15+） | 与 `archive_command` 二选一 |
| `archive_timeout` | 强制切换 WAL 段，避免低写入时归档延迟 | 设得太小会生成大量未满的 WAL 段 |
| `summarize_wal` | 生成 WAL 摘要，供增量基础备份使用（PostgreSQL 17+） | 增量备份要求开启；需配合 `wal_level=replica` 或 `logical` |

查看当前 WAL 位置和归档统计：

```sql
SELECT pg_current_wal_lsn() AS current_lsn,
       pg_walfile_name(pg_current_wal_lsn()) AS current_wal_file;

SELECT archived_count, failed_count, last_archived_wal, last_failed_wal
FROM pg_stat_archiver;
```

示例输出：

```text
 current_lsn |   current_wal_file   
-------------+----------------------
 0/160001A8  | 000000010000000000000016
(1 row)

 archived_count | failed_count | last_archived_wal | last_failed_wal 
----------------+--------------+-------------------+-----------------
              0 |            0 |                   | 
(1 row)
```

### 20.4.3 配置 WAL 归档

下面是最小化的本地归档配置示例（生产环境请使用独立归档目录/对象存储，并做好权限和监控）：

```text
# postgresql.conf 示例：开启归档
wal_level = replica
archive_mode = on
archive_command = 'test ! -f /var/lib/pgbackup/wal/%f && cp %p /var/lib/pgbackup/wal/%f'
archive_timeout = 60s
```

说明：

- `test ! -f ... && cp ...` 避免覆盖已存在的归档文件；如果目标已存在，命令返回非 0 会触发重试，因此生产脚本要确保“已存在且内容相同”时返回成功，或使用更健壮的归档工具。
- `archive_command` 以 PostgreSQL 服务器进程的操作系统用户执行，必须对该目录有写权限。
- 修改 `archive_mode` 需要重启 PostgreSQL；修改 `archive_command` 只需 reload。
- 通过 `pg_stat_archiver.failed_count` 和日志监控归档失败；归档失败会导致 `pg_wal` 目录持续增长，最终撑满磁盘。
- 归档目录必须与数据目录分离（最好在另一台机器或对象存储），否则磁盘损坏会同时丢失数据和备份。
- 归档文件应只读保存，并设置合理的保留期；PITR 依赖从基础备份开始的所有连续 WAL。

> **版本提示**：`archive_library` 自 PostgreSQL 15 起提供；`summarize_wal` 与增量基础备份自 PostgreSQL 17 起提供。旧版本请使用 `archive_command` 并采用完整基础备份。

### 20.4.4 使用 pg_basebackup 做基础备份

`pg_basebackup` 通过复制协议连接数据库，生成一个可直接用于恢复或搭建备库的基础备份。它要求：

- 连接用户具有 `REPLICATION` 权限（或超级用户）；
- `pg_hba.conf` 允许该用户从备份主机发起 `replication` 连接；
- `max_wal_senders` 足够（默认通常为 10）；
- 目标目录为空或不存在。

常用选项：

- `-D directory`：输出目录。
- `-X stream|fetch|none`：如何获取备份期间产生的 WAL。`stream` 通过额外连接实时流式传输 WAL，最常用；`fetch` 在备份结束时从 `pg_wal` 读取；`none` 要求自己另行归档。
- `-c fast|spread`：检查点模式。`fast` 立即触发检查点（备份开始更快）；`spread` 把检查点分散到 `checkpoint_timeout` 内（对主库 I/O 更友好）。
- `-Fp|Ft`：输出明文目录或 tar 包。
- `-z` / `-Z`：压缩（取决于格式和编译支持）。
- `-R`：自动写入 `standby.signal` 和主库连接参数，用于直接搭建流复制备库。
- `--manifest-checksums`：备份清单校验算法。
- `--incremental=manifest`：增量备份（PostgreSQL 17+），参数是上一次备份的 `backup_manifest` 路径；要求 `summarize_wal=on`，且必须保留完整备份链。
- `--checkpoint` / `--wal-method`：控制检查点和 WAL 获取方式。

基础备份示例：

```bash
# 全量基础备份（明文目录，流式获取 WAL）
pg_basebackup -D /tmp/ch20_main_base -X stream -c fast

# 校验备份文件与清单
pg_verifybackup /tmp/ch20_main_base

# 如果主库已开启 summarize_wal，可以做增量备份：
# pg_basebackup -D /tmp/ch20_main_inc -X stream -c fast \
#   --incremental=/tmp/ch20_main_base/backup_manifest
#
# 将完整备份与增量备份合并为可恢复的完整备份（PostgreSQL 17+）：
# pg_combinebackup -o /tmp/ch20_combined /tmp/ch20_main_base /tmp/ch20_main_inc
```

示例输出：

```text
backup successfully verified
```

> **版本提示**：增量基础备份与 `pg_combinebackup` 自 PostgreSQL 17 起支持。增量备份依赖 WAL 摘要（`pg_wal/summaries/`），如果 `summarize_wal=off`，会报错：
>
> ```text
> pg_basebackup: error: could not initiate base backup: ERROR: incremental backups cannot be taken unless WAL summarization is enabled
> ```
>
> 另外，增量备份不是“只保留最后一个增量文件”就能恢复：恢复时必须保留从全量备份到目标增量备份的整条链，并用 `pg_combinebackup` 按从旧到新的顺序合并。备份目录之间的依赖关系需要自行记录，PostgreSQL 不会自动管理保留策略。

### 20.4.5 完整的 PITR 实验（独立临时集群）

为了不污染主实例，下面在 `/tmp/ch20_pitr` 启动一个独立 PostgreSQL 19 集群，使用端口 5434（源集群）和 5435（恢复集群），完整演示：

1. 开启 WAL 归档；
2. 插入数据并做一次基础备份；
3. 再插入数据，创建一个命名还原点（`pg_create_restore_point`）；
4. 继续插入并删除数据，模拟误操作；
5. 用基础备份 + 归档 WAL 恢复到还原点；
6. 观察时间线从 1 变为 2，恢复结果只包含还原点之前的数据。

```bash
#!/bin/bash
set -euo pipefail

# 请确保使用 PostgreSQL 19 的 bin 目录；按你的安装路径调整
export PATH=/opt/homebrew/opt/postgresql@19/bin:$PATH

BASE=/tmp/ch20_pitr
rm -rf "$BASE"
mkdir -p "$BASE/archive"

# 1. 初始化临时集群（仅本地实验使用 trust，生产不要这样做）
initdb -D "$BASE/data" -A trust -U postgres > "$BASE/initdb.log" 2>&1

cat >> "$BASE/data/postgresql.conf" <<'EOF'
port = 5434
listen_addresses = '127.0.0.1'
unix_socket_directories = '/tmp'
wal_level = replica
archive_mode = on
archive_command = 'cp "%p" "/tmp/ch20_pitr/archive/%f"'
archive_timeout = 2
EOF

pg_ctl -D "$BASE/data" -l "$BASE/server.log" -w start > /dev/null
PSQL="psql -h 127.0.0.1 -p 5434 -U postgres -d postgres -X -v ON_ERROR_STOP=1"

# 2. 创建测试表并写入第一行
$PSQL -c "CREATE TABLE pitr_demo(id int PRIMARY KEY, note text);"
$PSQL -c "INSERT INTO pitr_demo VALUES (1, 'row1');"
$PSQL -c "SELECT pg_switch_wal();"

# 3. 基础备份（包含备份期间所需 WAL）
pg_basebackup -h 127.0.0.1 -p 5434 -U postgres \
  -D "$BASE/base" -X stream -c fast > "$BASE/basebackup.log" 2>&1

# 4. 继续写入，创建还原点，然后制造“误删”
$PSQL -c "INSERT INTO pitr_demo VALUES (2, 'row2');"
$PSQL -c "SELECT pg_create_restore_point('before_delete');"
$PSQL -c "INSERT INTO pitr_demo VALUES (3, 'row3');"
$PSQL -c "DELETE FROM pitr_demo WHERE id = 2;"
$PSQL -c "SELECT pg_switch_wal();"
$PSQL -c "SELECT * FROM pitr_demo ORDER BY id;"
sleep 1

# 5. 停止源集群
pg_ctl -D "$BASE/data" -w stop > /dev/null

# 6. 复制基础备份，清理其自带的 pg_wal，改为从归档恢复
cp -R "$BASE/base" "$BASE/restore"
find "$BASE/restore/pg_wal" -mindepth 1 -delete

cat >> "$BASE/restore/postgresql.conf" <<'EOF'
port = 5435
restore_command = 'cp "/tmp/ch20_pitr/archive/%f" "%p"'
recovery_target_name = 'before_delete'
recovery_target_action = 'promote'
EOF
touch "$BASE/restore/recovery.signal"

# 7. 启动恢复集群并验证
pg_ctl -D "$BASE/restore" -l "$BASE/restore.log" -w start > /dev/null
psql -h 127.0.0.1 -p 5435 -U postgres -d postgres -X -v ON_ERROR_STOP=1 \
  -c "SELECT pg_is_in_recovery();" \
  -c "SELECT * FROM pitr_demo ORDER BY id;" \
  -c "SELECT timeline_id FROM pg_control_checkpoint();"

pg_ctl -D "$BASE/restore" -w stop > /dev/null
```

示例输出（关键部分）：

```text
 pg_create_restore_point 
-------------------------
 0/030001E8
(1 row)

 id | note 
----+------
  1 | row1
  3 | row3
(2 rows)

 pg_is_in_recovery 
-------------------
 f
(1 row)

 id | note 
----+------
  1 | row1
  2 | row2
(2 rows)

 timeline_id 
-------------
           2
(1 row)
```

恢复日志中的关键行：

```text
LOG:  starting point-in-time recovery to "before_delete"
LOG:  redo starts at 0/02000028
LOG:  restored log file "000000010000000000000003" from archive
LOG:  recovery stopping at restore point "before_delete", time 2026-12-18 11:26:31.347499+08
LOG:  redo done at 0/03000180
LOG:  selected new timeline ID: 2
LOG:  archive recovery complete
```

结果解释：

- 源集群最终有 `row1` 和 `row3`（`row2` 被删除）；
- 恢复集群只恢复到还原点 `before_delete`，因此包含 `row1`、`row2`，不包含还原点之后的 `row3`；
- 恢复完成后 `pg_is_in_recovery()` 返回 `false`，说明已经提升（promote）为可写主库；
- 时间线从 1 变成 2。因为恢复后的数据库在某个历史时间点“分叉”出了新的历史，继续使用新时间线可以避免与旧时间线的 WAL 混淆；
- 恢复过程中，`restore_command` 从归档目录复制 WAL 文件；缺少的 WAL 文件（例如未来的段）会让恢复命令返回失败，这是正常现象，归档恢复会在到达目标后停止。

```mermaid
sequenceDiagram
    participant S as 源集群（时间线 1）
    participant A as WAL 归档目录
    participant R as 恢复集群（新时间线 2）
    S->>A: 归档 WAL 段（archive_command）
    S->>S: 插入 row1
    S-->>R: pg_basebackup 基础备份
    S->>S: 插入 row2
    S->>S: pg_create_restore_point('before_delete')
    S->>S: 插入 row3
    S->>S: DELETE row2（误操作）
    S->>A: 归档后续 WAL
    R->>A: restore_command 读取 WAL
    R->>R: 重放到 before_delete
    R->>R: 提升并切换到时间线 2
    Note over R: 结果：row1、row2，无 row3
```

### 20.4.6 PITR 目标与恢复参数

除了 `recovery_target_name`，还可以使用以下恢复目标：

| 参数 | 含义 |
|---|---|
| `recovery_target_time` | 恢复到指定时间戳；适合“误操作发生在 10:23 左右，恢复到 10:22:30” |
| `recovery_target_xid` | 恢复到指定事务 ID 提交之后/之前 |
| `recovery_target_lsn` | 恢复到指定 WAL 位置 |
| `recovery_target_name` | 恢复到 `pg_create_restore_point()` 创建的命名还原点 |
| `recovery_target_inclusive` | 目标点本身是否包含在恢复范围内（默认 `on`） |
| `recovery_target_action` | 到达目标后的动作：`pause`（默认，暂停供检查）、`promote`（提升为可写）、`shutdown`（停止） |
| `recovery_target_timeline` | 指定恢复到哪条时间线；`latest` 表示最新时间线 |

常用恢复相关参数：

```text
# 恢复集群的 postgresql.conf 示例
restore_command = 'cp /var/lib/pgbackup/wal/%f %p'
recovery_target_time = '2026-12-18 10:22:30+08'
recovery_target_action = 'promote'
# 可选：恢复结束后执行的命令
# recovery_end_command = 'echo "recovery finished" >> /var/log/pg/restore.log'
```

- 需要恢复时，在数据目录创建 `recovery.signal`（或 `standby.signal`，用于搭建备库）。如果同时存在，`recovery.signal` 优先。
- 恢复完成后，PostgreSQL 会自动删除 `recovery.signal`（除非使用了某些特殊配置），并在提升后生成新的时间线历史文件（如 `00000002.history`）。
- 恢复目标时间要早于误操作发生时间；如果误操作是 `DROP TABLE`，要恢复到 `DROP` 事务提交之前。
- 恢复后先以只读方式检查数据，再开放写入；如果恢复到 `pause` 状态，可以用 `SELECT pg_wal_replay_resume();` 或 `pg_ctl promote` 继续/提升。
- 归档目录中必须保留从基础备份开始到目标恢复点之间的所有 WAL，以及跨时间线所需的历史文件。**不要在没有确认备份链完整前清理旧 WAL 归档。**

### 20.4.7 增量备份与备份校验

PostgreSQL 17 引入增量基础备份与 `pg_combinebackup`。其核心流程是：

```mermaid
flowchart LR
    F["全量基础备份<br/>backup_manifest"] --> I1["增量备份 1<br/>--incremental=全量 manifest"]
    I1 --> I2["增量备份 2<br/>--incremental=增量 1 manifest"]
    F --> C["pg_combinebackup<br/>按顺序合并"]
    I1 --> C
    I2 --> C
    C --> V["pg_verifybackup 校验"]
    V --> R["恢复/复制"]
```

使用条件与限制：

1. 服务器必须启用 `summarize_wal = on`，且 `wal_level` 为 `replica` 或 `logical`（不能是 `minimal`）。
2. 每次增量备份都要指定上一次备份的 `backup_manifest`；服务端根据 WAL 摘要找出自上次备份以来变化的块。
3. 必须保留全量备份和所有依赖的增量备份，直到最后一次依赖它们的恢复不再需要。
4. 恢复时先 `pg_combinebackup` 合并为一个完整备份，再按普通基础备份的方式配置恢复。
5. 增量备份并不总是更小：如果大部分数据都在变化，增量可能接近全量；小数据库通常直接用全量备份更简单。
6. 在备库上做增量备份可能因为缺少新的 restartpoint 而失败；在主库上每次基础备份都会触发检查点，条件更容易满足。

校验工具：

- `pg_verifybackup`：根据 `backup_manifest` 校验基础备份中的文件是否存在、大小和校验和是否匹配；它不能替代“实际恢复演练”。
- `pg_waldump`：查看 WAL 记录，排查恢复问题（例如 `pg_waldump 000000010000000000000003 | head`）。
- `pg_checksums`：检查/启用数据页校验和（需在集群停止时进行，且要谨慎操作）。
- `pg_rewind`：主备切换后让旧主库重新加入时使用，不是备份工具；使用前必须理解时间线和 WAL 日志。

> 本章不展开流复制备库的搭建细节；PITR 与流复制可以组合使用：备库持续接收 WAL，归档目录保存历史 WAL，主库误操作时用基础备份 + 归档恢复到过去。

---

## 20.5 备份策略与恢复演练

### 20.5.1 3-2-1 原则与备份分层

一个可落地的备份方案通常不是“一个工具”，而是多层组合：

- **3-2-1 原则**：至少 3 份数据副本，保存在 2 种不同介质/系统上，其中 1 份异地或离线保存。
- **全量基础备份**：例如每周一次 `pg_basebackup`（或每天一次，取决于数据量和恢复时间要求）。
- **增量/差异备份**：数据量大、全量窗口长时，使用 PostgreSQL 17+ 的增量基础备份；或继续采用全量 + 归档 WAL 的方案。
- **持续 WAL 归档**：提供分钟级 RPO 和 PITR 能力。
- **逻辑备份**：按需 `pg_dump` 关键库/模式，用于单对象恢复、升级迁移和防止逻辑错误（例如误删单表）。
- **全局对象备份**：`pg_dumpall --globals-only` 保存角色、表空间等；它应与数据库备份分开管理，并注意密码哈希的保密。
- **配置与外部对象**：`postgresql.conf`、`pg_hba.conf`、SSL 证书、扩展、外部脚本、定时任务定义也应纳入版本管理或配置备份。

```mermaid
flowchart TB
    subgraph Backup["备份分层"]
        B1["每周全量基础备份<br/>pg_basebackup"]
        B2["每日增量备份<br/>PG17+ / 或每日全量"]
        B3["持续 WAL 归档<br/>分钟级 RPO"]
        B4["每日/每周逻辑备份<br/>pg_dump 关键库"]
        B5["全局对象与配置备份<br/>pg_dumpall --globals-only"]
    end
    B1 --> R["恢复能力"]
    B2 --> R
    B3 --> R
    B4 --> R
    B5 --> R
    R --> T["定期恢复演练"]
    T --> M["验证 RPO / RTO 是否达标"]
    M --> Backup
```

### 20.5.2 保留策略与常见错误

保留策略至少要回答：

1. **基础备份保留多久？** 至少覆盖最长的恢复目标窗口；如果要求恢复到 30 天前，就必须保留 30 天内可用的基础备份及其之后的 WAL。
2. **WAL 归档保留多久？** 必须覆盖所有保留的基础备份的起点；在最早的基础备份过期前，不能删除其所需的 WAL。
3. **增量备份链是否完整？** 删除任何一个父备份都可能导致后续增量备份无法恢复。
4. **恢复演练多久一次？** 建议至少每季度做一次完整恢复演练；核心系统可缩短到每月或每周，并记录实际 RTO。
5. **备份是否加密、是否异地？** 本地备份无法抵御磁盘损坏、机房故障或勒索软件；至少一份应离线或异地保存。

常见错误：

- **只做流复制，不做备份**：备库会同步 `DROP TABLE`、`DELETE`、错误迁移，无法回到过去。
- **只备份数据目录，不备份 WAL**：无法做 PITR，甚至可能因备份期间 WAL 不一致而无法启动。
- **备份文件从不校验、从不恢复**：等到真正故障时才发现备份损坏或缺少 WAL。
- **归档失败无人监控**：`pg_wal` 持续增长，最终磁盘满导致数据库停止。
- **用 `pg_dump` 做 PITR**：逻辑备份没有时间点概念。
- **删除“看起来没用”的旧 WAL**：可能破坏最早基础备份到当前时间点的恢复链。
- **备份文件权限过宽**：备份包含业务数据和密码哈希，泄露风险高。

### 20.5.3 恢复演练清单

每次恢复演练至少记录：

- 使用的备份文件/目录、时间、校验和或 `pg_verifybackup` 结果；
- 恢复的目标时间点/还原点/LSN；
- 是否使用了归档 WAL、归档目录路径、恢复开始与结束时间；
- 恢复后的数据库检查：关键表行数、最近订单、序列当前值、扩展、角色权限、应用连接测试；
- 实际 RPO（丢失了多少数据）和实际 RTO（从决定恢复到服务可用耗时多久）；
- 发现的问题与改进项（例如缺少某个 WAL 段、备份脚本未处理锁等待、恢复步骤文档过期）。

只有演练通过，并且指标满足业务要求，备份方案才算真正成立。

---

## 20.6 监控体系：从实例到会话

### 20.6.1 监控视图地图

PostgreSQL 的监控视图大致分为几层：

```mermaid
flowchart TB
    OS["操作系统 / 存储<br/>CPU、内存、磁盘、网络"] --> INST["实例级<br/>pg_stat_database / pg_stat_bgwriter / pg_stat_checkpointer<br/>pg_stat_wal / pg_stat_io / pg_stat_archiver"]
    INST --> DB["数据库级<br/>pg_stat_database / pg_stat_database_conflicts"]
    DB --> OBJ["对象级<br/>pg_stat_user_tables / pg_stat_user_indexes<br/>pg_stat_autovacuum_scores / pg_stat_progress_*"]
    OBJ --> SES["会话与语句级<br/>pg_stat_activity / pg_stat_statements / 日志"]
    SES --> LOCK["锁与等待<br/>pg_locks / pg_blocking_pids / pg_stat_lock"]
```

### 20.6.2 会话与活动：pg_stat_activity

`pg_stat_activity` 每个后端进程一行，最重要的列包括：

| 列 | 含义 |
|---|---|
| `pid` | 后端进程 PID |
| `usename` / `application_name` / `client_addr` | 用户、应用名、客户端地址 |
| `state` | `active`、`idle`、`idle in transaction`、`idle in transaction (aborted)`、`fastpath function call`、`disabled` |
| `wait_event_type` / `wait_event` | 当前等待类型与事件；正在执行时通常为 NULL |
| `query_start` / `xact_start` / `state_change` | 当前语句开始、事务开始、状态变化时间 |
| `backend_xmin` | 事务快照的 xmin，可用于判断长事务是否阻止 VACUUM 清理 |
| `query` | 当前或最近一条 SQL（受 `track_activity_query_size` 限制） |
| `backend_type` | `client backend`、`autovacuum worker`、`checkpointer` 等 |

查询当前客户端会话：

```sql
SELECT pid, usename, application_name, client_addr, state,
       wait_event_type, wait_event,
       now() - xact_start AS xact_age,
       now() - query_start AS query_age,
       left(query, 60) AS query
FROM pg_stat_activity
WHERE backend_type = 'client backend'
ORDER BY xact_start NULLS LAST, pid;
```

示例输出（只显示当前 psql 会话）：

```text
  pid  | usename | application_name | client_addr | state  | wait_event_type | wait_event | xact_age | query_age | query
-------+---------+------------------+-------------+--------+-----------------+------------+----------+-----------+-------
 43851 | root    | psql             | 127.0.0.1   | active |                 |            | 00:00:00 | 00:00:00  | SELECT pid, ...
```

实践要点：

- **`idle in transaction` 是危险状态**：事务打开但不执行 SQL，会持有锁和旧快照，阻止 VACUUM 回收死元组。可设置 `idle_in_transaction_session_timeout` 自动终止。
- **`state = 'active'` 且 `wait_event_type = 'Lock'`**：通常是在等锁，不是 SQL 本身慢；应结合 `pg_blocking_pids()` 找到阻塞者。
- **`state = 'active'` 且 `wait_event_type = 'IO'`**：可能在等磁盘 I/O；结合 `pg_stat_io` 和操作系统指标判断。
- 非超级用户只能看到自己会话的完整 `query` 文本，其他会话的查询文本可能被隐藏；监控账号通常需要 `pg_read_all_stats` 或超级用户权限。
- `query` 可能包含敏感字面量；不要把 `pg_stat_activity` 的原始查询文本随意暴露给不受信任的用户或外部系统。

### 20.6.3 数据库级统计：pg_stat_database

`pg_stat_database` 每个数据库一行（另有共享对象一行），统计值自上次 `stats_reset` 以来累计：

```sql
SELECT datname, numbackends, xact_commit, xact_rollback,
       blks_read, blks_hit,
       round(100.0 * blks_hit / NULLIF(blks_read + blks_hit, 0), 2) AS hit_ratio,
       temp_files, pg_size_pretty(temp_bytes) AS temp_bytes, deadlocks
FROM pg_stat_database
WHERE datname = current_database();
```

示例输出（数值随实例变化）：

```text
 datname | numbackends | xact_commit | xact_rollback | blks_read | blks_hit | hit_ratio | temp_files | temp_bytes | deadlocks
---------+-------------+-------------+---------------+-----------+----------+-----------+------------+------------+-----------
 pgbook  |           1 |        8989 |           693 |      5490 | 11913389 |     99.95 |        159 | 263 MB     |         1
```

解读：

- `blks_hit / (blks_read + blks_hit)` 是共享缓冲区命中率。命中率高通常说明工作集被缓存，但**不能单独作为调优目标**：顺序扫描、冷数据查询天然会读盘，命中率 99% 仍可能有慢查询。
- `temp_files` / `temp_bytes` 增长说明有排序、哈希或物化操作落盘；结合 `log_temp_files`、`EXPLAIN (ANALYZE, BUFFERS)` 定位。
- `xact_rollback` 比例高可能说明应用频繁报错、死锁重试或显式回滚，需要结合日志分析。
- `deadlocks` 非零说明发生过死锁；应检查应用加锁顺序、长事务和 `log_lock_waits`。
- `stats_reset` 可判断统计是否被重置；监控系统应记录采集时间，避免把累计值当成瞬时速率。

### 20.6.4 检查点与 WAL：pg_stat_checkpointer、pg_stat_wal

PostgreSQL 17 起，原先混合在 `pg_stat_bgwriter` 中的检查点统计被拆分到 `pg_stat_checkpointer`，`pg_stat_bgwriter` 只保留缓冲区清理和分配等少量列。这是版本差异，写监控 SQL 时必须注意。

```sql
SELECT num_timed, num_requested, num_done,
       buffers_written, write_time, sync_time
FROM pg_stat_checkpointer;
```

示例输出：

```text
 num_timed | num_requested | num_done | buffers_written | write_time | sync_time
-----------+---------------+----------+-----------------+------------+-----------
        24 |             2 |       25 |           16443 |    1430776 |       181
```

查看 WAL 生成量：

```sql
SELECT wal_records, wal_fpi, pg_size_pretty(wal_bytes::bigint) AS wal_bytes,
       pg_size_pretty(wal_fpi_bytes::bigint) AS wal_fpi_bytes,
       wal_buffers_full
FROM pg_stat_wal;
```

示例输出：

```text
 wal_records | wal_fpi | wal_bytes | wal_fpi_bytes | wal_buffers_full
-------------+---------+-----------+---------------+------------------
     4324131 |   42361 | 755 MB    | 216 MB        |            54705
```

说明：

- `num_timed` 是定时检查点，`num_requested` 是由 `max_wal_size`、`CHECKPOINT` 命令等触发的检查点；请求检查点频繁通常意味着 WAL 产生速度超过 `max_wal_size` 预期，或有人手动执行 `CHECKPOINT`。
- `buffers_written` 是检查点写出的缓冲区数量；`write_time` / `sync_time` 是检查点写入和同步时间（毫秒，受 `track_io_timing` 等设置影响）。
- `wal_fpi` / `wal_fpi_bytes` 是全页镜像（Full Page Image）数量与字节数；频繁的全页写可能与检查点间隔、更新模式、`wal_compression` 有关。
- `wal_buffers_full` 表示 WAL 缓冲区满导致写入磁盘的次数；持续偏高可以考虑适当增加 `wal_buffers`，但应结合写入吞吐和 I/O 观察。
- **注意**：PostgreSQL 19 的 `pg_stat_wal` 视图只包含上表这些列；不要照搬旧版本中可能存在的其他列名。版本间列差异以当前版本官方文档和 `\d pg_stat_wal` 为准。

### 20.6.5 I/O 统计：pg_stat_io

`pg_stat_io` 自 PostgreSQL 16 起提供，按后端类型、对象类型和上下文统计 I/O，是观察 `shared_buffers`、checkpointer、autovacuum、客户端后端 I/O 行为的重要视图：

```sql
SELECT backend_type, object, context,
       reads, writes, extends, fsyncs, evictions
FROM pg_stat_io
WHERE reads + writes + extends + fsyncs + evictions > 0
ORDER BY reads DESC, backend_type
LIMIT 10;
```

示例输出：

```text
    backend_type    |  object  | context | reads | writes | extends | fsyncs | evictions
--------------------+----------+---------+-------+--------+---------+--------+-----------
 client backend     | relation | normal  |  3472 |      0 |   57458 |      0 |      1647
 standalone backend | relation | normal  |   471 |   1049 |     615 |      0 |         0
 autovacuum worker  | relation | normal  |   177 |      0 |      32 |      0 |         0
 background worker  | relation | normal  |     0 |      0 |       1 |      0 |         0
```

列含义（常见列）：

- `backend_type`：`client backend`、`autovacuum worker`、`checkpointer`、`background writer`、`walwriter` 等。
- `object`：`relation`、`temp relation`、`wal` 等。
- `context`：`normal`、`init`、`vacuum`、`bulkread`、`bulkwrite` 等。
- `reads` / `writes` / `extends`：读、写、扩展关系文件的次数；对应还有字节数和耗时列。
- `fsyncs`：fsync 次数；`evictions`：从共享缓冲区驱逐的次数；`reuses`：重用次数。
- `stats_reset`：统计重置时间。

解读建议：

- 大量 `evictions` 可能说明 `shared_buffers` 相对工作集偏小，或存在大量全表扫描污染缓存；也可能是正常的大查询扫描。
- `checkpointer` / `background writer` 的写入和 fsync 行为应与 `pg_stat_checkpointer` 结合看；`client backend` 直接 `fsync` 多，可能意味着提交频繁或异步提交配置需要评估。
- 要看到时间列（`read_time`、`write_time` 等）需要启用 `track_io_timing`；否则时间列可能为 0 或不可用。
- 不要仅凭一次快照下结论：应在相同负载下采样一段时间，计算增量速率。

### 20.6.6 表级统计与自动清理

```sql
SELECT schemaname, relname, n_live_tup, n_dead_tup, n_mod_since_analyze,
       seq_scan, seq_tup_read, idx_scan, idx_tup_fetch,
       last_autovacuum, last_autoanalyze
FROM pg_stat_user_tables
WHERE schemaname = 'tune'
ORDER BY relname;
```

示例输出（`n_live_tup` 是估算值，可能因统计采集时机与真实行数略有差异）：

```text
 schemaname |    relname     | n_live_tup | n_dead_tup | n_mod_since_analyze | seq_scan | seq_tup_read | idx_scan | idx_tup_fetch | last_autovacuum | last_autoanalyze
------------+----------------+------------+------------+---------------------+----------+--------------+----------+---------------+-----------------+------------------
 tune       | tune_customers |       5000 |          0 |                5000 |        1 |            0 |   200000 |        200000 |                 |
 tune       | tune_jobs      |          3 |          0 |                   0 |        1 |            0 |        0 |             0 |                 |
 tune       | tune_orders    |     200000 |          0 |                   0 |        1 |            0 |        0 |             0 |                 |
```

- `n_dead_tup` 持续升高、`last_autovacuum` 很久没有更新，可能说明自动清理被长事务阻塞、参数过于保守或 worker 不足。
- `n_mod_since_analyze` 高表示统计信息可能过期；优化器依赖统计信息估算行数，过期统计会导致选错连接方式/扫描方式。
- `seq_scan` / `idx_scan` 用于发现异常访问模式：小表全表扫描很正常，大表高频全表扫描值得检查索引和查询条件。
- `last_autovacuum` / `last_autoanalyze` 为 NULL 表示当前统计周期内尚未发生过（或统计被重置）；不要直接等同于“从未清理”。

PostgreSQL 19 新增了 `pg_stat_autovacuum_scores`，直接展示自动清理对各表的优先级评分：

```sql
SELECT schemaname, relname,
       round(score::numeric, 6) AS score,
       round(vacuum_score::numeric, 6) AS vacuum_score,
       round(analyze_score::numeric, 6) AS analyze_score,
       do_vacuum, do_analyze, for_wraparound
FROM pg_stat_autovacuum_scores
WHERE schemaname = 'tune'
ORDER BY score DESC, relname;
```

示例输出（随数据修改和统计采集变化）：

```text
 schemaname |    relname     |  score   | vacuum_score | analyze_score | do_vacuum | do_analyze | for_wraparound
------------+----------------+----------+--------------+---------------+-----------+------------+----------------
 tune       | tune_customers | 9.090909 |     0.000000 |      9.090909 | t         | t          | f
 tune       | tune_orders    | 4.878049 |     0.000000 |      0.000000 | t         | f          | f
 tune       | tune_jobs      | 0.002998 |     0.000000 |      0.000000 | f         | f          | f
```

说明：

- `score` 是各分项评分的最大值，自动清理按评分排序处理；`do_vacuum` / `do_analyze` 表示当前是否达到触发条件；`for_wraparound` 表示是否因事务 ID 回卷风险需要清理。
- 该视图是**当前时刻按规则计算的结果**，不代表自动清理 worker 一定马上处理该表；它仍受 worker 数量、`autovacuum_naptime`、cost delay 等影响。
- 该视图自 PostgreSQL 19 起提供；在 PG 18 及更早版本中不存在，需要用 `pg_stat_user_tables` 与 `age(relfrozenxid)` 等手工判断。

### 20.6.7 扩展与日志监控

`pg_stat_statements` 是定位“哪些 SQL 最耗时/最常执行/产生最多临时文件”的核心扩展，但它需要：

1. 在 `postgresql.conf` 中配置 `shared_preload_libraries = 'pg_stat_statements'` 并重启；
2. 在目标数据库执行 `CREATE EXTENSION pg_stat_statements;`；
3. 查询 `pg_stat_statements` 视图，按 `total_exec_time`、`mean_exec_time`、`calls`、`rows`、`shared_blks_hit/read`、`temp_blks_read/written` 等排序；
4. 注意查询文本可能包含字面量，生产环境应限制访问权限，必要时使用 `pg_stat_statements.track`、`track_utility` 等参数控制采集范围。

查看扩展是否可用（本章验证环境未把它加入 `shared_preload_libraries`，因此只查询可用性，不查询视图）：

```sql
SELECT name, default_version, installed_version
FROM pg_available_extensions
WHERE name = 'pg_stat_statements';
```

示例输出：

```text
       name        | default_version | installed_version
-------------------+-----------------+-------------------
 pg_stat_statements | 1.13            | 
```

启用后的典型配置（需重启，属于 `postgresql.conf` 文本，不是普通 SQL）：

```text
shared_preload_libraries = 'pg_stat_statements'
pg_stat_statements.track = all
track_activity_query_size = 2048
```

典型查询（需在已启用扩展并重启后执行；本章验证环境未加载该扩展，因此以下仅作为参考 SQL）：

```text
SELECT queryid, calls, total_exec_time, mean_exec_time,
       rows, shared_blks_hit, shared_blks_read,
       temp_blks_read, temp_blks_written
FROM pg_stat_statements
ORDER BY total_exec_time DESC
LIMIT 20;
```

日志侧的关键参数：

- `log_min_duration_statement`：记录超过阈值的慢 SQL（例如 `500ms`）；设为 `0` 会记录所有语句，生产环境慎用。
- `log_lock_waits = on`：记录等待锁超过 `deadlock_timeout` 的会话。
- `log_temp_files`：记录落盘临时文件（设为 `0` 记录全部，或按 KB 阈值）。
- `log_checkpoints = on`：记录检查点摘要。
- `log_autovacuum_min_duration`：记录耗时较长的自动清理。
- `log_line_prefix`：在日志中加入时间戳、PID、用户、数据库、应用名，便于关联分析。
- `auto_explain`：可记录执行计划（需加载模块）；适合定位 ORM 生成的复杂 SQL，但要注意日志量。

---

## 20.7 锁、等待与阻塞诊断

### 20.7.1 锁的层次与常见等待事件

PostgreSQL 的锁大致分为：

- **表级锁**：`ACCESS SHARE`（普通 SELECT）、`ROW SHARE`（SELECT FOR UPDATE）、`ROW EXCLUSIVE`（INSERT/UPDATE/DELETE）、`SHARE UPDATE EXCLUSIVE`（VACUUM、CREATE INDEX CONCURRENTLY）、`SHARE`、`SHARE ROW EXCLUSIVE`、`EXCLUSIVE`、`ACCESS EXCLUSIVE`（ALTER TABLE、DROP TABLE、TRUNCATE 等）。大多数 DDL 需要 `ACCESS EXCLUSIVE`，会与几乎所有其他表锁冲突。
- **行级锁**：`UPDATE`/`DELETE`/`SELECT FOR UPDATE` 会在行上设置锁；行锁信息通常出现在 `pg_locks` 的 `transactionid`、`tuple` 等 locktype 中，而不是直接显示为行号。
- **页级、关系扩展、advisory lock、object lock 等**：例如 `pg_advisory_lock()` 使用 `advisory` 类型；`CREATE EXTENSION` 等使用 `object` 锁。
- **等待事件**：`pg_stat_activity.wait_event_type` 常见值包括 `Lock`、`LWLock`、`IO`、`Client`、`Activity`、`Timeout`、`BufferPin`、`IPC`、`Extension`。等待事件不是错误，而是当前正在等待的资源；`Lock` + `transactionid` 常见于行锁等待，`Lock` + `relation` 常见于表锁等待，`Timeout` + `PgSleep` 表示 `pg_sleep()`。

### 20.7.2 查看锁等待与阻塞链

查询当前被阻塞的会话：

```sql
SELECT pid, pg_blocking_pids(pid) AS blocked_by, state,
       wait_event_type, wait_event, application_name, left(query, 50) AS query
FROM pg_stat_activity
WHERE cardinality(pg_blocking_pids(pid)) > 0
ORDER BY pid;
```

`pg_blocking_pids(pid)` 返回阻塞该进程的 PID 数组；一个会话可能被多个会话阻塞。没有阻塞时返回空数组，`cardinality(...) > 0` 只保留被阻塞的会话。

查看锁明细：

```sql
SELECT l.pid, a.application_name, l.locktype, l.mode, l.granted,
       l.relation::regclass AS relation
FROM pg_locks l
LEFT JOIN pg_stat_activity a USING (pid)
WHERE l.pid <> pg_backend_pid()
ORDER BY l.granted, l.pid;
```

示例输出（无阻塞时可能为空；`granted = false` 表示正在等待锁）：

```text
 pid | application_name | locktype | mode | granted | relation
-----+------------------+----------+------+---------+----------
(0 rows)
```

常用超时参数：

```sql
SHOW lock_timeout;
SHOW statement_timeout;
SHOW idle_in_transaction_session_timeout;
```

示例输出：

```text
 lock_timeout
--------------
 0
(1 row)

 statement_timeout
-------------------
 0
(1 row)

 idle_in_transaction_session_timeout
-------------------------------------
 0
(1 row)
```

`0` 表示不限制。生产环境建议按应用类型设置合理上限：

- `lock_timeout`：等锁最多等待多久，超时后语句失败，避免无限排队；失败后应用应重试或报错。
- `statement_timeout`：单条语句最长执行时间，防止失控查询长期占用资源。
- `idle_in_transaction_session_timeout`：事务空闲超时，自动清理忘记提交/回滚的连接。
- `deadlock_timeout`：检测死锁前等待锁的时间（默认 `1s`）；不是用来“解决”死锁的，死锁由 PostgreSQL 自动检测并终止其中一个事务。
- 修改参数前确认作用域（会话级 `SET`、数据库级 `ALTER DATABASE ... SET`、角色级 `ALTER ROLE ... SET` 或全局 `postgresql.conf`）。

### 20.7.3 两会话锁等待实验

下面用两个后台 `psql` 会话复现“行锁等待”。为了让输出容易识别，给两个会话设置不同的 `application_name`：

```bash
export PGHOST=127.0.0.1
export PGPORT=5433
export PGUSER=root
export PGDATABASE=pgbook
export PGPASSWORD='你的密码'

# 重置实验行
psql -X -q -c "UPDATE tune.tune_jobs SET status = 'queued' WHERE job_id = 1;"

# 会话 A：更新 job_id=1，持锁 6 秒
PGAPPNAME=ch20_a psql -X -q -c \
  "BEGIN; UPDATE tune.tune_jobs SET status = 'running' WHERE job_id = 1; SELECT pg_sleep(6); COMMIT;" \
  > /tmp/ch20_a.out 2>&1 &
sleep 1

# 会话 B：更新同一行，会被会话 A 阻塞
PGAPPNAME=ch20_b psql -X -q -c \
  "BEGIN; UPDATE tune.tune_jobs SET status = 'done' WHERE job_id = 1; COMMIT;" \
  > /tmp/ch20_b.out 2>&1 &
sleep 1

# 第三个会话观察等待
psql -X -c "
SELECT pid, application_name, state, wait_event_type, wait_event,
       pg_blocking_pids(pid) AS blocked_by, left(query, 50) AS query
FROM pg_stat_activity
WHERE application_name IN ('ch20_a', 'ch20_b')
ORDER BY application_name;
"

wait
cat /tmp/ch20_a.out /tmp/ch20_b.out
```

示例输出（PID 是动态值）：

```text
  pid  | application_name | state  | wait_event_type | wait_event | blocked_by | query
-------+------------------+--------+-----------------+------------+------------+-------
 40338 | ch20_a           | active | Timeout         | PgSleep    | {}         | SELECT pg_sleep(6)
 40342 | ch20_b           | active | Lock            | transactionid | {40338} | UPDATE tune.tune_jobs ...
```

解读：

- 会话 A 在事务中更新了 `job_id=1`，持有该行的锁；它正在 `pg_sleep(6)`，所以等待事件是 `Timeout/PgSleep`。
- 会话 B 尝试更新同一行，被 A 的事务阻塞；它的 `wait_event_type = 'Lock'`、`wait_event = 'transactionid'`，`pg_blocking_pids()` 返回 `{A 的 pid}`。
- 事务 A 提交后，B 才能继续并提交；最终 `tune_jobs.status = 'done'`。
- 如果应用设置 `lock_timeout = '500ms'`，会话 B 会在 500ms 后收到类似 `ERROR: canceling statement due to lock timeout` 的错误，而不是无限等待。
- 如果两个事务以相反顺序更新多行，可能形成死锁；PostgreSQL 会检测并终止其中一个事务，应用需要捕获错误并重试。

### 20.7.4 PostgreSQL 19 的 pg_stat_lock

PostgreSQL 19 新增 `pg_stat_lock` 视图，按锁类型聚合等待统计，弥补了 `pg_locks` 只有当前快照、没有历史累计的不足：

```sql
SELECT locktype, waits, wait_time, fastpath_exceeded
FROM pg_stat_lock
ORDER BY locktype;
```

示例输出（`waits` / `wait_time` 会随实例活动变化）：

```text
     locktype     | waits | wait_time | fastpath_exceeded
------------------+-------+-----------+-------------------
 advisory         |     0 |         0 |                 0
 extend           |     0 |         0 |                 0
 relation         |     0 |         0 |              2192
 transactionid    |     6 | 13927.087 |                 0
 tuple            |     0 |         0 |                 0
 ...
```

说明：

- `waits` 是发生冲突等待、且等待时间超过 `deadlock_timeout` **并最终成功获得锁**的次数；`wait_time` 是这些等待的总耗时（毫秒）；`fastpath_exceeded` 是快速路径锁槽位不足、无法走 fast path 的次数（调大 `max_locks_per_transaction` 可减少）。
- 因此，这个视图只统计“等了一段时间但最终成功”的锁等待，不会记录等待时间很短或最终失败/超时的等待；它能帮助你判断“最近是否有大量锁等待”，但仍需结合 `pg_stat_activity` 找到具体阻塞者。
- 该视图自 PostgreSQL 19 起提供；在 PostgreSQL 18 及更早版本中不存在，可以使用 `pg_locks`、`log_lock_waits` 和日志聚合替代。
- 可以用 `SELECT pg_stat_reset_shared('lock');` 重置其统计（需要相应权限）。

> 阻塞诊断的顺序建议：先看 `pg_stat_activity` 的等待事件 → 用 `pg_blocking_pids()` 找阻塞者 → 查阻塞者的事务状态/是否 `idle in transaction` → 查 `pg_locks` 确认锁类型 → 必要时联系应用处理长事务，最后才考虑终止会话（`pg_terminate_backend`）或取消语句（`pg_cancel_backend`）。直接 kill 之前一定要确认不会破坏业务一致性。

---

## 20.8 EXPLAIN 与执行计划实战

### 20.8.1 EXPLAIN 的常用选项

| 选项 | 作用 | 注意 |
|---|---|---|
| `ANALYZE` | 实际执行语句并显示真实耗时、行数、循环次数 | 会真正执行 DML；对 UPDATE/DELETE/INSERT 要放在事务中并 `ROLLBACK` |
| `BUFFERS` | 显示共享缓冲区命中、读、脏页、写以及临时文件 I/O | 需要 `ANALYZE` 才有实际执行信息；常用于判断缓存命中与落盘 |
| `SETTINGS` | 显示影响计划的非默认设置 | 排查 `work_mem`、`enable_*`、`search_path` 等影响 |
| `WAL` | 显示语句产生的 WAL 记录/字节数 | 适合评估写入放大；对只读查询通常为 0 |
| `COSTS` / `COSTS OFF` | 显示/隐藏代价估算 | 只看结构时可以关闭 |
| `VERBOSE` | 显示更详细的输出列、表达式等 | 输出更长 |
| `FORMAT JSON` | 输出 JSON 格式计划 | 便于程序解析、做计划回归测试 |
| `TIMING` | 是否显示每个节点实际时间 | 默认开；只在看行数/Buffers 时可关闭以减少开销 |

执行计划中的基本术语：

- **cost**：优化器的估算代价，单位是“顺序读一个页面的代价”（不是毫秒）；`startup cost..total cost`。
- **rows**：优化器估算的返回行数；`actual rows` 是实际返回行数（注意 `loops`，总行数 ≈ `actual rows × loops`）。
- **width**：估算的平均行宽（字节）。
- **Buffers**：`shared hit` 表示命中共享缓冲区，`read` 表示从操作系统/磁盘读入，`dirtied`/`written` 表示脏页和写回；`temp read/written` 表示临时文件 I/O。
- **Workers Planned/Launched**：并行查询计划的工作进程数和实际启动数。
- **Sort Method**：`quicksort`、`top-N heapsort`、`external merge`；`external merge` 表示排序落盘。
- **Heap Fetches**：仅索引扫描需要回表读取堆页的次数；比例高说明可见性映射（visibility map）不够新，`VACUUM` 可能有帮助。

### 20.8.2 基线查询：为什么慢

业务问题：查询“客户 123 的已支付订单，按下单时间倒序取最近 10 笔”。先看基线计划：

```sql
EXPLAIN (ANALYZE, BUFFERS)
SELECT order_id, customer_id, status, amount, created_at
FROM tune.tune_orders
WHERE customer_id = 123 AND status = 'paid'
ORDER BY created_at DESC
LIMIT 10;
```

示例输出（执行时间会随缓存和机器变化）：

```text
 Limit  (cost=7252.92..7252.94 rows=10 width=32) (actual time=6.569..7.356 rows=10.00 loops=1)
   Buffers: shared hit=10001 dirtied=1 written=1
   ->  Sort  (cost=7252.92..7252.98 rows=24 width=32) (actual time=6.568..7.355 rows=10.00 loops=1)
         Sort Key: created_at DESC
         Sort Method: top-N heapsort  Memory: 25kB
         ->  Gather  (cost=1000.00..7252.40 rows=24 width=32) (actual time=0.224..7.348 rows=27.00 loops=1)
               Workers Planned: 2
               Workers Launched: 2
               ->  Parallel Seq Scan on tune_orders  (cost=0.00..6250.00 rows=10 width=32) (actual time=0.202..4.752 rows=9.00 loops=3)
                     Filter: ((customer_id = 123) AND (status = 'paid'::text))
                     Rows Removed by Filter: 66658
                     Buffers: shared hit=10001 dirtied=1 written=1
 Planning:
   Buffers: shared hit=24
 Planning Time: 0.057 ms
 Execution Time: 7.363 ms
```

诊断：

- 表上只有主键索引，查询条件 `customer_id = 123 AND status = 'paid'` 没有可用索引，优化器选择 **并行顺序扫描**（`Parallel Seq Scan`）。
- 200000 行数据被扫描，每个 worker 过滤掉约 66658 行，最终只返回 27 行（并行下每个 worker 9 行 × 3 loops），再排序取前 10。
- `Buffers: shared hit=10001` 说明扫描了约 10001 个共享缓冲区页；数据量增大后耗时线性增长。
- `Sort Method: top-N heapsort Memory: 25kB` 是较好的情况：由于 `LIMIT 10`，排序只需维护前 10 行；但扫描本身仍然是瓶颈。
- 优化器估算 `rows=24`，实际总共 27 行，估算还算接近；问题不是统计信息，而是缺少合适的索引。

### 20.8.3 设计复合索引并验证

针对这个查询，索引列顺序应遵循“等值条件在前，排序/范围列在后”：

```sql
CREATE INDEX tune_orders_customer_status_created_idx
ON tune.tune_orders (customer_id, status, created_at DESC);
ANALYZE tune.tune_orders;
```

再次执行同一查询：

```sql
EXPLAIN (ANALYZE, BUFFERS)
SELECT order_id, customer_id, status, amount, created_at
FROM tune.tune_orders
WHERE customer_id = 123 AND status = 'paid'
ORDER BY created_at DESC
LIMIT 10;
```

示例输出：

```text
 Limit  (cost=0.42..42.27 rows=10 width=32) (actual time=0.013..0.021 rows=10.00 loops=1)
   Buffers: shared hit=10 read=3
   ->  Index Scan using tune_orders_customer_status_created_idx on tune_orders
         (cost=0.42..100.87 rows=24 width=32) (actual time=0.013..0.020 rows=10.00 loops=1)
         Index Cond: ((customer_id = 123) AND (status = 'paid'::text))
         Index Searches: 1
         Buffers: shared hit=10 read=3
 Planning:
   Buffers: shared hit=25 read=1
 Planning Time: 0.071 ms
 Execution Time: 0.027 ms
```

效果：

- 执行时间从约 7.363ms 降到约 0.027ms（具体数值随环境变化，但量级差异明显）。
- 扫描缓冲区从 `shared hit=10001` 降到 `shared hit=10 read=3`。
- `Index Cond` 同时使用 `customer_id` 和 `status`；索引第三列 `created_at DESC` 让结果天然按时间倒序，`LIMIT 10` 只需读取前 10 条索引项，不需要额外排序。
- 如果索引写成 `(status, customer_id, created_at)`，也能用，但通常把区分度更高、更常用于等值过滤的列放在前面更通用；具体要结合所有查询模式权衡，避免为每个查询建一个索引。

### 20.8.4 低选择性列、仅索引扫描与跳过扫描

再看一个“只统计取消订单数量”的查询：

```sql
EXPLAIN (ANALYZE, BUFFERS)
SELECT count(*) FROM tune.tune_orders WHERE status = 'cancelled';
```

示例输出：

```text
 Aggregate  (cost=5504.17..5504.18 rows=1 width=8) (actual time=5.497..5.497 rows=1.00 loops=1)
   Buffers: shared hit=8 read=985
   ->  Index Only Scan using tune_orders_customer_status_created_idx on tune_orders
         (cost=0.42..5499.42 rows=1900 width=0) (actual time=0.019..5.449 rows=2000.00 loops=1)
         Index Cond: (status = 'cancelled'::text)
         Heap Fetches: 1
         Index Searches: 1
         Buffers: shared hit=8 read=985
 Planning:
   Buffers: shared hit=3
 Planning Time: 0.019 ms
 Execution Time: 5.505 ms
```

这个计划有两个值得注意的点：

1. **仅索引扫描（Index Only Scan）**：`count(*)` 不需要读取表的其他列，索引已经包含 `status`；`Heap Fetches: 1` 说明几乎不需要回表，可见性映射较新。若表刚大量更新且未 VACUUM，`Heap Fetches` 可能很高，性能会退化。
2. **跳过扫描（skip scan）**：索引前导列是 `customer_id`，查询条件只有 `status`，在 PostgreSQL 18 之前通常无法直接使用这个复合索引（需要单独的 `status` 索引，或者接受全表扫描）。PostgreSQL 18 起 B-tree 支持跳过扫描，能够利用复合索引中后续列；本章在 PostgreSQL 19 上验证了该行为，在 PostgreSQL 18 上也能复现类似计划。旧版本读者如果看到顺序扫描，属于正常现象，可考虑为低选择性列建立单独索引或部分索引。

> 注意：`status` 只有 4 个值，区分度很低。为 `status` 单独建 B-tree 索引未必能加速大范围查询，因为可能仍需访问大量行；部分索引（例如只索引 `status = 'pending'` 的未完成订单）往往更有效。索引不是越多越好，写入放大和维护成本都要计入。

### 20.8.5 连接查询：Hash Join 与并行聚合

```sql
EXPLAIN (ANALYZE, BUFFERS)
SELECT c.region, count(*), sum(o.amount)
FROM tune.tune_customers c
JOIN tune.tune_orders o ON o.customer_id = c.customer_id
WHERE c.region = '华东'
GROUP BY c.region;
```

示例输出：

```text
 Finalize GroupAggregate  (cost=1107.00..7242.85 rows=1 width=47) (actual time=9.147..9.976 rows=1.00 loops=1)
   Buffers: shared hit=5096
   ->  Gather  (cost=1107.00..7242.82 rows=2 width=47) (actual time=9.099..9.971 rows=3.00 loops=1)
         Workers Planned: 2
         Workers Launched: 2
         ->  Partial GroupAggregate  (cost=107.00..6242.62 rows=1 width=47) (actual time=7.273..7.274 rows=1.00 loops=3)
               ->  Hash Join  (cost=107.00..6159.27 rows=16667 width=13) (actual time=0.289..6.813 rows=13333.33 loops=3)
                     Hash Cond: (o.customer_id = c.customer_id)
                     ->  Parallel Seq Scan on tune_orders o
                     ->  Hash  (cost=94.50..94.50 rows=1000 width=11)
                           Buckets: 1024  Batches: 1  Memory Usage: 51kB
                           ->  Seq Scan on tune_customers c
                                 Filter: (region = '华东'::text)
                                 Rows Removed by Filter: 4000
```

解读：

- 小表 `tune_customers` 过滤出约 1000 行，放进 Hash 表；大表 `tune_orders` 并行顺序扫描后探测 Hash 表，属于典型的 **Hash Join**。当两张表都很大、有合适排序索引时，也可能选择 Merge Join；当外表很小且内表有索引时，可能选择 Nested Loop。
- 这里 `tune_customers` 只有 5000 行，过滤 1000 行，Hash 表仅 51kB；大表需要全量扫描 200000 行，因此整体耗时约 10ms。如果业务只需要某个地区的数据，而订单表按 `customer_id` 有索引，优化器也可能选择“先查客户 ID，再对订单做嵌套循环索引扫描”；具体选择取决于统计信息和代价估算。
- 聚合使用了并行 `Partial GroupAggregate` + `Finalize GroupAggregate`，`Gather` 汇总各 worker 的部分结果。并行查询不是越多越好：小查询启动 worker 的开销可能超过收益，`max_parallel_workers_per_gather`、`parallel_setup_cost`、`parallel_tuple_cost` 和表大小都会影响选择。
- 注意 `actual rows=13333.33 loops=3` 表示每个 worker 平均返回约 13333 行，总行数约 40000；读计划时要乘以 `loops`，不要只看单个 worker 的行数。

---

### 20.8.6 排序落盘与 work_mem

`work_mem` 控制**每个查询节点**（每个 Sort、Hash、Bitmap、窗口函数等）可用的内存上限，不是整个查询、更不是整个实例的总内存。一个查询如果有多个排序/哈希节点，每个节点都可能各自使用接近 `work_mem` 的内存；并行查询的每个 worker 也会各自使用一份。因此，把 `work_mem` 全局调得很大，在并发高时可能迅速耗尽内存甚至触发 OOM。

下面演示高 `OFFSET` 分页导致的排序落盘：

```sql
SET work_mem = '64kB';
EXPLAIN (ANALYZE, BUFFERS)
SELECT order_id, note
FROM tune.tune_orders
ORDER BY note
OFFSET 199990 LIMIT 10;
RESET work_mem;
```

示例输出（数值随环境变化）：

```text
 Limit  (cost=54881.04..54882.09 rows=10 width=165) (actual time=795.066..799.163 rows=10.00 loops=1)
   Buffers: shared hit=5080, temp read=14728 written=16008
   ->  Gather Merge  (cost=54881.04..72084.67 rows=166667 width=165) (actual time=795.048..799.153 rows=200000.00 loops=1)
         Workers Planned: 2
         Workers Launched: 2
         Buffers: shared hit=5080, temp read=14728 written=16008
         ->  Sort  (cost=53881.04..54089.37 rows=83333 width=165) (actual time=789.132..789.819 rows=66667.00 loops=3)
               Sort Key: note
               Sort Method: external merge  Disk: 9984kB
               Buffers: shared hit=5080, temp read=14728 written=16008
               Worker 0:  Sort Method: external merge  Disk: 9768kB
               Worker 1:  Sort Method: external merge  Disk: 9840kB
               ->  Parallel Seq Scan on tune_orders  (cost=0.00..2385.00 rows=83333 width=165) (actual time=0.022..59.238 rows=66667.00 loops=3)
 Planning:
   Buffers: shared hit=8
 Planning Time: 0.221 ms
 Execution Time: 801.304 ms
```

解读：

- 查询要按 `note` 排序后跳过前 199990 行，只取 10 行；优化器必须**先得到全部 200000 行的排序结果**，不能像 `LIMIT 10` 那样只维护前 10 行。`LIMIT + OFFSET` 在语义上等价于“先排序全部，再丢掉前面的行”，`OFFSET` 越大，代价越高。
- 由于 `work_mem = 64kB`，排序无法在内存完成，出现 `Sort Method: external merge Disk: 9984kB`，并产生临时文件 I/O：`temp read=14728 written=16008`。
- `Gather Merge` 表示各并行 worker 先排序，再由 Gather 合并有序结果；每个 worker 的排序都独立使用 `work_mem` 并各自落盘（Worker 0 9768kB、Worker 1 9840kB）。
- 执行时间约 801ms，而前面使用复合索引的“最近 10 笔订单”查询只需约 0.03ms。这不仅是 `work_mem` 的问题，更是分页写法的问题。
- 把 `work_mem` 调大可以消除落盘，但无法消除“排序全部 200000 行”的工作量；而且全局调大 `work_mem` 会放大并发内存风险。正确方向通常是：**用索引避免排序，或用 keyset 分页替代高 OFFSET**。

实践建议：

- 先用 `EXPLAIN (ANALYZE, BUFFERS)` 确认是否真的落盘（`external merge`、`Disk:`、`temp read/written`），再决定是否调整 `work_mem`。
- 对单个会话/报表任务，可用 `SET work_mem = '64MB';` 临时提高；对全局，保持保守值（例如 4MB–16MB 起步），结合并发量和内存监控逐步调整。
- `log_temp_files` 可记录超过阈值的临时文件，帮助发现频繁落盘的查询。
- 区分 `work_mem` 与 `maintenance_work_mem`：后者用于 `VACUUM`、`CREATE INDEX`、`ALTER TABLE` 等维护操作，不是查询排序内存。
- 排序落盘也可能是正常现象（大数据量报表、无法用索引排序的表达式）；不要为了消除所有落盘而盲目堆内存。

### 20.8.7 SETTINGS、WAL 与 JSON 格式计划

`EXPLAIN` 的 `SETTINGS` 会列出影响该计划的非默认设置，`WAL` 会显示语句产生的 WAL 记录/字节数。下面的查询同时使用这两个选项：

```sql
EXPLAIN (ANALYZE, BUFFERS, SETTINGS, WAL)
SELECT count(*) FROM tune.tune_orders WHERE status = 'pending';
```

示例输出：

```text
 Aggregate  (cost=5700.33..5700.34 rows=1 width=8) (actual time=5.026..5.027 rows=1.00 loops=1)
   Buffers: shared hit=990
   ->  Index Only Scan using tune_orders_customer_status_created_idx on tune_orders
         (cost=0.42..5695.33 rows=18000 width=0) (actual time=0.017..4.973 rows=18000.00 loops=1)
         Index Cond: (status = 'pending'::text)
         Heap Fetches: 3
         Index Searches: 1
         Buffers: shared hit=990
 Settings: search_path = 'shop, public'
 Planning:
   Buffers: shared hit=2
 Planning Time: 0.040 ms
 Execution Time: 5.037 ms
```

说明：

- 只读查询的 `WAL` 选项通常没有 WAL 记录；对 `INSERT/UPDATE/DELETE`、`CREATE INDEX` 等写操作，`WAL` 能帮助你判断写入放大。
- `Settings: search_path = 'shop, public'` 提示计划受当前 `search_path` 影响。排查“为什么生产计划和测试不一样”时，`SETTINGS` 非常有用，尤其涉及 `work_mem`、`enable_seqscan`、`enable_indexscan`、`random_page_cost`、`search_path`、`TimeZone` 等。
- `Heap Fetches: 3` 说明仅索引扫描只回表 3 次；如果这个值接近扫描行数，通常需要检查表是否刚批量更新、`VACUUM` 是否落后、可见性映射是否失效。
- 这里 `status = 'pending'` 能使用 `(customer_id, status, created_at)` 复合索引做仅索引扫描，同样依赖 PostgreSQL 18+ 的 B-tree skip scan；旧版本上可能需要单独索引或接受全表扫描。

如果需要程序化解析计划（例如做计划回归测试、监控计划变化），可使用 JSON 格式：

```sql
EXPLAIN (FORMAT JSON, COSTS OFF)
SELECT count(*) FROM tune.tune_orders WHERE customer_id = 123;
```

输出类似（省略部分字段）：

```text
[
  {
    "Plan": {
      "Node Type": "Aggregate",
      "Strategy": "Plain",
      "Parallel Aware": false,
      "Async Capable": false,
      "Plan Rows": 1,
      "Plans": [
        {
          "Node Type": "Index Only Scan",
          "Index Name": "tune_orders_customer_status_created_idx",
          "Relation Name": "tune_orders",
          "Index Cond": "(customer_id = 123)"
        }
      ]
    }
  }
]
```

注意：

- `FORMAT JSON` 不一定要加 `ANALYZE`；只做结构检查时，`EXPLAIN (FORMAT JSON, COSTS OFF)` 不执行查询，更适合频繁检查。
- 一旦加 `ANALYZE`，`FORMAT JSON` 也会真正执行语句；对 DML 仍需放在事务中并回滚。
- JSON 字段随版本可能增加或变化；不要把整个 JSON 字符串做脆弱比较，应该提取关键节点类型、索引名、估算/实际行数、Buffers 等字段做断言。
- 计划可能因统计信息、参数、数据分布、并行度、缓存状态而变化；做回归测试时应固定环境、参数和数据，并对执行时间设置合理容差。

### 20.8.8 统计信息与扩展统计

优化器的行数估算依赖统计信息。表级估算在 `pg_class`（`reltuples`、`relpages`），列级统计在 `pg_stats`，扩展统计在 `pg_statistic_ext` / `pg_statistic_ext_data`。

查看关键列的统计信息：

```sql
SELECT attname, null_frac, n_distinct, most_common_vals, most_common_freqs
FROM pg_stats
WHERE schemaname = 'tune' AND tablename = 'tune_orders'
  AND attname IN ('status', 'customer_id')
ORDER BY attname;
```

示例输出（数组内容较长时会被截断，具体以实际查询为准）：

```text
    attname    | null_frac | n_distinct | most_common_vals | most_common_freqs
---------------+-----------+------------+------------------+-------------------
 customer_id   |         0 |       4998 |                  |
 status        |         0 |          4 | {paid,shipped,pending,cancelled} | {0.6064,0.2961,0.0880,0.0095}
```

解读：

- `customer_id` 的 `n_distinct = 4998`（接近 5000，负值表示比例；这里为正值表示不同值个数估算），说明区分度高，适合作为等值过滤和索引前导列。
- `status` 只有 4 个不同值，`most_common_vals` / `most_common_freqs` 给出常见值及频率；`paid` 约占 60.6%，`cancelled` 只有约 0.95%。优化器知道 `status = 'cancelled'` 返回行数少，可能选择索引；而 `status = 'paid'` 返回行数多，可能选择顺序扫描。这也解释了为什么“低选择性列单独建索引”不一定有效。
- `n_distinct` 是估算值，可能因采样、数据变化和 `ANALYZE` 时机变化；`most_common_vals` 可能为 NULL（例如所有值都不同或采样未覆盖）。
- `null_frac` 表示 NULL 比例；如果查询条件对 NULL 敏感（`IS NULL`、`NOT IN`、外连接），要结合业务语义判断。

当列之间存在相关性时，单列统计可能低估/高估组合条件的选择率。扩展统计可以记录多列依赖和组合不同值数量：

```sql
CREATE STATISTICS tune_orders_customer_status (dependencies, ndistinct)
ON customer_id, status FROM tune.tune_orders;
ANALYZE tune.tune_orders;
```

查看扩展统计内容：

```sql
SELECT s.stxname, s.stxkind, d.stxddependencies, d.stxdndistinct
FROM pg_statistic_ext s
JOIN pg_statistic_ext_data d ON d.stxoid = s.oid
WHERE s.stxname = 'tune_orders_customer_status';
```

示例输出：

```text
           stxname            | stxkind |                   stxddependencies                    |              stxdndistinct
------------------------------+---------+------------------------------------------------------+-------------------------------------
 tune_orders_customer_status | {d,f}   | [{"attributes": [2], "dependency": 3, "degree": 0.172467}] | [{"attributes": [2, 3], "ndistinct": 9309}]
```

说明：

- `stxkind` 中 `d` 表示 `dependencies`（函数依赖），`f` 表示 `ndistinct`（组合不同值数量）；本例同时创建了两种。
- `stxddependencies` 记录了 `status` 对 `customer_id` 的依赖程度；`stxdndistinct` 记录了 `(customer_id, status)` 组合的估算不同值数量（约 9309，而不是简单地把两个单列 n_distinct 相乘）。
- 扩展统计需要 `ANALYZE` 后才会生成数据；创建后应验证计划是否改善，而不是创建了就一定有效。
- 扩展统计也有维护成本；不要对所有列组合盲目创建，优先针对“多列等值/过滤条件经常一起出现且优化器估算明显偏差”的场景。
- 查询扩展统计时，PG 版本差异要注意：`pg_statistic_ext` 存定义与 `stxkind`，统计值在 `pg_statistic_ext_data`（`stxddependencies`、`stxdndistinct`、`stxdmcv` 等列）；不要假设 `pg_statistic_ext` 本身有这些值列。

用完清理实验对象：

```sql
DROP STATISTICS IF EXISTS tune.tune_orders_customer_status;
```

其他统计维护建议：

- 大批量导入/更新后及时 `ANALYZE` 相关表；自动清理的 autoanalyze 会触发，但可能滞后，批量作业结束后显式 `ANALYZE` 更稳妥。
- 对倾斜严重或查询条件复杂的列，可提高目标表的 `default_statistics_target` 或用 `ALTER TABLE ... ALTER COLUMN ... SET STATISTICS` 单独调整列统计目标（更细的采样，代价是 `ANALYZE` 更慢、统计表更大）。
- 不要依赖 `pg_stat_user_tables.n_mod_since_analyze` 作为唯一依据；它也是估算/延迟更新。
- 统计信息过期时，计划可能突然从 Index Scan 变成 Seq Scan（或反过来）；监控计划变化并结合 `EXPLAIN` 分析。

### 20.8.9 对 DML 使用 EXPLAIN

`EXPLAIN (ANALYZE, BUFFERS)` 也可以用于 `INSERT`、`UPDATE`、`DELETE`、`MERGE`，但 `ANALYZE` 会真正修改数据。**务必放在事务中并回滚**，或者只在可丢弃的测试库/测试数据上执行：

```sql
BEGIN;
EXPLAIN (ANALYZE, BUFFERS)
UPDATE tune.tune_orders SET status = 'pending' WHERE order_id = 1;
ROLLBACK;
```

示例输出：

```text
 Update on tune_orders  (cost=0.42..8.44 rows=1 width=20) (actual time=0.148..0.150 rows=1.00 loops=1)
   Buffers: shared hit=20 dirtied=1
   ->  Index Scan using tune_orders_pkey on tune_orders  (cost=0.42..8.44 rows=1 width=20) (actual time=0.011..0.012 rows=1.00 loops=1)
         Index Cond: (order_id = 1)
         Buffers: shared hit=4
 Planning:
   Buffers: shared hit=4
 Planning Time: 0.077 ms
 Execution Time: 0.228 ms
```

解读：

- `UPDATE` 计划包含修改目标表（`Update on tune_orders`）和定位行的子计划（`Index Scan using tune_orders_pkey`）；`Index Cond: (order_id = 1)` 表示按主键定位，代价很低。
- `Buffers: shared hit=20 dirtied=1` 包含读取和修改的缓冲区；`dirtied` 表示产生脏页，后续由 checkpoint/bgwriter 写回。
- 回滚后数据恢复原状；`EXPLAIN` 的估算行数（`rows=1`）与实际行数（`rows=1`）一致。
- 对批量 `UPDATE`/`DELETE`，计划可能显示 Seq Scan、Index Scan、Bitmap Heap Scan 等；如果更新列上有索引，还要考虑索引维护成本。`EXPLAIN (ANALYZE, BUFFERS, WAL)` 可进一步观察 WAL 生成。
- `EXPLAIN ANALYZE` 会实际执行触发器、约束检查、外键级联等；在测试环境也要注意是否影响业务数据或产生外部副作用。
- 生产环境做“计划诊断”时，优先用不带 `ANALYZE` 的 `EXPLAIN`，或在只读副本/事务回滚中执行；不要在生产高峰直接跑大表的 `EXPLAIN ANALYZE DELETE`。

### 20.8.10 索引使用情况与维护

索引不是“建完就结束”。需要观察哪些索引被使用、哪些从未使用、索引有多大、是否有膨胀，以及维护操作的影响。

```sql
SELECT indexrelname, idx_scan, idx_tup_read, idx_tup_fetch,
       pg_size_pretty(pg_relation_size(indexrelid)) AS size
FROM pg_stat_user_indexes
WHERE schemaname = 'tune'
ORDER BY pg_relation_size(indexrelid) DESC;
```

示例输出：

```text
             indexrelname             | idx_scan | idx_tup_read | idx_tup_fetch |  size
--------------------------------------+----------+--------------+---------------+---------
 tune_orders_customer_status_created_idx |        4 |          200 |             0 | 7960 kB
 tune_orders_pkey                     |        2 |            2 |             2 | 4408 kB
 tune_customers_pkey                  |        0 |            0 |             0 | 128 kB
```

解读：

- `idx_scan` 是索引被用于扫描的次数（统计值自上次重置以来累计）；`idx_tup_read` 是从索引读取的元组数；`idx_tup_fetch` 是回表读取的堆元组数。仅索引扫描可能让 `idx_tup_fetch` 很低甚至为 0。
- 复合索引大小约 7960kB，主键索引约 4408kB；索引越大，缓存占用和写放大越高。评估新索引时要把大小和维护成本算进去。
- `idx_scan = 0` 不一定是“没用”：可能统计刚重置、查询尚未执行、索引用于约束（唯一/主键/外键），或者只在小表上从未被选择。要结合 `pg_stat_reset()` 之后的一段完整业务周期再判断，不要仅凭一次快照删除索引。
- 主键/唯一约束索引不能随意删除；删除普通索引前检查是否有唯一约束、外键依赖、查询提示/ORM 依赖，并先在测试环境验证。
- `pg_stat_user_indexes` 不直接显示“索引是否重复/冗余”；需要结合索引定义（`pg_indexes`、`pg_get_indexdef`）和查询模式人工判断。例如 `(customer_id)` 和 `(customer_id, status)` 可能部分重叠，但前者可能被后者替代（取决于查询与统计）。
- 维护操作：`REINDEX INDEX CONCURRENTLY`（减少阻塞，PG12+）、`REINDEX TABLE CONCURRENTLY`、`CREATE INDEX CONCURRENTLY`、`DROP INDEX CONCURRENTLY`；PG19 新增 `REPACK` 与 `pg_stat_progress_repack`，用于在线重组表/索引、减少膨胀，但会消耗 I/O 和锁资源，需要评估维护窗口。`pg_stat_progress_create_index`（PG12+）可用于观察并发建索引进度。
- 不要频繁 `REINDEX` 所有索引；先通过 `pgstattuple`、`pgstatindex` 或索引大小增长、性能退化确认膨胀，再针对性重建。`pgstattuple` 扩展在验证环境已安装，可按需 `CREATE EXTENSION pgstattuple`（生产环境先评估权限和扩展管理策略）。
- 索引设计要服务于查询模式：复合索引列顺序、部分索引（`WHERE status = 'pending'`）、表达式索引、覆盖索引（`INCLUDE`）都有适用场景；索引越多，INSERT/UPDATE/DELETE 维护成本越高，优化器选择也越复杂。

### 20.8.11 分页改写：从 OFFSET 到 keyset

回到前面的高 OFFSET 问题。业务上“下一页”通常不需要“跳过前 N 行”，而是“从上一页最后一条记录之后继续”。这就是 **keyset pagination（游标分页/键集分页）**：

```sql
EXPLAIN (ANALYZE, BUFFERS)
SELECT order_id, customer_id, created_at
FROM tune.tune_orders
WHERE customer_id = 123 AND status = 'paid'
  AND created_at < timestamptz '2026-06-01 00:00:00+08'
ORDER BY created_at DESC
LIMIT 10;
```

示例输出：

```text
 Limit  (cost=0.42..42.11 rows=10 width=24) (actual time=0.012..0.024 rows=10.00 loops=1)
   Buffers: shared hit=13
   ->  Index Scan using tune_orders_customer_status_created_idx on tune_orders
         (cost=0.42..99.94 rows=23 width=24) (actual time=0.012..0.023 rows=10.00 loops=1)
         Index Cond: ((customer_id = 123) AND (status = 'paid'::text) AND (created_at < '2026-06-01 00:00:00+08'::timestamp with time zone))
         Index Searches: 1
         Buffers: shared hit=13
 Planning:
   Buffers: shared hit=25
 Planning Time: 0.085 ms
 Execution Time: 0.033 ms
```

对比：

| 写法 | 工作方式 | 典型问题 |
|---|---|---|
| `OFFSET 199990 LIMIT 10` | 扫描/排序前 200000 行后丢弃 | 越翻越慢，可能排序落盘 |
| `WHERE created_at < 上一页最后时间 ORDER BY created_at DESC LIMIT 10` | 利用索引直接定位到游标位置 | 需要稳定排序键；并发写入时可能有边界问题 |

使用 keyset 分页的注意事项：

- **排序键必须唯一且稳定**：如果 `created_at` 有重复值，应增加唯一列作为次级排序键（例如 `ORDER BY created_at DESC, order_id DESC`，游标条件同时带上两列），否则可能漏行或重复行。上面的示例为了简化只用了 `created_at`，生产代码应根据业务添加 tie-breaker。
- **游标条件要匹配索引列顺序**：本例索引 `(customer_id, status, created_at DESC)` 正好支持等值条件 + 范围/排序；如果排序表达式与索引不一致，仍可能排序。
- **并发写入**：新数据插入到当前页之前可能导致后续页偏移，但 keyset 通常比 OFFSET 更稳定；是否“看到最新插入”取决于业务需求，必要时结合快照或时间边界。
- **不能随意跳页**：keyset 适合“下一页/上一页/无限滚动”，不适合“跳到第 1000 页”；后者若必须支持，可考虑预计算页码、搜索条件限制或产品层面接受较慢。
- **NULL 与排序**：`ORDER BY ... NULLS FIRST/LAST` 与索引默认排序可能不一致；设计索引和游标条件时要显式处理 NULL 语义。
- 如果业务必须使用 OFFSET，尽量限制最大页数，并确保有覆盖排序的索引，避免高 OFFSET 触发全量排序。

---

## 20.9 配置调优基础

### 20.9.1 配置的来源与优先级

PostgreSQL 参数可以在多个层次设置，常见优先级从高到低大致为：

1. 会话级 `SET`（包括 `SET LOCAL`，只影响当前事务）；
2. 角色级 `ALTER ROLE ... SET`；
3. 数据库级 `ALTER DATABASE ... SET`；
4. 实例级 `postgresql.conf`、`postgresql.auto.conf`（`ALTER SYSTEM` 写入）、命令行 `-c` 参数；
5. 编译默认值/内置默认值。

并非所有参数都能在会话级修改；有些需要重启，有些只需 reload。`pg_settings` 视图的 `context` 列说明参数作用域（`internal`、`postmaster`、`sighup`、`superuser`、`user` 等），`source` 表示当前值来源，`pending_restart` 表示是否等待重启生效。

查看关键参数：

```sql
SELECT name, setting, unit, source, boot_val, reset_val
FROM pg_settings
WHERE name IN ('shared_buffers', 'effective_cache_size', 'work_mem',
               'maintenance_work_mem', 'max_wal_size', 'checkpoint_timeout',
               'random_page_cost', 'effective_io_concurrency', 'max_connections',
               'autovacuum')
ORDER BY name;
```

示例输出（具体值因环境而异）：

```text
          name          | setting | unit | source | boot_val | reset_val
------------------------+---------+------+--------+----------+-----------
 autovacuum             | on      |      |       | on       | on
 checkpoint_timeout     | 300     | s    |        | 300      | 300
 effective_cache_size   | 524288  | 8kB  |        | 524288   | 524288
 effective_io_concurrency | 16    |      |        | 16       | 16
 maintenance_work_mem   | 65536   | kB   |        | 65536    | 65536
 max_connections        | 100     |      |        | 100      | 100
 max_wal_size           | 1024    | MB   |        | 1024     | 1024
 random_page_cost       | 4       |      |        | 4        | 4
 shared_buffers         | 16384   | 8kB  |        | 16384    | 16384
 work_mem               | 4096    | kB   |        | 4096     | 4096
```

查看自动清理参数：

```sql
SELECT name, setting, unit
FROM pg_settings
WHERE name IN ('autovacuum', 'autovacuum_naptime', 'autovacuum_max_workers',
               'autovacuum_vacuum_scale_factor', 'autovacuum_analyze_scale_factor',
               'autovacuum_vacuum_cost_limit', 'autovacuum_vacuum_cost_delay',
               'autovacuum_freeze_max_age')
ORDER BY name;
```

示例输出（默认值/环境值）：

```text
                name                 | setting  | unit
-------------------------------------+----------+------
 autovacuum                          | on       |
 autovacuum_analyze_scale_factor     | 0.1      |
 autovacuum_freeze_max_age           | 200000000 |
 autovacuum_max_workers              | 3        |
 autovacuum_naptime                  | 60       | s
 autovacuum_vacuum_cost_delay        | 2        | ms
 autovacuum_vacuum_cost_limit        | 200      |
 autovacuum_vacuum_scale_factor      | 0.2      |
```

### 20.9.2 内存相关参数

- **`shared_buffers`**：PostgreSQL 共享缓冲区大小，默认通常为 128MB（`16384 × 8kB`）。经验上可从物理内存的 25% 左右起步，但不是越大越好；它需要与操作系统页缓存配合，且过大会增加 checkpoint 写回压力。修改后需要重启。
- **`effective_cache_size`**：优化器对“操作系统 + 共享缓冲区可缓存数据量”的估算，不是实际分配内存；影响索引扫描与顺序扫描的代价选择。通常可设为物理内存的 50%–75%，但应结合同机其他服务评估。
- **`work_mem`**：每个排序/哈希节点可用内存，默认 4MB；并发高时不要盲目全局调大。可针对报表会话或特定角色设置，结合 `log_temp_files` 和 `EXPLAIN` 验证。
- **`maintenance_work_mem`**：`VACUUM`、`CREATE INDEX`、`ALTER TABLE` 等维护操作可用内存，默认 64MB；对大型数据库可适当提高，但并发维护操作会各自占用。
- **`huge_pages`**：在支持的系统上可减少页表开销，通常 `try`；配置前确认操作系统 huge pages 预留和内存锁定限制。
- **`temp_buffers`**：每个会话的临时表缓冲区；一般保持默认，除非大量使用临时表。
- **`autovacuum_work_mem`**：自动清理 worker 的内存上限；不设置时沿用 `maintenance_work_mem`，高并发 autovacuum 时需注意总内存。

### 20.9.3 WAL、检查点与持久性

- **`wal_level`**：`replica` 是支持归档、流复制和 PITR 的常用级别；`minimal` 不能用于需要 WAL 归档/复制的场景，也会影响增量备份（`summarize_wal` 要求非 minimal）。
- **`max_wal_size` / `min_wal_size`**：控制 WAL 文件回收/检查点触发的重要参数；`max_wal_size` 过小会导致检查点频繁，过大则增加恢复时间和磁盘占用。应结合写入速率、检查点统计和磁盘空间调整。
- **`checkpoint_timeout` / `checkpoint_completion_target`**：控制检查点间隔和写入平滑度；目标是避免检查点 I/O 尖峰，而不是单纯减少检查点次数。
- **`wal_compression`**：可压缩全页镜像（WAL FPI），减少 WAL 体积，代价是 CPU；支持 `pglz`、`lz4`、`zstd` 等（取决于编译选项和版本，使用前查官方文档）。
- **`synchronous_commit`**：控制提交时 WAL 刷盘等待级别；`on` 提供强持久性，`off` 可降低延迟但可能丢失最近事务；`local`、`remote_write`、`remote_apply` 等用于复制场景。不要把降低持久性当作“性能调优”默认选项，必须由业务确认可接受的数据丢失风险。
- **`full_page_writes`**：通常保持 `on`；关闭只在文件系统能保证崩溃一致性的特殊场景考虑，风险很高。
- **`summarize_wal`**（PG17+）：增量备份所需；默认 `off`。启用后 WAL 摘要进程会生成摘要，支持 `pg_basebackup --incremental` 和 `pg_combinebackup`；在 `wal_level=minimal` 时不能启用。
- **`archive_mode` / `archive_command` / `archive_library`**：PITR 和 WAL 归档的基础；必须监控 `pg_stat_archiver`，确保归档失败会告警，避免 `pg_wal` 堆积。

### 20.9.4 连接、并行与优化器

- **`max_connections`**：每个连接是独立进程，连接数过高会消耗内存和调度资源；现代应用通常应使用连接池（PgBouncer、应用侧连接池），而不是把 `max_connections` 调得很大。调整时要同步评估 `shared_buffers`、`work_mem` 和内存上限。
- **`max_parallel_workers` / `max_parallel_workers_per_gather` / `max_parallel_maintenance_workers`**：控制并行查询和维护并行度；并行不是越多越好，小查询或高并发下可能适得其反。结合 CPU 核数、并发量和 `EXPLAIN` 中的 `Workers Launched` 评估。
- **`random_page_cost`**：SSD 上随机读代价通常低于机械盘，常见起点为 1.1–1.5，但应以实际存储和基准测试为准；该参数显著影响索引扫描 vs 顺序扫描的选择。
- **`effective_io_concurrency`**：可同时发起的 I/O 请求数估算，SSD 通常高于机械盘；影响位图堆扫描等代价估算。
- **`default_statistics_target`**：默认 100；提高可改善大表/倾斜列的统计质量，但增加 `ANALYZE` 时间和统计信息体积。可针对关键列单独设置。
- **`enable_*` 参数**：`enable_seqscan`、`enable_indexscan`、`enable_bitmapscan`、`enable_hashjoin`、`enable_mergejoin`、`enable_nestloop` 等主要用于诊断和测试；**不要在生产环境长期关闭某种连接/扫描方式**，除非有充分证据并理解全局影响。它们不是“禁用”而是“增加代价”，通常仍可能被选中。
- **`jit`**：对短查询可能增加编译开销；是否开启应结合查询时长分布测试，不要默认认为 JIT 一定更快。
- **`track_io_timing`**：启用后可统计 I/O 时间，便于定位 I/O 瓶颈；会有少量计时开销，生产环境可评估后开启。

### 20.9.5 自动清理与回卷

- `autovacuum = on` 是默认值，生产环境不应关闭；关闭会导致死元组堆积、表膨胀、统计信息过期，最终可能触发事务 ID 回卷保护。
- 关键参数：`autovacuum_max_workers`、`autovacuum_naptime`、`autovacuum_vacuum_scale_factor`、`autovacuum_analyze_scale_factor`、`autovacuum_vacuum_cost_limit`、`autovacuum_vacuum_cost_delay`、`autovacuum_freeze_max_age`。
- 大表上默认的百分比阈值（20%）可能导致 autovacuum 触发过晚；可按表设置 `autovacuum_vacuum_scale_factor = 0.01` 或 `autovacuum_vacuum_threshold`，但不要对全库盲目统一。
- 监控 `pg_stat_user_tables` 的 `n_dead_tup`、`last_autovacuum`，以及 PostgreSQL 19 的 `pg_stat_autovacuum_scores`；同时监控 `age(relfrozenxid)` 和 `mxid_age`，避免接近回卷上限。
- 长事务、`idle in transaction`、未完成的复制槽（`pg_replication_slots.xmin` / `catalog_xmin`）会阻止 VACUUM 清理，必须先解决阻塞源。
- 表膨胀严重时，`VACUUM` 不能回收磁盘空间给操作系统；可考虑 `VACUUM FULL`（阻塞强、需额外空间）或 PG19 的 `REPACK`（在线重组，需评估 I/O 与锁），并优先在测试环境验证时间和空间需求。

### 20.9.6 调优方法与操作系统

调优应遵循“测量—假设—验证—回归”的闭环：

1. 明确业务指标（P95/P99 延迟、吞吐、错误率、恢复时间 RTO/RPO），而不是只看某个参数；
2. 用 `pg_stat_statements`、`pg_stat_activity`、`pg_stat_database`、日志和 `EXPLAIN` 找到主要瓶颈；
3. 一次只改一个变量，记录变更前后指标和计划；
4. 在压测/预发环境验证，再灰度到生产；
5. 关注回归：索引增加写入成本、`work_mem` 增加内存风险、并行度增加 CPU 竞争；
6. 把配置变更纳入版本管理，记录原因和回滚方案。

操作系统层面同样重要：

- 文件系统与挂载选项（`noatime` 等）、磁盘队列/IOPS、网络延迟；
- 内存是否足够，是否发生 swap；`vm.swappiness`、`vm.overcommit_memory` 等需结合发行版和 PostgreSQL 文档评估；
- CPU 核数与并行度匹配；NUMA 环境下注意内存局部性；
- `ulimit`（打开文件数、锁内存、进程数）和 systemd 限制；
- 时间同步（NTP/chrony），日志和监控时间戳一致；
- 备份存储容量、WAL 归档磁盘空间、`pg_wal` 使用率告警。

> 版本提示：`pg_stat_io` 自 PG16 起提供；`pg_stat_checkpointer` 自 PG17 起提供；`summarize_wal`、增量基础备份和 `pg_combinebackup` 自 PG17 起提供；`pg_stat_lock`、`pg_stat_autovacuum_scores`、`pg_stat_progress_repack` 和 `REPACK` 自 PG19 起提供。监控 SQL 和运维脚本升级大版本时，应先核对视图列和参数名，避免照搬旧版本。

---

## 20.10 综合实战：一次完整的性能优化闭环

### 20.10.1 场景与基线

假设电商系统收到告警：“订单详情页的‘最近订单’接口变慢，P95 从 20ms 上升到 500ms；同时夜间报表任务偶发超时”。按本书前面搭建的 `tune` 数据：

- 最近订单查询：`WHERE customer_id = ? AND status = 'paid' ORDER BY created_at DESC LIMIT 10`；
- 后台分页导出：按 `note` 排序，`OFFSET` 翻到很深的页；
- 数据库整体：写入量中等，监控显示 `temp_files` 和 `temp_bytes` 增长。

### 20.10.2 排查步骤

```mermaid
flowchart TB
    A["收到慢查询/告警"] --> B["确认影响范围<br/>pg_stat_activity / 日志 / 监控"]
    B --> C["找 Top SQL<br/>pg_stat_statements / 慢日志"]
    C --> D["复现并看执行计划<br/>EXPLAIN (ANALYZE, BUFFERS, SETTINGS)"]
    D --> E{"瓶颈类型"}
    E -->|"扫描行数多 / 缺索引"| F["设计复合/部分/覆盖索引"]
    E -->|"排序落盘 / 高 OFFSET"| G["work_mem 评估 + keyset 改写"]
    E -->|"统计信息偏差"| H["ANALYZE / 扩展统计 / 统计目标"]
    E -->|"锁等待 / 长事务"| I["pg_blocking_pids / 超时 / 应用事务改造"]
    E -->|"配置不合理"| J["内存 / WAL / 并行 / autovacuum"]
    F --> K["验证计划与耗时"]
    G --> K
    H --> K
    I --> K
    J --> K
    K --> L["回归测试 + 灰度 + 监控"]
    L --> M["记录变更与复盘"]
```

1. **确认是否真的是数据库慢**：看 `pg_stat_activity` 是否有 `Lock`、`IO` 等待，是否大量 `idle in transaction`；看 `pg_stat_database` 的 `temp_files`、`deadlocks`、`xact_rollback`。
2. **定位 Top SQL**：如果启用了 `pg_stat_statements`，按 `total_exec_time` / `mean_exec_time` 排序；没有启用时，用 `log_min_duration_statement` 采集慢日志，注意保护敏感字面量。
3. **复现查询并看计划**：在测试环境用相同数据分布执行 `EXPLAIN (ANALYZE, BUFFERS, SETTINGS, WAL)`，记录执行时间、扫描行数、Buffers、排序落盘、并行 worker。
4. **区分“扫描慢”还是“排序慢”**：最近订单查询基线显示 `Parallel Seq Scan` + 10001 Buffers，是扫描慢；高 OFFSET 查询显示 `external merge Disk 9984kB`，是排序/分页写法问题；两者需要不同解法。

### 20.10.3 优化措施与效果

| 问题 | 措施 | 验证结果 |
|---|---|---|
| 最近订单查询全表扫描 | 建复合索引 `(customer_id, status, created_at DESC)` | 执行时间约 7.363ms → 0.027ms；Buffers 10001 → 13 |
| 低选择性 `status` 统计 | 利用 skip scan / 仅索引扫描；评估部分索引 | `count(*) WHERE status='cancelled'` 走 Index Only Scan，Heap Fetches=1 |
| 高 OFFSET 导出慢 | 改为 keyset 分页（`created_at < 游标`） | 约 801ms → 0.033ms，Buffers 仅 13 |
| 排序落盘告警 | 定位高 OFFSET；评估 `work_mem` 仅作辅助 | 消除全量排序后不再落盘 |
| 统计信息不足 | 对相关列 `ANALYZE`；按需创建扩展统计 | 优化器估算更准确 |
| 监控盲区 | 增加 `pg_stat_database`、`pg_stat_io`、`pg_stat_checkpointer`、`pg_stat_activity` 告警 | 提前发现临时文件、锁等待、归档失败 |

注意事项：

- 建索引后要观察写入性能和索引大小；如果 `tune_orders` 写入频繁，应评估该索引的维护成本，必要时用部分索引或调整列顺序。
- 优化不能只看单条 SQL：高 OFFSET 可能来自产品分页设计，应推动接口改为游标分页；否则数据库层只能缓解，不能根治。
- 生产变更要可回滚：记录索引创建/删除语句、配置修改、验证 SQL 和回滚步骤；使用 `CREATE INDEX CONCURRENTLY` 避免长时间阻塞写入。
- 监控与告警应覆盖：连接数、长事务/`idle in transaction`、锁等待、复制延迟、归档失败、`pg_wal` 目录大小、磁盘空间、checkpoint 频率、temp 文件、autovacuum 停滞、事务 ID 年龄。
- 备份恢复与性能优化不是两件事：高写入导致 WAL 膨胀、归档失败、检查点压力，都会反过来影响性能；调优必须同时关注持久性与恢复能力。

---

## 20.11 常见误区与避坑清单

1. **只看 `EXPLAIN` 的 cost，不看实际行数和 Buffers**：cost 是估算值；`actual rows` 与估算差异大、`Buffers` 读了很多页，才是真正线索。
2. **忽略 `loops`**：并行计划或嵌套循环中，`actual rows` 要乘以 `loops`；只看单次循环会严重低估工作量。
3. **在生产环境直接 `EXPLAIN ANALYZE` 大表 DML**：会真正修改数据、触发触发器和锁；必须在事务中回滚或使用测试库。
4. **把 `work_mem` 全局调得很大**：每个排序/哈希节点、每个 worker 都会占用；高并发下可能 OOM。
5. **认为 `shared_buffers` 越大越好**：超过合理比例会挤压操作系统缓存、增加检查点写回；需要结合内存和负载。
6. **盲目增加索引**：每个索引都会增加写入、WAL、缓存和维护成本；删除“从未使用”索引前要确认统计周期、约束依赖和业务周期。
7. **用 `OFFSET` 做深度分页**：越翻越慢，可能触发全量排序和临时文件；优先 keyset 分页或产品层限制。
8. **忽略统计信息**：批量导入/更新后不 `ANALYZE`，优化器估算失真，计划可能突变；扩展统计按需使用，不要盲目堆。
9. **关闭 autovacuum 或长期不管长事务**：死元组堆积、表膨胀、统计过期，极端情况触发事务 ID 回卷保护；监控 `n_dead_tup`、`age(relfrozenxid)`、复制槽。
10. **只监控操作系统，不监控数据库内部**：磁盘、CPU 正常不代表没有锁等待、归档失败、复制延迟、长事务或 autovacuum 停滞。
11. **直接 `pg_terminate_backend` 杀会话**：可能中断事务、留下未完成业务操作；先找阻塞源、尝试取消语句或联系应用，确认影响后再终止。
12. **用 `pg_dump` 代替 PITR，或只做流复制不做备份**：逻辑备份不能做时间点恢复；备库会同步误删除；备份必须校验并定期恢复演练。
13. **删除“看起来没用”的 WAL**：会破坏基础备份到当前时间点的恢复链；WAL 归档清理必须基于保留策略和恢复窗口。
14. **把降低持久性当作默认性能优化**：`synchronous_commit=off`、`fsync=off` 等会带来数据丢失风险，必须由业务明确接受，并只用于可容忍的场景。
15. **照搬旧版本视图/参数**：`pg_stat_checkpointer`（PG17+）、`pg_stat_io`（PG16+）、`pg_stat_lock`/`pg_stat_autovacuum_scores`（PG19+）、增量备份（PG17+）等都有版本要求；升级或写监控脚本前核对官方文档和 `\d` 输出。
16. **忽视备份文件安全**：备份包含业务数据和角色密码哈希，应限制权限、加密传输/存储，避免提交到代码仓库或公开分享。
17. **把 `EXPLAIN` 的“禁用扫描”参数当生产配置**：`enable_seqscan=off` 等只适合诊断；长期关闭会让优化器无法选择合理计划，甚至导致更差的计划。
18. **忽略应用层问题**：N+1 查询、连接泄漏、事务过长、缺少分页限制、ORM 生成低效 SQL，往往不能靠数据库参数解决。

---

## 20.12 练习

以下练习建议在测试环境完成，使用本章的 `tune` 示例数据和已安装的 PostgreSQL 19；完成后可用 `EXPLAIN (ANALYZE, BUFFERS)` 验证思路。

1. **备份策略设计**：某业务要求 RPO ≤ 5 分钟、RTO ≤ 30 分钟，数据量 500GB，允许最多恢复到 14 天前。请设计基础备份频率、WAL 归档、保留策略、增量备份使用方式和恢复演练计划，并说明如何监控归档失败。
2. **PITR 故障演练**：假设 10:00 发生误删表，10:05 发现。请写出恢复到 09:59:59 的关键步骤（使用 `pg_basebackup`、归档 WAL、`recovery_target_time` 或还原点），并说明恢复后如何验证数据完整性、如何避免时间线混乱。
3. **锁等待排查**：应用反馈某个更新接口卡住。请写出排查 SQL/命令顺序：如何从 `pg_stat_activity` 找到等待事件、如何用 `pg_blocking_pids()` 找到阻塞者、如何判断阻塞者是否 `idle in transaction`，以及什么情况下才应该终止会话。
4. **执行计划分析**：给出本章基线查询（`customer_id = 123 AND status = 'paid' ORDER BY created_at DESC LIMIT 10`）的计划，说明为什么 `Parallel Seq Scan` 慢、复合索引为什么能消除排序、`Buffers` 和 `loops` 分别说明什么。
5. **索引取舍**：业务有 `status = 'pending'` 的高频查询和 `status = 'cancelled'` 的低频统计查询。请讨论：单独为 `status` 建索引、建部分索引 `WHERE status = 'pending'`、利用复合索引 skip scan 三种方案各自的优缺点，以及如何验证选择。
6. **分页改造**：现有接口使用 `OFFSET 100000 LIMIT 20`，请设计 keyset 分页方案，说明游标字段、排序稳定性、并发插入影响和索引要求；如果产品必须支持“跳到任意页”，你会如何沟通和折中？
7. **统计信息**：`EXPLAIN` 显示优化器估算 10 行，实际返回 5000 行。请列出可能原因（统计过期、列相关、数据倾斜、参数化查询、采样误差等），并说明如何用 `ANALYZE`、`pg_stats`、扩展统计和 `EXPLAIN` 验证。
8. **监控告警**：为 PostgreSQL 19 实例设计至少 8 条监控告警，覆盖连接、锁、长事务、复制/归档、WAL 磁盘、checkpoint、autovacuum、事务 ID 年龄和备份校验；说明每条告警的视图/指标来源和误报风险。

---

## 20.13 清理

本章实验对象都在 `tune` schema 中；验证脚本结束时已清理。若你手动执行了部分示例，可再次执行：

```sql
DROP SCHEMA IF EXISTS tune CASCADE;
```

说明：

- `CASCADE` 会删除 `tune` 下的表、索引、统计信息等依赖对象；不要在生产库随意执行。
- 如果你创建了用于恢复测试的数据库（例如 `ch20_restore`），演练结束后可手动删除：

```text
DROP DATABASE IF EXISTS ch20_restore;
```

- 备份文件（`/tmp/ch20_pgbook.dump`、`/tmp/ch20_pgbook.sql`、`/tmp/ch20_pgbook_dir`、`/tmp/ch20_tune.dump`、`/tmp/ch20_globals.sql`、`/tmp/ch20_pitr`、`/tmp/ch20_main_base` 等）如不再需要，可在确认路径后手动删除；不要把含敏感数据的备份文件留在公共临时目录。
- 本章没有在 `pgbook` 中安装 `pg_stat_statements` 扩展；`pg_available_extensions` 只查询可用性，未修改 `shared_preload_libraries`。
- 若你测试时修改了 `work_mem`、`lock_timeout` 等会话参数，执行 `RESET 参数名;` 或重新连接会话即可恢复默认。

---

## 本章小结

本章围绕“备份恢复、监控与性能调优”建立了一条完整的运维闭环：

- **备份与恢复**：逻辑备份（`pg_dump`/`pg_dumpall`）适合对象级恢复和迁移；物理备份（`pg_basebackup`）配合 WAL 归档实现 PITR；PostgreSQL 17+ 的增量基础备份与 `pg_combinebackup` 降低大库备份成本，但依赖 WAL 摘要；备份必须校验（`pg_verifybackup`）并定期做恢复演练，才能证明 RPO/RTO 达标。
- **监控体系**：从实例级（`pg_stat_database`、`pg_stat_checkpointer`、`pg_stat_wal`、`pg_stat_io`、`pg_stat_archiver`）到对象级（`pg_stat_user_tables`、`pg_stat_autovacuum_scores`）再到会话/语句级（`pg_stat_activity`、`pg_stat_statements`、日志），要结合累计值的增量速率和业务负载解读，不能只看单次快照。
- **锁与等待**：`pg_stat_activity` 的等待事件 + `pg_blocking_pids()` + `pg_locks` 是定位阻塞链的核心；PostgreSQL 19 的 `pg_stat_lock` 提供按锁类型的累计等待统计；设置合理的 `lock_timeout`、`statement_timeout`、`idle_in_transaction_session_timeout` 能避免无限等待和长事务。
- **执行计划**：`EXPLAIN (ANALYZE, BUFFERS)` 是性能分析的基础；关注估算 vs 实际行数、`loops`、Buffers、排序方法、并行 worker、Heap Fetches。复合索引可以同时解决过滤和排序；PostgreSQL 18+ 的 B-tree skip scan 让复合索引在缺少前导列条件时也有机会被使用；高 OFFSET 往往需要 keyset 分页改写。
- **配置与维护**：内存参数（`shared_buffers`、`work_mem`、`effective_cache_size`）、WAL/检查点、连接与并行、优化器参数、autovacuum 需要结合业务和硬件测量后逐步调整；不要照搬旧版本或把诊断参数当生产配置。
- **版本差异**：`pg_stat_io`（PG16+）、`pg_stat_checkpointer`/增量备份（PG17+）、skip scan（PG18+）、`pg_stat_lock`/`pg_stat_autovacuum_scores`/`REPACK`/`pg_stat_progress_repack`（PG19+）等特性在旧版本不可用，脚本和监控需要做版本适配。

下一章将进入 PostgreSQL 扩展与生态，学习如何用 `pg_stat_statements`、`pg_trgm`、`postgres_fdw`、`pgvector` 等扩展增强数据库能力。

---
