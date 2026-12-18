# 第 21 章 扩展与生态：pg_stat_statements、pg_trgm、postgres_fdw、pgvector

PostgreSQL 的核心保持精简，大量能力通过**扩展（extension）**提供：性能统计、模糊搜索、外部数据源访问、向量检索、加密、地理信息等。扩展既是 PostgreSQL 生态繁荣的原因，也是生产环境中最容易"装上去就以为万事大吉"的部分。

本章围绕四个在生产中极具代表性的扩展展开：

- `pg_stat_statements`：按归一化 SQL 聚合执行统计，定位慢查询和高频查询。
- `pg_trgm`：基于三元组的文本相似度与模糊搜索索引。
- `postgres_fdw`：把另一个 PostgreSQL 数据库当作外部表访问，并尽可能把查询下推到远端。
- `pgvector`：在 PostgreSQL 内存储向量、计算距离、建立 HNSW / IVFFlat 近似最近邻索引。

> **版本说明**：本章以 **PostgreSQL 19** 为基准，涉及扩展版本为 `pg_stat_statements 1.13`、`pg_trgm 1.6`、`postgres_fdw 1.3`、`pgvector 1.0.0`。扩展的版本号独立于 PostgreSQL 主版本；旧版本 PostgreSQL 上请用 `pg_available_extensions` 核对实际可用版本。文中涉及旧版本不可用的行为会标注"自 PG X.Y 起支持"或"pgvector X.Y 起"。

本章目标：

1. 理解扩展的安装、升级、删除、备份与安全边界。
2. 用 `pg_stat_statements` 建立"统计 → 定位 → `EXPLAIN` → 验证"的性能排查闭环。
3. 用 `pg_trgm` 实现模糊匹配、相似度排序，并理解 GIN 与 GiST 的取舍。
4. 用 `postgres_fdw` 访问远程 PostgreSQL，读懂下推计划、事务行为与安全限制。
5. 用 `pgvector` 完成精确向量检索、HNSW / IVFFlat 近似检索与混合搜索。
6. 能把多个扩展组合进一个可运维、可验证的应用场景。

---

## 21.1 扩展机制：从安装到备份

### 21.1.1 一个扩展由什么组成

一个 PostgreSQL 扩展通常由三部分组成：

| 组成 | 作用 |
|---|---|
| 控制文件 `*.control` | 扩展名、默认版本、是否需要超级用户、是否 trusted、依赖等元数据 |
| SQL 脚本 `*.sql` | `CREATE EXTENSION` 时执行的对象定义：类型、函数、操作符、索引访问方法、视图等 |
| 共享库 `*.so` / `*.dylib` / `*.dll` | 可选的 C 实现；有些纯 SQL 扩展没有共享库 |

当执行 `CREATE EXTENSION` 时，PostgreSQL 会：

1. 读取控制文件和对应版本的 SQL 脚本。
2. 在当前 schema（或 `SCHEMA` 子句指定的 schema）中创建扩展对象。
3. 在 `pg_extension` 中登记扩展，并把扩展对象记录为扩展成员。
4. 后续 `DROP EXTENSION` 会删除其成员对象（除非使用了 `DROP OWNED` 等特殊操作）。

扩展对象在依赖关系中有专门的成员标记（`pg_depend.deptype = 'e'`）。这解释了两个重要行为：

- **备份时不会逐个导出扩展成员对象**。`pg_dump` 通常只输出 `CREATE EXTENSION`，恢复时由目标库重新创建扩展对象。
- **不能随意删除扩展成员对象**。例如直接 `DROP FUNCTION` 删除扩展函数可能失败，通常需要 `DROP EXTENSION` 或使用 `ALTER EXTENSION ... DROP` 等受控方式。

```mermaid
flowchart LR
    A["扩展包：control + SQL + 共享库"] --> B["CREATE EXTENSION"]
    B --> C["在目标 schema 创建对象"]
    C --> D["pg_extension 登记"]
    C --> E["pg_depend 成员关系"]
    F["shared_preload_libraries"] --> G["服务器启动时加载共享库"]
    G --> B
    D --> H["pg_dump 输出 CREATE EXTENSION"]
    H --> I["恢复到目标库时重新创建"]
```

### 21.1.2 查看扩展

先看系统里有哪些扩展可用、哪些已安装：

```sql
SELECT name, default_version, installed_version, comment
FROM pg_available_extensions
WHERE name IN ('pg_stat_statements', 'pg_trgm', 'postgres_fdw', 'vector')
ORDER BY name;
```

示例输出（本机 PostgreSQL 19 环境）：

```text
        name        | default_version | installed_version |                                comment
--------------------+-----------------+-------------------+------------------------------------------------------------------------
 pg_stat_statements | 1.13            | 1.13              | track planning and execution statistics of all SQL statements executed
 pg_trgm            | 1.6             | 1.6               | text similarity measurement and index searching based on trigrams
 postgres_fdw       | 1.3             | 1.3               | foreign-data wrapper for remote PostgreSQL servers
 vector             | 1.0.0           | 1.0.0             | vector data type and ivfflat and hnsw access methods
(4 rows)
```

`pg_available_extensions` 只有汇总信息；要看某个版本的 `trusted`、`superuser` 等属性，查询 `pg_available_extension_versions`：

```sql
SELECT name, version, trusted, superuser
FROM pg_available_extension_versions
WHERE name IN ('pg_stat_statements', 'pg_trgm', 'postgres_fdw', 'vector')
  AND installed
ORDER BY name;
```

示例输出：

```text
        name        | version | trusted | superuser
--------------------+---------+---------+-----------
 pg_stat_statements | 1.13    | f       | t
 pg_trgm            | 1.6     | t       | t
 postgres_fdw       | 1.3     | f       | t
 vector             | 1.0.0   | f       | t
(4 rows)
```

`trusted = t` 表示该扩展可以被**非超级用户**安装，前提是该用户拥有目标 schema 的 `CREATE` 权限；`trusted = f` 的扩展仍然需要超级用户。注意，`pg_trgm` 虽然标记为 trusted，它的某些对象/函数权限仍应结合业务最小权限评估。

再查看已安装扩展的版本与所在 schema：

```sql
SELECT e.extname, e.extversion, n.nspname AS schema, e.extrelocatable
FROM pg_extension e
JOIN pg_namespace n ON n.oid = e.extnamespace
WHERE e.extname IN ('pg_stat_statements', 'pg_trgm', 'postgres_fdw', 'vector')
ORDER BY e.extname;
```

示例输出：

```text
      extname       | extversion | schema | extrelocatable
--------------------+------------+--------+----------------
 pg_stat_statements | 1.13       | shop   | t
 pg_trgm            | 1.6        | shop   | t
 postgres_fdw       | 1.3        | shop   | t
 vector             | 1.0.0      | shop   | t
(4 rows)
```

本实验库的 `search_path` 为 `shop, public`，所以这些扩展对象安装在 `shop` schema。**生产环境建议显式指定扩展 schema**，例如 `CREATE EXTENSION pg_trgm SCHEMA public;`，避免因为 `search_path` 变化导致对象位置不一致；同时要把扩展 schema 纳入备份、迁移和权限评审。

### 21.1.3 生命周期与部署注意事项

**安装**：

```text
CREATE EXTENSION IF NOT EXISTS pg_trgm;
```

- 默认安装到当前 schema（由 `search_path` 的第一个 schema 决定）。
- 用 `CREATE EXTENSION ... SCHEMA ...` 显式指定 schema。
- 有些扩展需要预先修改 `postgresql.conf` / `postgresql.auto.conf` 并重启，例如 `pg_stat_statements` 需要 `shared_preload_libraries`。`CREATE EXTENSION` 本身不能替代预加载配置。

**升级**：

```text
ALTER EXTENSION pg_trgm UPDATE;
ALTER EXTENSION pg_trgm UPDATE TO '1.6';
```

- 不写 `TO` 时升级到控制文件中的默认版本。
- 升级前先确认 `pg_extension_update_paths` 是否存在可用升级路径。
- 大版本升级 PostgreSQL 后，扩展二进制和 SQL 脚本也需要匹配新主版本；不要只复制数据目录。

**删除**：

```text
DROP EXTENSION pg_trgm;
DROP EXTENSION pg_trgm CASCADE;
```

- `DROP EXTENSION` 会删除扩展成员对象；`CASCADE` 还会删除依赖这些对象的其他对象（例如依赖扩展函数的视图）。
- 生产环境执行前先查依赖，避免误删业务对象。

**备份与恢复**：

- `pg_dump` 一般只导出 `CREATE EXTENSION`，不导出扩展成员对象的逐项定义。
- 恢复目标库必须安装同名扩展及其依赖库；否则恢复会失败。
- 扩展版本不一致时，`pg_dump` 可能输出 `CREATE EXTENSION ... WITH VERSION ...`，目标库必须提供该版本或可升级路径。
- 使用 `pg_extension_config_dump()` 的扩展会把配置表数据纳入备份；普通扩展的配置数据是否被备份，需要查看扩展文档。
- 扩展共享库、`shared_preload_libraries` 等**服务器级配置不在数据库备份里**，要放进基础设施配置管理。

**安全与供应链**：

- 只从可信来源安装扩展；记录版本、来源和哈希，纳入变更管理。
- `CREATE EXTENSION` 通常需要超级用户；不要为了方便把超级用户权限授予应用账号。
- 对 `SECURITY DEFINER` 函数、文件访问、网络访问类扩展做单独权限评估。
- 容器/托管数据库要确认扩展白名单；很多托管服务只允许受控扩展列表。

---

## 21.2 实验环境初始化

本章实验使用本地 PostgreSQL 19（端口 5433，数据库 `pgbook`，超级用户 `root`），并复用第 2 章的 `shop` 示例库。为了演示 `postgres_fdw`，我们在同一个实例里创建第二个 schema 作为"远程库"的模拟，但通过 FDW 连接本机 5433 端口——这在实验上等价于连接一个远程 PostgreSQL，只是省去了额外实例。

> **读者环境提示**：如果你的 `pg_stat_statements` 还没有预加载，请先执行 21.2.1 的 `ALTER SYSTEM` 并**重启 PostgreSQL**，再执行 21.2.2。重启命令因安装方式不同而异；确认 `SHOW shared_preload_libraries;` 中包含 `pg_stat_statements` 后再继续。`pgvector` 需要操作系统包管理器或源码安装，确认 `pg_available_extensions` 中出现 `vector`。

### 21.2.1 预加载 pg_stat_statements

`pg_stat_statements` 需要在服务器启动时加载共享库：

```sql
ALTER SYSTEM SET shared_preload_libraries = 'pg_stat_statements';
```

重启服务器后确认：

```sql
SHOW shared_preload_libraries;
```

示例输出：

```text
 shared_preload_libraries
--------------------------
 pg_stat_statements
(1 row)
```

> **注意**：`ALTER SYSTEM` 写入 `postgresql.auto.conf`，需要重启才能生效。`shared_preload_libraries` 是服务器级参数，不能用普通会话级 `SET` 替代；修改前确认不会覆盖已有的预加载库（多个库用逗号分隔）。

### 21.2.2 创建 schema、安装扩展

先清理旧实验对象，再创建本章 schema 与扩展：

```sql
DROP SCHEMA IF EXISTS ch21 CASCADE;
DROP SCHEMA IF EXISTS ch21_remote CASCADE;
DROP SERVER IF EXISTS ch21_loopback CASCADE;

CREATE SCHEMA ch21;
CREATE SCHEMA ch21_remote;

CREATE EXTENSION IF NOT EXISTS pg_stat_statements;
CREATE EXTENSION IF NOT EXISTS pg_trgm;
CREATE EXTENSION IF NOT EXISTS postgres_fdw;
CREATE EXTENSION IF NOT EXISTS vector;
```

示例输出（首次执行时会看到 `DROP` 的 NOTICE；重复执行时扩展会提示已存在）：

```text
DROP SCHEMA
DROP SCHEMA
DROP SERVER
CREATE SCHEMA
CREATE SCHEMA
CREATE EXTENSION
CREATE EXTENSION
CREATE EXTENSION
CREATE EXTENSION
```

### 21.2.3 准备远程库与 postgres_fdw 对象

为了演示 `postgres_fdw`，我们在 `ch21_remote` 中建立两张"远程表"，再通过 FDW 把它们映射到本地 `ch21` schema：

```sql
CREATE TABLE ch21_remote.books_remote AS
SELECT book_id, title, price, category_id, stock
FROM shop.books;
ALTER TABLE ch21_remote.books_remote ADD PRIMARY KEY (book_id);

CREATE TABLE ch21_remote.categories_remote AS
SELECT category_id, name
FROM shop.categories;
ALTER TABLE ch21_remote.categories_remote ADD PRIMARY KEY (category_id);

CREATE SERVER ch21_loopback FOREIGN DATA WRAPPER postgres_fdw
  OPTIONS (host '127.0.0.1', port '5433', dbname 'pgbook');

CREATE USER MAPPING FOR CURRENT_USER SERVER ch21_loopback
  OPTIONS (user 'root');

CREATE FOREIGN TABLE ch21.remote_books (
    book_id integer,
    title varchar(200),
    price numeric(10,2),
    category_id integer,
    stock integer
) SERVER ch21_loopback
  OPTIONS (schema_name 'ch21_remote', table_name 'books_remote');

IMPORT FOREIGN SCHEMA ch21_remote LIMIT TO (categories_remote)
  FROM SERVER ch21_loopback INTO ch21;

ANALYZE ch21_remote.books_remote;
ANALYZE ch21_remote.categories_remote;
```

示例输出：

```text
SELECT 32
ALTER TABLE
SELECT 16
ALTER TABLE
CREATE SERVER
CREATE USER MAPPING
CREATE FOREIGN TABLE
IMPORT FOREIGN SCHEMA
ANALYZE
ANALYZE
```

验证远程映射：

```sql
SELECT count(*) AS remote_books FROM ch21.remote_books;
SELECT count(*) AS remote_categories FROM ch21.categories_remote;
```

示例输出：

```text
 remote_books
--------------
           32
(1 row)

 remote_categories
-------------------
                16
(1 row)
```

> **生产环境提醒**：这里为了实验方便，把远程用户写成了本机超级用户 `root`，且本机 `pg_hba.conf` 使用 `trust`。生产环境应使用**专用远程账号**、强密码或证书认证、SSL，并限制 `pg_hba.conf` 来源地址。不要在示例配置里照抄超级用户映射。

---

## 21.3 pg_stat_statements：SQL 级性能统计

### 21.3.1 原理、配置与边界

`pg_stat_statements` 通过在服务器启动时预加载共享库，拦截 SQL 执行流程并累计统计信息。它不记录每条 SQL 的原始文本明细，而是按 **用户 + 数据库 + queryid + 顶层语句** 聚合：

- 相同结构、不同常量的查询归并到同一行，常量在文本中显示为 `$1`、`$2` 等。
- `IN (1, 2, 3)` 这类列表在归一化时会被压缩，文本中可能显示为 `$1 /*, ... */`。
- `queryid` 基于解析分析后的结构计算，受对象 OID、`search_path`、扩展/架构等影响；**不保证跨大版本稳定**，也不适合作为长期业务主键。
- 不同 `search_path` 下执行相同文本可能被拆成不同条目，因为它们引用的对象可能不同。

常用配置项：

| 参数 | 默认值 | 说明 |
|---|---|---|
| `pg_stat_statements.max` | 5000 | 最多保留的语句条目数；仅启动时设置，超出后按淘汰策略释放 |
| `pg_stat_statements.track` | `top` | `top` 只统计顶层语句；`all` 统计嵌套语句；`none` 关闭 |
| `pg_stat_statements.track_utility` | `on` | 是否统计 `CREATE`、`ALTER` 等 utility 语句 |
| `pg_stat_statements.track_planning` | `off` | 是否统计计划阶段耗时；开启会增加开销 |
| `pg_stat_statements.save` | `on` | 是否在关闭时保存统计到文件；只能在配置文件/启动命令行设置 |

安全边界：

- 普通用户只能看到自己的统计条目；只有超级用户或拥有 `pg_read_all_stats` 角色的用户能看到其他用户的 SQL 文本和 `queryid`。
- 应用账号不应被授予 `pg_read_all_stats`，除非确实需要做全实例性能分析。
- `pg_stat_statements` 只统计"执行过"的语句；解析失败、权限拒绝等错误不一定形成完整统计，需要结合日志和 `pg_stat_activity`。

PG 19 的 `pg_stat_statements` 1.13 视图新增了 `generic_plan_calls`、`custom_plan_calls` 等计划计数信息，用于观察预处理语句的 generic plan / custom plan 选择；旧版本请用 `pg_available_extensions` 和官方文档确认可用列。PG 19 还调整了 `FETCH` 语句的归一化方式：不同 `FETCH` 大小作为常量统计，不再为每个大小生成大量独立条目（以官方文档为准）。

### 21.3.2 第一次统计：归一化与调用次数

先重置统计，执行三条结构相同、常量不同的查询：

```sql
SELECT pg_stat_statements_reset();
SELECT count(*) FROM shop.books WHERE price > 50;
SELECT count(*) FROM shop.books WHERE price > 60;
SELECT count(*) FROM shop.books WHERE price > 70;

SELECT query, calls, rows,
       round(total_exec_time::numeric, 3) AS total_ms,
       round(mean_exec_time::numeric, 3) AS mean_ms,
       shared_blks_hit, shared_blks_read
FROM pg_stat_statements
WHERE query LIKE '%FROM shop.books%'
ORDER BY calls DESC;

SELECT * FROM pg_stat_statements_info;
```

示例输出：

```text
   pg_stat_statements_reset
------------------------------
 2026-12-18 11:38:47.029681+08
(1 row)

 count
-------
    25
(1 row)

 count
-------
    20
(1 row)

 count
-------
    16
(1 row)

                      query                       | calls | rows | total_ms | mean_ms | shared_blks_hit | shared_blks_read
--------------------------------------------------+-------+------+----------+---------+-----------------+------------------
 SELECT count(*) FROM shop.books WHERE price > $1 |     3 |    3 |    0.024 |   0.008 |               6 |                0
(1 row)

 dealloc |          stats_reset
---------+-------------------------------
       0 | 2026-12-18 11:38:47.029681+08
(1 row)
```

要点：

- 三条 SQL 合并为一行，常量变成 `$1`；`calls = 3`。
- `rows = 3` 是三次查询返回行数之和（每次一行 `count(*)`）。
- `total_exec_time` 和 `mean_exec_time` 单位是毫秒。
- `shared_blks_hit` 表示命中共享缓冲区次数；`shared_blks_read` 表示从磁盘/OS 读取的块数。两者为 0 时计算命中率要避免除零。

### 21.3.3 找出真正耗时的 SQL

单看 `total_exec_time` 会忽略高频小查询；单看 `mean_exec_time` 又可能被偶发慢查询误导。实践中至少同时看：

- `calls`：调用次数。
- `total_exec_time`：总耗时（优化收益上限）。
- `mean_exec_time`：平均耗时（单次体验）。
- `rows` / `calls`：平均返回行数，辅助判断是否返回过多数据。
- `shared_blks_hit` / `shared_blks_read`：缓存命中情况。
- `temp_blks_read` / `temp_blks_written`：是否发生临时文件读写（排序/哈希落盘）。
- `wal_records` / `wal_bytes`：写放大情况（对写语句有意义）。

构造一组混合负载：

```sql
SELECT pg_stat_statements_reset();

SELECT count(*) FROM shop.books WHERE price > 50;
SELECT count(*) FROM shop.books WHERE price > 60;
SELECT count(*) FROM shop.books WHERE price > 70;
SELECT title FROM shop.books ORDER BY price DESC LIMIT 5;

SELECT b.title, c.name
FROM shop.books b
JOIN shop.categories c USING (category_id)
WHERE b.price > 50
ORDER BY b.price DESC
LIMIT 5;

SELECT query, calls, rows,
       round(total_exec_time::numeric, 3) AS total_ms,
       round(mean_exec_time::numeric, 3) AS mean_ms,
       round(100.0 * shared_blks_hit
             / NULLIF(shared_blks_hit + shared_blks_read, 0), 1) AS hit_pct
FROM pg_stat_statements
WHERE query NOT ILIKE '%pg_stat_statements%'
ORDER BY total_exec_time DESC
LIMIT 5;
```

示例输出：

```text
                           query                           | calls | rows | total_ms | mean_ms | hit_pct
-----------------------------------------------------------+-------+------+----------+---------+---------
 SELECT count(*) FROM shop.books WHERE price > $1          |     3 |    3 |    0.032 |   0.011 |   100.0
 SELECT title FROM shop.books ORDER BY price DESC LIMIT $1 |     1 |    5 |    0.027 |   0.027 |   100.0
 SELECT b.title, c.name                                   +|     1 |    5 |    0.025 |   0.025 |   100.0
 FROM shop.books b                                        +|       |      |          |         |
 JOIN shop.categories c USING (category_id)               +|       |      |          |         |
 WHERE b.price > $1                                       +|       |      |          |         |
 ORDER BY b.price DESC                                    +|       |      |          |         |
 LIMIT $2                                                  |       |      |          |         |
(3 rows)
```

注意 `LIMIT 5` 被归一化成 `LIMIT $1`，而 `LIMIT 5` 和 `LIMIT 10` 仍可能归并到同一结构；这正是归一化统计的价值：你关心的是 SQL 形状，而不是每个常量组合。实际排查时通常还会加：

```sql
-- 找出平均耗时最高的语句（排除统计视图自身）
SELECT queryid, query, calls,
       round(mean_exec_time::numeric, 2) AS mean_ms,
       round(total_exec_time::numeric, 2) AS total_ms
FROM pg_stat_statements
WHERE query NOT ILIKE '%pg_stat_statements%'
ORDER BY mean_exec_time DESC
LIMIT 5;
```

如果某条 SQL 的 `temp_blks_written` 很大，往往提示排序/哈希内存不足；如果 `shared_blks_read` 远高于 `shared_blks_hit`，要检查工作集是否超过共享缓冲区、是否有冷数据扫描或索引缺失；如果写语句 `wal_bytes` 很大，要检查批量更新、索引数量和全页写。把这些指标与 `EXPLAIN (ANALYZE, BUFFERS)` 结合，才能确认根因。

### 21.3.4 预处理语句与计划计数

应用通过驱动（JDBC、psycopg、pgx 等）使用扩展协议或 `PREPARE` 时，同一个 SQL 可能经历：

- **custom plan**：根据本次参数生成专门计划（通常前几次执行）。
- **generic plan**：忽略具体参数、使用通用计划（当规划成本较高或达到切换阈值时）。

PG 19 的 `pg_stat_statements` 提供 `generic_plan_calls` / `custom_plan_calls` 计数。下面用 SQL 层的 `PREPARE` 演示：

```sql
SELECT pg_stat_statements_reset();
PREPARE ch21_book_lookup(int) AS
  SELECT title FROM shop.books WHERE book_id = $1;

EXECUTE ch21_book_lookup(1);
EXECUTE ch21_book_lookup(2);
EXECUTE ch21_book_lookup(3);
EXECUTE ch21_book_lookup(4);
EXECUTE ch21_book_lookup(5);
EXECUTE ch21_book_lookup(6);

SELECT query, calls, generic_plan_calls, custom_plan_calls, plans
FROM pg_stat_statements
WHERE query LIKE '%FROM shop.books WHERE book_id%';

DEALLOCATE ch21_book_lookup;
```

示例输出：

```text
                                      query                                       | calls | generic_plan_calls | custom_plan_calls | plans
----------------------------------------------------------------------------------+-------+--------------------+-------------------+-------
 PREPARE ch21_book_lookup(int) AS SELECT title FROM shop.books WHERE book_id = $1 |     6 |                  1 |                 5 |     0
(1 row)
```

解释：

- 6 次 `EXECUTE` 被统计到同一个查询结构上，`calls = 6`。
- 5 次 custom plan、1 次 generic plan，体现了 PostgreSQL 自动计划缓存的切换行为；具体第几次切换取决于规划成本、参数和 `plan_cache_mode`。
- `plans = 0` 是因为默认 `pg_stat_statements.track_planning = off`；它记录的是"执行次数"而不是"计划次数"。
- 本次 PG 19 环境中，代表文本显示为 `PREPARE ...` 语句；不同驱动/版本下代表文本可能不同，分析时应结合 `queryid` 和 SQL 结构，而不是只匹配完整文本。

打开计划统计后再观察：

```sql
SELECT pg_stat_statements_reset();
SET pg_stat_statements.track_planning = on;

SELECT count(*) FROM shop.books WHERE price > 50;
SELECT count(*) FROM shop.books WHERE price > 60;

SELECT query, calls, plans,
       round(total_plan_time::numeric, 3) AS plan_ms,
       round(total_exec_time::numeric, 3) AS exec_ms
FROM pg_stat_statements
WHERE query LIKE '%price >%';

RESET pg_stat_statements.track_planning;
```

示例输出：

```text
                      query                       | calls | plans | plan_ms | exec_ms
--------------------------------------------------+-------+-------+---------+---------
 SELECT count(*) FROM shop.books WHERE price > $1 |     2 |     2 |   0.267 |   0.021
(1 row)
```

`track_planning` 默认关闭，因为规划本身可能成为高频简单查询的开销；只有在分析预处理语句、动态 SQL 或规划时间异常时才临时打开。`pg_stat_statements.track_planning` 是会话级可设置参数（也可在配置中全局开启）。

### 21.3.5 重置、权限与维护

重置统计有三种常见方式：

```sql
-- 重置所有统计
SELECT pg_stat_statements_reset();

-- 只重置某个数据库的统计（OID 0 表示不限制）
-- SELECT pg_stat_statements_reset(0, (SELECT oid FROM pg_database WHERE datname = 'pgbook'), 0);

-- 只重置 min/max 时间，保留 calls/total 等累计值（PG 19 文档支持）
SELECT pg_stat_statements_reset(minmax_only => true);
```

`pg_stat_statements_reset()` 返回执行重置的时间戳；`pg_stat_statements_info` 提供：

- `dealloc`：由于达到 `max` 或内存压力被淘汰的条目数。持续增长说明 `max` 太小或存在大量一次性 SQL。
- `stats_reset`：最近一次完整重置时间；`minmax_only` 不会改变它。

权限方面：

- 普通用户只能查看自己的条目；超级用户、`pg_read_all_stats` 成员可以查看所有条目。
- `pg_stat_statements_reset()` 默认只有超级用户可执行；可以通过 `GRANT EXECUTE ON FUNCTION pg_stat_statements_reset(...) TO ...` 做精细化授权，但应谨慎，避免业务账号随意清空统计。
- 统计信息保存在共享内存中，数据库重启/崩溃会丢失；`pg_stat_statements.save = on` 时会在正常关闭时保存到文件，但这不能替代持久化监控。

### 21.3.6 实战：从统计到执行计划

一个可复用的性能排查流程：

```mermaid
flowchart TD
    A["业务反馈慢 / 告警"] --> B["pg_stat_statements 按 total/mean/calls 排序"]
    B --> C{"高 total 还是高 mean?"}
    C -->|高 total| D["高频查询或批量查询：看 calls、rows、缓存命中"]
    C -->|高 mean| E["单次慢查询：看 temp/WAL、执行计划"]
    D --> F["EXPLAIN (ANALYZE, BUFFERS, SETTINGS)"]
    E --> F
    F --> G["确认瓶颈：扫描/连接/排序/聚合/锁/IO"]
    G --> H["索引、SQL 改写、配置或分页优化"]
    H --> I["重新采样验证：统计 + 执行计划 + 业务指标"]
    I --> B
```

关键原则：

1. **先用统计缩小范围，再用 `EXPLAIN` 验证**，不要凭感觉加索引。
2. `EXPLAIN (ANALYZE, BUFFERS)` 会真实执行语句；对写语句或大查询要在事务中 `ROLLBACK` 或使用只读副本/测试库。
3. 对比优化前后要固定数据、参数、缓存状态和并发；至少看多次采样的中位数或 P95，而不是一次"看起来快了"。
4. 优化后观察 `pg_stat_statements` 的 `total_exec_time`、`mean_exec_time`、`shared_blks_read`、`temp_blks_written` 是否真的下降，以及业务端到端延迟是否改善。

> **提示**：`pg_stat_statements` 的 `total_exec_time` 不包含网络传输、客户端解析、连接池等待和结果集序列化时间。如果统计显示 SQL 很快但业务仍慢，问题可能在连接获取、事务持有、锁等待、网络或应用序列化，需要结合 `pg_stat_activity`、`pg_locks`、APM 和应用日志继续排查。

---

## 21.4 pg_trgm：三元组相似度与模糊搜索

### 21.4.1 三元组原理与函数

`pg_trgm` 把字符串拆成连续的三个字符（trigram），用三元组集合的相似度来衡量两个字符串的接近程度。它的设计目标是：

- 容忍拼写错误、大小写差异、词序变化和部分匹配；
- 支持 `LIKE` / `ILIKE` / 正则表达式和相似度操作符的索引加速；
- 不需要外部搜索引擎即可在 PostgreSQL 内完成轻量模糊搜索。

基本规则：

- 非字母数字字符通常被忽略；
- 每个单词前补两个空格、后补一个空格，因此短词也有边界三元组；
- `similarity(a, b)` 返回 0 到 1 的实数，1 表示完全一致；
- 相似度对大小写不敏感（默认转换为小写后比较）。

```sql
SELECT show_trgm('cat') AS trigrams;

SELECT show_trgm('三体') AS cjk_trigrams;

SELECT similarity('PostgreSQL', 'Postgres') AS sim_typo,
       similarity('PostgreSQL', 'PostgreSQl') AS sim_case,
       similarity('三体', '三体全集') AS sim_cjk,
       word_similarity('word', 'two words') AS word_sim,
       strict_word_similarity('word', 'two words') AS strict_sim;
```

示例输出：

```text
        trigrams
-------------------------
 {"  c"," ca","at ",cat}
(1 row)

    cjk_trigrams
---------------------
 {0xa9ebeb,0xc7a858,0x104a0b}
(1 row)

 sim_typo | sim_case | sim_cjk | word_sim | strict_sim
----------+----------+---------+----------+------------
 0.6666667 |        1 | 0.33333334 |      0.8 |   0.5714286
(1 row)
```

几个容易忽略的细节：

- `similarity('PostgreSQL', 'PostgreSQl') = 1`：默认大小写不敏感。
- `show_trgm('三体')` 在 UTF-8 库中显示为十六进制形式（`0x...`），这是多字节字符的三元组编码，不是可读文本；不要把它当成错误。
- `word_similarity('word', 'two words')` 衡量第一个参数作为"词"在第二个参数中的最佳匹配程度；`strict_word_similarity` 更严格，要求词边界。
- 中文按字符生成三元组，适合字符级模糊匹配；它不等同于中文分词，也不能替代全文检索的语义排序。中文分词可评估 `zhparser`、`pg_jieba` 等第三方扩展（需自行安装，本书实验环境未安装）。

常用操作符：

| 操作符 | 含义 | 相关参数/默认阈值 |
|---|---|---|
| `%` | 整体相似度超过阈值 | `pg_trgm.similarity_threshold`，默认 `0.3` |
| `<%` / `%>` | 词相似度超过阈值（参数方向不同） | `pg_trgm.word_similarity_threshold`，默认 `0.6` |
| `<<%` / `%>>` | 严格词相似度超过阈值 | `pg_trgm.strict_word_similarity_threshold`，默认 `0.5` |
| `<->` / `<<->` / `<->>` / `<<<->` / `<->>>` | 对应相似度的距离（1 减相似度） | 用于 `ORDER BY ... LIMIT` 的 KNN 排序 |

> **注意方向**：`a <% b` 与 `b <% a` 不一定等价，因为 `word_similarity` 的第一个参数是"查询词"，第二个参数是"被搜索文本"。写 SQL 时先用 `SELECT word_similarity(查询, 文本)` 验证方向，再使用操作符。

### 21.4.2 建立模糊搜索实验数据

为了观察索引效果，我们创建 5 万行合成数据。每行标题包含一个类似 ISBN 的唯一编号，查询时用一个"打错最后一个字符"的编号模拟用户拼写错误：

```sql
DROP TABLE IF EXISTS ch21.search_items;
CREATE TABLE ch21.search_items (
    id serial PRIMARY KEY,
    title text NOT NULL
);

INSERT INTO ch21.search_items (title)
SELECT 'PostgreSQL 实战 ISBN-' || md5(g::text)
FROM generate_series(1, 50000) AS g;

ANALYZE ch21.search_items;
```

示例输出：

```text
DROP TABLE
CREATE TABLE
INSERT 0 50000
ANALYZE
```

先看没有索引时的查询结果：

```sql
SELECT id, title,
       round(similarity(title, 'ISBN-' || left(md5('49999'), 31) || 'x')::numeric, 3) AS sim
FROM ch21.search_items
WHERE title % ('ISBN-' || left(md5('49999'), 31) || 'x')
ORDER BY sim DESC, id
LIMIT 5;
```

示例输出：

```text
  id   |                            title                             |  sim
-------+--------------------------------------------------------------+-------
 49999 | PostgreSQL 实战 ISBN-c703af5c89b1d0bc2e99f540f553f182       | 0.667
(1 row)
```

没有索引时，执行计划是顺序扫描：

```sql
EXPLAIN (ANALYZE, BUFFERS, COSTS OFF)
SELECT id, title
FROM ch21.search_items
WHERE title % ('ISBN-' || left(md5('49999'), 31) || 'x')
ORDER BY similarity(title, 'ISBN-' || left(md5('49999'), 31) || 'x') DESC
LIMIT 5;
```

示例输出（耗时随机器不同而变化）：

```text
 Limit (actual time=156.604..156.605 rows=1.00 loops=1)
   Buffers: shared hit=572
   ->  Sort (actual time=156.603..156.603 rows=1.00 loops=1)
         Sort Key: (similarity(title, 'ISBN-c703af5c89b1d0bc2e99f540f553f18x'::text)) DESC
         Sort Method: quicksort  Memory: 25kB
         Buffers: shared hit=572
         ->  Seq Scan on search_items (actual time=156.589..156.593 rows=1.00 loops=1)
               Filter: (title % 'ISBN-c703af5c89b1d0bc2e99f540f553f18x'::text)
               Rows Removed by Filter: 49999
               Buffers: shared hit=569
 Planning:
   Buffers: shared hit=110
 Planning Time: 1.204 ms
 Execution Time: 156.632 ms
(14 rows)
```

### 21.4.3 GIN 索引：加速相似度与 LIKE

为标题创建 GIN 三元组索引：

```sql
CREATE INDEX search_items_title_trgm_idx
  ON ch21.search_items USING gin (title gin_trgm_ops);
ANALYZE ch21.search_items;
```

再次执行同一查询计划：

```sql
EXPLAIN (ANALYZE, BUFFERS, COSTS OFF)
SELECT id, title
FROM ch21.search_items
WHERE title % ('ISBN-' || left(md5('49999'), 31) || 'x')
ORDER BY similarity(title, 'ISBN-' || left(md5('49999'), 31) || 'x') DESC
LIMIT 5;
```

示例输出：

```text
 Limit (actual time=2.677..2.678 rows=1.00 loops=1)
   Buffers: shared hit=185
   ->  Sort (actual time=2.675..2.675 rows=1.00 loops=1)
         Sort Key: (similarity(title, 'ISBN-c703af5c89b1d0bc2e99f540f553f18x'::text)) DESC
         Sort Method: quicksort  Memory: 25kB
         Buffers: shared hit=185
         ->  Bitmap Heap Scan on search_items (actual time=2.660..2.661 rows=1.00 loops=1)
               Recheck Cond: (title % 'ISBN-c703af5c89b1d0bc2e99f540f553f18x'::text)
               Heap Blocks: exact=1
               Buffers: shared hit=182
               ->  Bitmap Index Scan on search_items_title_trgm_idx (actual time=2.630..2.630 rows=1.00 loops=1)
                     Index Cond: (title % 'ISBN-c703af5c89b1d0bc2e99f540f553f18x'::text)
                     Index Searches: 1
                     Buffers: shared hit=181
 Planning:
   Buffers: shared hit=31
 Planning Time: 0.442 ms
 Execution Time: 2.713 ms
(18 rows)
```

执行时间从约 156 ms 降到约 2.7 ms，原因不是"GIN 一定更快"，而是查询具有高选择性：唯一编号的三元组把候选行缩小到了 1 行。如果查询词很常见（例如只查 `PostgreSQL`），`%` 会匹配大量行，GIN 可能产生大量候选行再回表过滤，此时顺序扫描反而可能更便宜。**先看选择性，再决定索引。**

GIN 还支持 `LIKE` / `ILIKE` / 正则表达式：

```sql
SELECT count(*) AS like_matches
FROM ch21.search_items
WHERE title LIKE '%c703af%';
```

示例输出：

```text
 like_matches
--------------
            1
(1 row)
```

> **提示**：`pg_trgm` 的 GIN 索引支持 `LIKE '%...%'`、`ILIKE`、`~`、`~*` 等，但如果模式中提取不出足够的三元组（例如 `LIKE '%a%'` 或极短模式），索引可能退化为全索引/全表扫描。用 `EXPLAIN (ANALYZE, BUFFERS)` 确认。

### 21.4.4 GiST 索引：支持 KNN 排序

GIN 擅长等值/包含式查询，但不擅长"按距离排序取前 N 个"。`pg_trgm` 的 GiST 索引支持距离操作符，可用于 KNN 查询：

```sql
CREATE INDEX search_items_title_gist_idx
  ON ch21.search_items USING gist (title gist_trgm_ops(siglen = 32));
ANALYZE ch21.search_items;

EXPLAIN (ANALYZE, BUFFERS, COSTS OFF)
SELECT id, title,
       round((title <-> ('ISBN-' || left(md5('49999'), 31) || 'x'))::numeric, 3) AS dist
FROM ch21.search_items
ORDER BY title <-> ('ISBN-' || left(md5('49999'), 31) || 'x')
LIMIT 5;
```

示例输出：

```text
 Limit (actual time=20.116..20.146 rows=5.00 loops=1)
   Buffers: shared hit=1483
   ->  Index Scan using search_items_title_gist_idx on search_items (actual time=20.115..20.146 rows=5.00 loops=1)
         Order By: (title <-> 'ISBN-c703af5c89b1d0bc2e99f540f553f18x'::text)
         Index Searches: 1
         Buffers: shared hit=1483
 Planning:
   Buffers: shared hit=57
 Planning Time: 0.239 ms
 Execution Time: 20.186 ms
(10 rows)
```

查询结果示例：

```text
  id   |                            title                             | dist
-------+--------------------------------------------------------------+-------
 49999 | PostgreSQL 实战 ISBN-c703af5c89b1d0bc2e99f540f553f182       | 0.333
 20939 | PostgreSQL 实战 ISBN-b887f82284199f5553f5cf0d1453bd1d       | 0.861
  4996 | PostgreSQL 实战 ISBN-e586a4f55fb43a540c2e9dab45e00f53       | 0.875
(3 rows)
```

`<->` 返回 `1 - similarity`；`ORDER BY ... <-> ... LIMIT 5` 可以直接利用 GiST 的 KNN 能力，不需要先扫描所有行再排序。但 GiST 的签名长度 `siglen` 会影响索引大小和过滤效果：默认 12 字节，适当增大（例如 32 字节）可以减少误报，但会增加索引体积。`siglen` 有效范围是 1–2024 字节（以官方文档为准）。

GIN 与 GiST 的取舍可以概括为：

| 维度 | GIN `gin_trgm_ops` | GiST `gist_trgm_ops` |
|---|---|---|
| `%` / `LIKE` 过滤 | 通常更快、更精确 | 可能产生更多候选/重检 |
| KNN `ORDER BY <->` | 不支持高效 KNN | 支持，适合 Top-N 模糊匹配 |
| 索引大小/构建 | 通常更大、构建更慢 | 相对紧凑，可调 `siglen` |
| 写入维护 | 写放大较明显 | 写放大相对小 |
| 适用场景 | 等值/包含式模糊查找 | 按相似度排序取前 N |

生产环境如果同时需要 `%` 过滤和 KNN 排序，可以分别建 GIN 和 GiST 索引，让规划器选择；但要注意写入成本和索引维护成本。也可以只保留 GiST，接受 `%` 查询稍慢。无论哪种，都建议用真实数据分布做 `EXPLAIN (ANALYZE, BUFFERS)` 对比。

### 21.4.5 真实书籍的相似度与阈值

回到 `shop.books` 的 32 本真实书籍，计算与 `PostgreSQL 内核笔记` 的整体相似度：

```sql
SELECT title, round(similarity(title, 'PostgreSQL 内核笔记')::numeric, 3) AS sim
FROM shop.books
ORDER BY sim DESC, title
LIMIT 5;

SELECT title, round(word_similarity('PostgreSQL', title)::numeric, 3) AS ws
FROM shop.books
ORDER BY ws DESC, title
LIMIT 5;
```

示例输出：

```text
        title        |  sim
---------------------+-------
 PostgreSQL 内核笔记 | 1.000
 SQL 进阶之路        | 0.087
 Python 数据分析手册 | 0.034
 世界文明简史        | 0.000
 中国近代史十二讲    | 0.000
(5 rows)

        title        |  ws
---------------------+-------
 PostgreSQL 内核笔记 | 1.000
 SQL 进阶之路        | 0.182
 Python 数据分析手册 | 0.091
 世界文明简史        | 0.000
 中国近代史十二讲    | 0.000
(5 rows)
```

用 `%` 过滤时，默认阈值 `0.3` 只命中 `PostgreSQL 内核笔记`；如果使用词相似度 `<%`，默认阈值 `0.6` 也只命中这一本。把词相似度阈值降到 `0.15` 后，`SQL 进阶之路` 也会进入结果：

```sql
SELECT title, round(word_similarity('PostgreSQL', title)::numeric, 3) AS ws
FROM shop.books
WHERE 'PostgreSQL' <% title
ORDER BY ws DESC;

SET pg_trgm.word_similarity_threshold = 0.15;

SELECT title, round(word_similarity('PostgreSQL', title)::numeric, 3) AS ws
FROM shop.books
WHERE 'PostgreSQL' <% title
ORDER BY ws DESC;

RESET pg_trgm.word_similarity_threshold;
```

示例输出：

```text
        title        |  ws
---------------------+-------
 PostgreSQL 内核笔记 | 1.000
(1 row)

SET
        title        |  ws
---------------------+-------
 PostgreSQL 内核笔记 | 1.000
 SQL 进阶之路        | 0.182
(2 rows)

RESET
```

阈值不是越高越好：阈值高，误召回少但容易漏掉拼写错误；阈值低，召回多但需要更多人工/业务排序。生产中通常把 `pg_trgm` 作为**召回层**，再结合价格、销量、上架时间、全文检索排名或向量相似度做**排序层**。

### 21.4.6 中文、性能与运维注意事项

1. **中文按字符处理**：`pg_trgm` 对中文生成三元组，适合错字、少字、多字的模糊匹配；但短词（1–2 个字）三元组很少，区分度低，容易召回过多。中文分词、同义词、拼音搜索需要额外方案。
2. **短查询与常见词**：`% 'PostgreSQL'` 这类常见词会匹配大量行，索引可能不如顺序扫描；应先用 `SELECT count(*)` 或 `EXPLAIN` 评估选择性。
3. **表达式/函数索引**：如果总是对 `lower(title)` 或 `title || ' ' || subtitle` 查询，可以建对应的表达式三元组索引；查询写法必须与索引表达式一致。
4. **写入成本**：GIN 索引写入放大明显，批量导入时应先导入数据再建索引，或使用 `CREATE INDEX CONCURRENTLY` 在线创建；建索引期间注意磁盘、WAL 和 `maintenance_work_mem`。
5. **索引膨胀**：频繁更新/删除会导致 GIN 索引膨胀，配合 `VACUUM`、`REINDEX CONCURRENTLY` 和监控索引大小。
6. **备份恢复**：`pg_trgm` 是普通扩展，`pg_dump` 会导出 `CREATE EXTENSION pg_trgm`；恢复目标库必须安装该扩展。扩展对象和索引会随 schema 一起恢复。

---

## 21.5 postgres_fdw：跨库查询与写入

`postgres_fdw` 是 PostgreSQL 自带的 contrib 扩展，它把另一个 PostgreSQL 数据库中的表映射成本地"外部表"（foreign table）。应用可以像查询本地表一样查询远端表，也可以在满足条件时把 `WHERE`、`ORDER BY`、`LIMIT`、聚合甚至连接下推到远端执行。

它适合以下场景：

- **按业务垂直拆库**：订单库、库存库、用户库分别部署，报表或运营后台需要跨库查询；
- **只读报表/分析**：把生产库的部分表映射到报表库，避免把全部数据复制过去；
- **渐进式迁移**：新系统按 schema/表逐步接管，旧系统表通过 FDW 过渡访问；
- **轻量联邦查询**：跨多个 PostgreSQL 实例做有限的联合查询，而不引入 Kafka、ETL 或分布式数据库。

但 `postgres_fdw` **不是分布式数据库**：它没有全局事务管理器、没有跨库两阶段提交、没有全局一致性快照，也不会自动同步 DDL。把它当成"能在 SQL 里访问远端 PostgreSQL 表的连接器"更准确。

```mermaid
flowchart LR
    App[应用 / SQL 客户端] --> Local[(本地 PostgreSQL<br/>ch21 schema)]
    Local -->|外部表 remote_books<br/>categories_remote| FDW[postgres_fdw]
    FDW -->|Foreign Server<br/>ch21_loopback| Remote[(远端 PostgreSQL<br/>ch21_remote schema)]
    Remote --> B[books_remote]
    Remote --> C[categories_remote]
    FDW -.->|下推过滤/排序/LIMIT/连接| Remote
    FDW -.->|返回结果行| Local
```

### 21.5.1 对象模型与创建步骤

使用 `postgres_fdw` 需要四类对象：

1. **扩展**：`CREATE EXTENSION postgres_fdw;`
2. **外部服务器（Foreign Server）**：保存远端主机、端口、数据库名等连接信息；
3. **用户映射（User Mapping）**：保存本地角色连接远端时使用的远端用户名/密码；
4. **外部表（Foreign Table）**：定义本地看到的列，以及远端 schema/table 名。可以用 `IMPORT FOREIGN SCHEMA` 批量导入，也可以手写 `CREATE FOREIGN TABLE`。

21.2.4 已经完成初始化。其核心步骤如下（示例代码，已在初始化阶段执行）：

```text
CREATE EXTENSION postgres_fdw;

CREATE SERVER ch21_loopback FOREIGN DATA WRAPPER postgres_fdw
  OPTIONS (host '127.0.0.1', port '5433', dbname 'pgbook');

CREATE USER MAPPING FOR CURRENT_USER SERVER ch21_loopback
  OPTIONS (user 'root');

CREATE FOREIGN TABLE ch21.remote_books (
    book_id integer,
    title varchar(200),
    price numeric(10,2),
    category_id integer,
    stock integer
) SERVER ch21_loopback
  OPTIONS (schema_name 'ch21_remote', table_name 'books_remote');

IMPORT FOREIGN SCHEMA ch21_remote LIMIT TO (categories_remote)
  FROM SERVER ch21_loopback INTO ch21;
```

这里 `LIMIT TO (categories_remote)` 只导入指定的表；如果不写 `LIMIT TO`，会导入远端 schema 中所有表、视图、物化视图和外部表（具体规则以官方文档为准）。导入到本地的外部表名默认与远端表名相同，所以 `categories_remote` 在本地叫 `ch21.categories_remote`。

查看对象元数据：

```sql
SELECT s.srvname, s.srvoptions
FROM pg_foreign_server s
WHERE s.srvname = 'ch21_loopback';

SELECT c.relname, ft.ftoptions
FROM pg_foreign_table ft
JOIN pg_class c ON c.oid = ft.ftrelid
WHERE c.relnamespace = 'ch21'::regnamespace
ORDER BY c.relname;

SELECT srvname, usename, umoptions
FROM pg_user_mappings
WHERE srvname = 'ch21_loopback';
```

示例输出：

```text
    srvname    |                srvoptions
---------------+------------------------------------------
 ch21_loopback | {host=127.0.0.1,port=5433,dbname=pgbook}
(1 row)

      relname      |                       ftoptions
-------------------+--------------------------------------------------------
 categories_remote | {schema_name=ch21_remote,table_name=categories_remote}
 remote_books      | {schema_name=ch21_remote,table_name=books_remote}
(2 rows)

    srvname    | usename |  umoptions
---------------+---------+-------------
 ch21_loopback | root    | {user=root}
(1 row)
```

注意：`pg_user_mappings` 视图会隐藏非授权用户看到的密码选项；超级用户或映射所有者可以查看完整选项。不要把数据库密码写进应用代码、脚本或文档；生产环境应使用受限的 `.pgpass`/`pg_service.conf`、密钥管理或受控的连接参数。

### 21.5.2 查询下推：让远端做更多事

`postgres_fdw` 会把能安全下推的操作发给远端。用 `EXPLAIN (VERBOSE, COSTS OFF)` 可以直接看到 `Remote SQL`，这是排查 FDW 性能最有效的手段。

**（1）过滤、排序和 LIMIT 下推**

```sql
EXPLAIN (VERBOSE, COSTS OFF)
SELECT book_id, title, price
FROM ch21.remote_books
WHERE price > 100
ORDER BY price DESC
LIMIT 5;

SELECT book_id, title, price
FROM ch21.remote_books
WHERE price > 100
ORDER BY price DESC
LIMIT 5;
```

示例输出：

```text
                                                                       QUERY PLAN
---------------------------------------------------------------------------------------------------------------------------------------------------------
 Foreign Scan on ch21.remote_books
   Output: book_id, title, price
   Remote SQL: SELECT book_id, title, price FROM ch21_remote.books_remote WHERE ((price > 100::numeric)) ORDER BY price DESC NULLS FIRST LIMIT 5::bigint
 Query Identifier: -6556742316056391261
(4 rows)

 book_id |        title        | price
---------+---------------------+--------
      10 | 深入理解操作系统    | 139.00
       2 | PostgreSQL 内核笔记 | 128.00
       5 | 机器学习方法与实践  | 118.00
       8 | Rust 系统编程       | 115.00
       4 | 从零构建推荐系统    | 109.00
(5 rows)
```

`Remote SQL` 中出现了 `WHERE`、`ORDER BY`、`LIMIT`，说明过滤、排序和 Top-N 都在远端完成，本地只接收 5 行。如果 `Remote SQL` 里只有 `SELECT book_id, title, price FROM ch21_remote.books_remote`，说明过滤没有下推，需要检查函数、类型转换、排序规则或 collation 是否阻止了下推。

**（2）同一外部服务器上的连接下推**

当两张外部表位于同一个外部服务器，且连接条件、过滤条件都可下推时，`postgres_fdw` 可以把整个连接发给远端：

```sql
EXPLAIN (VERBOSE, COSTS OFF)
SELECT r1.title, r2.name, r1.price
FROM ch21.remote_books r1
JOIN ch21.categories_remote r2 USING (category_id)
WHERE r1.price > 100
ORDER BY r1.price DESC
LIMIT 5;

SELECT r1.title, r2.name, r1.price
FROM ch21.remote_books r1
JOIN ch21.categories_remote r2 USING (category_id)
WHERE r1.price > 100
ORDER BY r1.price DESC
LIMIT 5;
```

示例输出：

```text
                                                                                                                         QUERY PLAN
-------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------
 Foreign Scan
   Output: r1.title, r2.name, r1.price
   Relations: (ch21.remote_books r1) INNER JOIN (ch21.categories_remote r2)
   Remote SQL: SELECT r1.title, r2.name, r1.price FROM (ch21_remote.books_remote r1 INNER JOIN ch21_remote.categories_remote r2 ON (((r1.category_id = r2.category_id)) AND ((r1.price > 100::numeric)))) ORDER BY r1.price DESC NULLS FIRST LIMIT 5::bigint
 Query Identifier: 4616333289195428694
(5 rows)

        title        |   name   | price
---------------------+----------+--------
 深入理解操作系统    | 编程语言 | 139.00
 PostgreSQL 内核笔记 | 数据库   | 128.00
 机器学习方法与实践  | 人工智能 | 118.00
 Rust 系统编程       | 编程语言 | 115.00
 从零构建推荐系统    | 人工智能 | 109.00
(5 rows)
```

计划中只有一个 `Foreign Scan`，`Remote SQL` 包含完整的 `JOIN`、`WHERE`、`ORDER BY`、`LIMIT`。这类下推能显著减少网络传输和本地计算。

**（3）与本地表连接：下推部分，其余本地完成**

如果连接的另一侧是本地表（`shop.categories`），整个连接无法下推到远端，但外部表上的过滤和列裁剪仍可下推：

```sql
EXPLAIN (VERBOSE, COSTS OFF)
SELECT b.title, c.name
FROM ch21.remote_books b
JOIN shop.categories c USING (category_id)
WHERE b.price > 120
ORDER BY b.price DESC
LIMIT 5;

SELECT b.title, c.name
FROM ch21.remote_books b
JOIN shop.categories c USING (category_id)
WHERE b.price > 120
ORDER BY b.price DESC
LIMIT 5;
```

示例输出：

```text
                                                          QUERY PLAN
-------------------------------------------------------------------------------------------------------------------------------
 Limit
   Output: b.title, c.name, b.price
   ->  Sort
         Output: b.title, c.name, b.price
         Sort Key: b.price DESC
         ->  Hash Join
               Output: b.title, c.name, b.price
               Inner Unique: true
               Hash Cond: (b.category_id = c.category_id)
               ->  Foreign Scan on ch21.remote_books b
                     Output: b.book_id, b.title, b.price, b.category_id, b.stock
                     Remote SQL: SELECT title, price, category_id FROM ch21_remote.books_remote WHERE ((price > 120::numeric))
               ->  Hash
                     Output: c.name, c.category_id
                     ->  Seq Scan on shop.categories c
                           Output: c.name, c.category_id
 Query Identifier: -975862043556246579
(17 rows)

        title        |   name
---------------------+----------
 深入理解操作系统    | 编程语言
 PostgreSQL 内核笔记 | 数据库
(2 rows)
```

注意 `Remote SQL` 只取了 `title, price, category_id` 三列，而不是 `SELECT *`；这就是**列裁剪下推**。远端返回满足 `price > 120` 的行，本地再与 `shop.categories` 做 Hash Join、排序和 LIMIT。

### 21.5.3 通过外部表写入与事务边界

只要外部表可更新（默认 `updatable 'true'`），就可以执行 `INSERT`、`UPDATE`、`DELETE`，并支持 `RETURNING`。以下实验在事务中修改远端表，然后回滚：

```sql
BEGIN;

INSERT INTO ch21.remote_books (book_id, title, price, category_id, stock)
VALUES (9999, '临时测试书', 50.00, 6, 1)
RETURNING book_id, title, price;

UPDATE ch21.remote_books
SET stock = stock + 1
WHERE book_id = 9999
RETURNING book_id, stock;

DELETE FROM ch21.remote_books
WHERE book_id = 9999
RETURNING book_id, title;

ROLLBACK;

SELECT count(*) AS leftover
FROM ch21.remote_books
WHERE book_id = 9999;
```

示例输出：

```text
BEGIN
 book_id |   title    | price
---------+------------+-------
    9999 | 临时测试书 | 50.00
(1 row)

INSERT 0 1
 book_id | stock
---------+-------
    9999 |     2
(1 row)

UPDATE 1
 book_id |   title
---------+------------
    9999 | 临时测试书
(1 row)

DELETE 1
ROLLBACK
 leftover
----------
        0
(1 row)
```

本地事务和远端事务的关系需要特别理解：

- 在同一个本地事务中，对同一外部服务器的多次写入会复用同一个远端事务；
- 本地 `ROLLBACK` 会通知远端回滚；
- 本地 `COMMIT` 时，`postgres_fdw` 会先提交远端事务，再完成本地提交；
- 这**不是**两阶段提交。如果远端提交成功而本地提交失败，或者多个外部服务器之间需要原子提交，可能出现部分成功。对强一致跨库写入，应使用单个数据库、事务型消息/outbox 或应用层补偿（Saga），不要假设 FDW 提供全局原子性。

`postgres_fdw` 还提供 `parallel_commit`、`parallel_abort` 等服务器选项，可以在提交/回滚多个远端连接时并行执行；它改变的是执行方式，不是原子性保证。

### 21.5.4 连接管理、统计信息与成本

**（1）查看和断开连接**

`postgres_fdw` 在每个本地会话中缓存远端连接。`postgres_fdw_get_connections()` 可以查看当前会话缓存的连接：

```sql
SELECT * FROM postgres_fdw_get_connections(true);

SELECT postgres_fdw_disconnect('ch21_loopback') AS disconnected;

SELECT count(*) AS active_connections
FROM postgres_fdw_get_connections(true);
```

示例输出：

```text
  server_name  | user_name | valid | used_in_xact | closed | remote_backend_pid
---------------+-----------+-------+--------------+--------+--------------------
 ch21_loopback | root      | t     | f            |        |              65168
(1 row)

 disconnected
--------------
 t
(1 row)

 active_connections
--------------------
                  0
(1 row)
```

- `valid`：连接是否仍然可用；远端重启、网络断开后可能变为 `false`；
- `used_in_xact`：当前事务是否使用过该连接；
- `closed`：连接是否已被关闭（取决于参数和状态）；
- `remote_backend_pid`：远端后端进程号，便于在远端 `pg_stat_activity` 中定位；
- `postgres_fdw_disconnect(server_name)` 断开指定服务器连接；`postgres_fdw_disconnect_all()` 断开所有连接（具体签名以官方文档为准）。

连接数会占用远端 `max_connections`。大量应用连接池 × 多个外部服务器可能导致远端连接耗尽；应控制连接池大小、及时断开空闲连接，并监控远端 `pg_stat_activity`。

**（2）统计信息：本地采样 vs 导入远端统计（PG19 新增）**

默认情况下，`ANALYZE` 外部表会在本地采样（`analyze_sampling` 默认 `auto`），本地采样可能无法准确反映远端数据分布。PG19 的 `postgres_fdw` 新增 `import_stats` 表选项：当远端表已经有 `pg_statistic` 统计信息时，可以把远端统计导入到本地，供本地规划器使用。

```sql
ANALYZE ch21_remote.books_remote;

ALTER FOREIGN TABLE ch21.remote_books OPTIONS (ADD import_stats 'true');
ANALYZE ch21.remote_books;
ALTER FOREIGN TABLE ch21.remote_books OPTIONS (DROP import_stats);
```

示例输出：

```text
ANALYZE
ALTER FOREIGN TABLE
ANALYZE
ALTER FOREIGN TABLE
```

如果远端表从未 `ANALYZE` 过，开启 `import_stats` 后会看到类似警告，然后回退到本地采样：

```text
WARNING: could not import statistics for foreign table "ch21.remote_books"
DETAIL: remote table "ch21_remote.books_remote" has no attribute statistics to import
```

生产环境应确保远端表有及时更新的统计信息，再评估是否开启 `import_stats`；同时注意远端和本地的统计信息刷新时机可能不同。

**（3）`use_remote_estimate`：用远端 EXPLAIN 估算成本**

默认 `use_remote_estimate` 为 `false`，本地规划器使用本地统计和固定成本参数估算。设为 `true` 后，规划器会向远端发送 `EXPLAIN` 获取成本，可能改变连接/聚合/排序的下推决策，但会增加规划阶段往返。

```sql
ALTER SERVER ch21_loopback OPTIONS (ADD use_remote_estimate 'true');

EXPLAIN (VERBOSE, COSTS OFF)
SELECT book_id, title, price
FROM ch21.remote_books
WHERE price > 100
ORDER BY price DESC
LIMIT 5;

ALTER SERVER ch21_loopback OPTIONS (DROP use_remote_estimate);
```

示例输出（注意 `Limit` 留在本地，`Remote SQL` 不再带 `LIMIT`）：

```text
ALTER SERVER
                                                                  QUERY PLAN
-----------------------------------------------------------------------------------------------------------------------------------------------
 Limit
   Output: book_id, title, price
   ->  Foreign Scan on ch21.remote_books
         Output: book_id, title, price
         Remote SQL: SELECT book_id, title, price FROM ch21_remote.books_remote WHERE ((price > 100::numeric)) ORDER BY price DESC NULLS FIRST
 Query Identifier: -6556742316056391261
(6 rows)

ALTER SERVER
```

这说明同一个查询在 `use_remote_estimate` 开关下可能得到不同的下推方案。不要盲目开启；应针对关键查询比较 `EXPLAIN (ANALYZE, BUFFERS)` 的规划时间、网络传输和执行时间。

### 21.5.5 postgres_fdw 的安全与运维要点

1. **最小权限**：远端用户只授予需要的 schema USAGE、表 SELECT/INSERT/UPDATE/DELETE 权限，避免使用超级用户或业务主账号。只读报表场景应只给 SELECT。
2. **凭据保护**：用户映射中的密码会存储在数据库目录中（对超级用户/所有者可见）。使用 `.pgpass`、`pg_service.conf`、SSL 客户端证书或外部密钥管理，限制 `pg_user_mappings` 的访问，定期轮换密码。
3. **加密连接**：生产环境应启用 SSL/TLS，并在服务器选项或连接参数中验证远端证书；不要跨公网明文传输。
4. **远端索引与统计**：下推的 `WHERE`/`ORDER BY`/`JOIN` 最终在远端执行，远端必须有合适的索引和统计信息；否则只是把慢查询搬到了远端，还可能拖累远端业务。
5. **避免大结果集**：只选需要的列，尽量下推过滤和 LIMIT；大表全量拉取到本地会消耗网络、本地内存和临时磁盘。必要时用物化视图或 ETL 替代实时 FDW 查询。
6. **DDL 不同步**：在远端修改表结构不会自动更新本地外部表定义。列增删、类型变化、重命名都会导致查询失败或数据错位；变更需通过迁移脚本同步，并检查 `pg_foreign_table` 定义。
7. **连接与超时**：设置合理的 `connect_timeout`、`fetch_size`、`batch_size`；监控远端连接数、长事务和网络延迟。`keep_connections` 可控制会话结束后是否保留缓存连接（具体选项以官方文档为准）。
8. **事务边界**：不要在同一个本地事务里长时间持有多个远端连接；理解无全局 2PC 的限制，跨库写入要有补偿或幂等设计。
9. **备份恢复**：`pg_dump` 会导出外部服务器、用户映射和外部表定义，但不会导出远端数据；恢复时远端库必须可达、用户映射必须可用。敏感密码选项可能随 dump 导出，备份文件要加密和访问控制。
10. **`IMPORT FOREIGN SCHEMA` 的边界**：只导入表/视图等对象定义，不导入约束、索引、触发器、权限或统计信息（`NOT NULL` 等少数属性可能导入，具体以官方文档为准）；导入后应审查列类型和选项。

---

## 21.6 pgvector：向量检索与混合搜索

### 21.6.1 为什么需要向量检索

传统 SQL 擅长精确匹配和结构化过滤：`price > 100`、`category = '数据库'`、`title LIKE '%PostgreSQL%'`。但很多业务问题无法用精确条件表达：

- 用户输入"讲数据库内部原理的书"，如何找到语义相近的书？
- 商品图片、音频、文章段落如何做"相似内容"推荐？
- 大模型应用中的 RAG（检索增强生成），如何从知识库中召回相关片段？

向量检索把文本、图片、音频等通过嵌入模型（embedding model）转换为高维向量，使"语义相近"的对象在向量空间中距离更近。查询时把查询转换为同维度向量，按距离排序取 Top-N。

`pgvector` 是 PostgreSQL 的第三方扩展，提供 `vector`、`halfvec`、`bit`、`sparsevec` 类型、距离操作符和近似最近邻（ANN）索引。它把向量检索和事务、SQL 过滤、权限、备份、连接池放在同一个数据库里，适合中小规模向量检索和混合搜索；超大规模、高并发向量检索仍可能需要专用向量数据库或分布式检索系统。

```mermaid
flowchart LR
    A[文本 / 图片 / 音频] --> B[嵌入模型]
    B --> C["向量 vector(维度)"]
    C --> D[(book_embeddings 表)]
    D --> E{查询方式}
    E -->|无索引| F[精确扫描<br/>顺序计算距离]
    E -->|HNSW / IVFFlat 索引| G[近似最近邻<br/>Top-N 候选]
    H[查询文本] --> I[同一嵌入模型]
    I --> J[查询向量]
    J --> F
    J --> G
    G --> K[结合 SQL 过滤、pg_trgm、FDW 结果]
    F --> K
```

> **版本说明**：`pgvector` 不是 PostgreSQL 核心扩展，需要单独安装（例如通过包管理器或源码编译）。本章实验环境为 pgvector 1.0.0、PostgreSQL 19；不同版本的参数、索引行为和可用类型可能不同，请以所安装版本的官方 README 为准。核心扩展 `pg_trgm`、`postgres_fdw` 随 PostgreSQL  contrib 发布，但版本也随主版本变化。

### 21.6.2 类型、距离操作符与函数

`pgvector` 提供四类向量类型：

| 类型 | 用途 | 元素/维度限制（pgvector 1.0 文档） |
|---|---|---|
| `vector(n)` | 单精度浮点向量，最常用 | 最多 16,000 维 |
| `halfvec(n)` | 半精度浮点向量，节省存储/内存 | 最多 16,000 维 |
| `bit(n)` | 二值向量，常用于二值量化/哈希 | 按位存储，维度上限更高 |
| `sparsevec(n)` | 稀疏向量，只存非零元素 | 最多 16,000 个非零元素 |

距离操作符：

| 操作符 | 距离含义 | 说明 |
|---|---|---|
| `<->` | L2 / 欧氏距离 | 越小越相似 |
| `<#>` | 负内积（negative inner product） | 越小越相似；注意返回负值 |
| `<=>` | 余弦距离 | `1 - cosine_similarity`，越小越相似 |
| `<+>` | L1 / 曼哈顿距离 | 越小越相似 |
| `<~>` | Hamming 距离 | 用于 `bit` 向量 |
| `<%>` | Jaccard 距离 | 用于 `bit` 向量 |

常用函数包括 `vector_dims`、`vector_norm`、`l2_distance`、`cosine_distance`、`inner_product`、`binary_quantize`、`subvector`、`avg(vector)` 等。最常用的还是直接使用距离操作符：

```sql
SELECT '[1,2,3]'::vector(3) AS v,
       vector_dims('[1,2,3]'::vector) AS dims,
       vector_norm('[3,4]'::vector) AS norm,
       '[1,0]'::vector(2) <-> '[0,1]'::vector(2) AS l2,
       '[1,0]'::vector(2) <#> '[1,2]'::vector(2) AS neg_ip,
       '[1,0]'::vector(2) <=> '[0,1]'::vector(2) AS cosine_distance,
       '[1,0]'::vector(2) <+> '[0,1]'::vector(2) AS l1;
```

示例输出：

```text
    v    | dims | norm |         l2         | neg_ip | cosine_distance | l1
---------+------+------+--------------------+--------+-----------------+----
 [1,2,3] |    3 |    5 | 1.4142135623730951 |     -1 |               1 |  2
(1 row)
```

`halfvec`、二值量化和稀疏向量：

```sql
SELECT '[1,2,3,4]'::vector(4)::halfvec(4) AS half_v,
       binary_quantize('[1,-2,3,-4]'::vector(4)) AS bits,
       subvector('[1,2,3,4]'::vector(4), 2, 2) AS sub,
       '{1:1,3:2}/5'::sparsevec(5) AS sparse_v;
```

示例输出：

```text
  half_v   | bits |  sub  |  sparse_v
-----------+------+-------+-------------
 [1,2,3,4] | 1010 | [2,3] | {1:1,3:2}/5
(1 row)
```

使用要点：

- **维度必须一致**：`vector(4)` 只能和 `vector(4)` 比较；不同模型产生的向量维度不同，不能直接混用。
- **索引操作符类必须匹配查询操作符**：例如 `vector_cosine_ops` 索引用于 `<=>` 排序，`vector_l2_ops` 用于 `<->`，`vector_ip_ops` 用于 `<#>`。用余弦索引却按 L2 排序，规划器不会使用该索引。
- **`<#>` 返回负内积**：排序时仍然是 `ORDER BY embedding <#> query LIMIT k`，不要误以为"负数越大越相似"。
- **归一化**：如果嵌入向量已做 L2 归一化，余弦距离和内积排序通常一致；但存储前是否归一化要与模型和索引操作符保持一致，避免训练/检索不一致。

### 21.6.3 精确检索：小数据集与基线

先在一个 10 行的演示表上做精确检索，理解 SQL 写法。真实生产中的向量维度通常是 384、768、1024、1536 等，这里用 4 维玩具向量方便手算。

```sql
DROP TABLE IF EXISTS ch21.book_embeddings;
CREATE TABLE ch21.book_embeddings (
    book_id integer PRIMARY KEY REFERENCES shop.books(book_id) ON DELETE CASCADE,
    embedding vector(4) NOT NULL,
    model text NOT NULL DEFAULT 'demo-embedding-v1',
    updated_at timestamptz NOT NULL DEFAULT now()
);

INSERT INTO ch21.book_embeddings (book_id, embedding) VALUES
  (1,  '[0.90, 0.10, 0.80, 0.00]'),
  (2,  '[0.95, 0.10, 0.90, 0.00]'),
  (3,  '[0.85, 0.20, 0.70, 0.00]'),
  (4,  '[0.50, 0.90, 0.20, 0.00]'),
  (5,  '[0.40, 0.95, 0.20, 0.00]'),
  (6,  '[0.30, 0.85, 0.30, 0.00]'),
  (11, '[0.00, 0.00, 0.90, 0.10]'),
  (22, '[0.10, 0.00, 0.00, 0.95]'),
  (19, '[0.00, 0.00, 0.10, 0.90]'),
  (20, '[0.10, 0.10, 0.80, 0.30]');

SELECT b.book_id, b.title,
       round((e.embedding <=> '[0.95, 0.05, 0.90, 0.00]'::vector)::numeric, 3) AS cosine_dist,
       round((e.embedding <-> '[0.95, 0.05, 0.90, 0.00]'::vector)::numeric, 3) AS l2_dist
FROM ch21.book_embeddings e
JOIN shop.books b USING (book_id)
ORDER BY e.embedding <=> '[0.95, 0.05, 0.90, 0.00]'::vector
LIMIT 5;
```

示例输出：

```text
CREATE TABLE
INSERT 0 10
 book_id |        title        | cosine_dist | l2_dist
---------+---------------------+-------------+---------
       2 | PostgreSQL 内核笔记 |       0.001 |   0.050
       1 | SQL 进阶之路        |       0.001 |   0.122
       3 | 数据库设计实战      |       0.012 |   0.269
      20 | 星星为什么会发光    |       0.277 |   0.908
      11 | 中国近代史十二讲    |       0.317 |   0.957
(5 rows)
```

这里没有向量索引，规划器会对 10 行做顺序扫描并精确计算距离。小表、低延迟要求不高的场景，精确扫描完全够用，结果稳定、召回率 100%。向量索引是近似检索，会引入构建成本、内存占用和召回率问题；**不要为了"用上索引"而给几十行的小表建 ANN 索引**。

表结构中的 `model` 和 `updated_at` 很重要：生产中应记录嵌入模型名称/版本、向量维度、是否归一化、生成时间。更换模型后旧向量与新查询向量不在同一空间，必须重新生成全部向量，不能只更新一部分。

### 21.6.4 HNSW 索引：高质量近似最近邻

HNSW（Hierarchical Navigable Small World）是一种基于图的近似最近邻索引。它通过多层图结构在查询时快速导航到邻近区域，通常有较好的召回率和查询性能，但索引构建较慢、占用内存较多。

为了观察索引效果，我们创建 20,000 行 8 维合成向量，并建立余弦距离 HNSW 索引：

```sql
DROP TABLE IF EXISTS ch21.vector_items;
CREATE TABLE ch21.vector_items (
    id integer PRIMARY KEY,
    embedding vector(8) NOT NULL
);

INSERT INTO ch21.vector_items (id, embedding)
SELECT g, ARRAY[
  (g % 101)::real / 101,
  ((g * 7) % 101)::real / 101,
  ((g * 13) % 101)::real / 101,
  ((g * 17) % 101)::real / 101,
  ((g * 23) % 101)::real / 101,
  ((g * 29) % 101)::real / 101,
  ((g * 31) % 101)::real / 101,
  ((g * 37) % 101)::real / 101
]::vector(8)
FROM generate_series(1, 20000) AS g;

ANALYZE ch21.vector_items;

CREATE INDEX vector_items_hnsw_idx
  ON ch21.vector_items USING hnsw (embedding vector_cosine_ops)
  WITH (m = 16, ef_construction = 64);

ANALYZE ch21.vector_items;
```

执行查询计划：

```sql
EXPLAIN (ANALYZE, BUFFERS, COSTS OFF)
SELECT id, embedding
FROM ch21.vector_items
ORDER BY embedding <=> '[0.1,0.2,0.3,0.4,0.5,0.6,0.7,0.8]'::vector(8)
LIMIT 5;
```

示例输出（耗时随硬件和索引构建而变化）：

```text
                                                QUERY PLAN
-----------------------------------------------------------------------------------------------------------
 Limit (actual time=0.187..0.197 rows=5.00 loops=1)
   Buffers: shared hit=160 dirtied=1 written=1
   ->  Index Scan using vector_items_hnsw_idx on vector_items (actual time=0.187..0.196 rows=5.00 loops=1)
         Order By: (embedding <=> '[0.1,0.2,0.3,0.4,0.5,0.6,0.7,0.8]'::vector(8))
         Index Searches: 1
         Buffers: shared hit=160 dirtied=1 written=1
 Planning:
   Buffers: shared hit=42
 Planning Time: 0.115 ms
 Execution Time: 0.214 ms
(10 rows)
```

查询结果：

```sql
SELECT id, round((embedding <=> '[0.1,0.2,0.3,0.4,0.5,0.6,0.7,0.8]'::vector(8))::numeric, 4) AS dist
FROM ch21.vector_items
ORDER BY embedding <=> '[0.1,0.2,0.3,0.4,0.5,0.6,0.7,0.8]'::vector(8)
LIMIT 5;
```

示例输出：

```text
  id   |  dist
-------+--------
 13738 | 0.0027
 13333 | 0.0027
 13131 | 0.0027
 11616 | 0.0027
 11112 | 0.0027
(5 rows)
```

HNSW 的关键参数：

- `m`：每个节点的最大连接数，默认 16。越大召回率通常越高，但索引更大、构建更慢。
- `ef_construction`：构建时的候选队列大小，默认 64。越大构建越慢、索引质量通常越好。
- `hnsw.ef_search`：查询时的候选队列大小，默认 40。越大召回率通常越高、查询越慢；可以在会话或事务中调整。
- `hnsw.iterative_scan`：pgvector 1.0 默认 `strict_order`，在带过滤条件时继续扫描以尽量保持顺序/召回；不同版本行为可能变化。
- `hnsw.max_scan_tuples`、`hnsw.scan_mem_multiplier`：限制迭代扫描的行数和内存。

HNSW 索引应**先导入数据再建索引**（或在低峰期维护），构建时消耗 `maintenance_work_mem` 和临时磁盘；频繁更新/删除会导致图结构退化和膨胀，必要时 `REINDEX`。索引扫描返回的是近似结果，ID 和距离可能随构建、参数、数据变化而不同，不能把示例 ID 当成稳定契约。

### 21.6.5 IVFFlat 索引：倒排列表与探测

IVFFlat（Inverted File with Flat vectors）把向量聚类成 `lists` 个倒排列表，查询时只探测部分列表（`probes`），在候选列表中计算距离。它构建比 HNSW 快、内存占用通常更小，但召回率对 `lists`、`probes` 和数据分布更敏感。

删除 HNSW 索引，建立 `lists = 50` 的 IVFFlat 索引：

```sql
DROP INDEX ch21.vector_items_hnsw_idx;

CREATE INDEX vector_items_ivf_idx
  ON ch21.vector_items USING ivfflat (embedding vector_cosine_ops)
  WITH (lists = 50);

ANALYZE ch21.vector_items;
```

查询计划与结果：

```sql
EXPLAIN (ANALYZE, BUFFERS, COSTS OFF)
SELECT id, embedding
FROM ch21.vector_items
ORDER BY embedding <=> '[0.1,0.2,0.3,0.4,0.5,0.6,0.7,0.8]'::vector(8)
LIMIT 5;

SELECT id, round((embedding <=> '[0.1,0.2,0.3,0.4,0.5,0.6,0.7,0.8]'::vector(8))::numeric, 4) AS dist
FROM ch21.vector_items
ORDER BY embedding <=> '[0.1,0.2,0.3,0.4,0.5,0.6,0.7,0.8]'::vector(8)
LIMIT 5;
```

示例输出：

```text
                                                QUERY PLAN
----------------------------------------------------------------------------------------------------------
 Limit (actual time=0.118..0.127 rows=5.00 loops=1)
   Buffers: shared hit=38
   ->  Index Scan using vector_items_ivf_idx on vector_items (actual time=0.118..0.126 rows=5.00 loops=1)
         Order By: (embedding <=> '[0.1,0.2,0.3,0.4,0.5,0.6,0.7,0.8]'::vector(8))
         Index Searches: 1
         Buffers: shared hit=38
 Planning:
   Buffers: shared hit=42
 Planning Time: 0.130 ms
 Execution Time: 0.145 ms
(10 rows)

  id   |  dist
-------+--------
 19090 | 0.0027
  7374 | 0.0027
  3738 | 0.0027
  1718 | 0.0027
   809 | 0.0027
(5 rows)
```

IVFFlat 的关键点：

- `lists`：倒排列表数量。数据量越大通常需要更多列表；`lists` 太小会导致每个列表过大、查询变慢，太大则训练/探测成本增加、召回率下降。常见经验是 `lists ≈ rows / 1000`（小数据量或高召回场景需实测调整，不是硬规则）。
- `ivfflat.probes`：查询探测的列表数。默认 `-1`，由扩展自动选择（以官方文档为准）；增大 `probes` 提高召回率但增加查询成本。可以在会话/事务中 `SET LOCAL ivfflat.probes = 10;`。
- **先有数据再建索引**：IVFFlat 需要训练聚类中心；空表或数据太少时建索引效果差，后续数据分布变化后可能需要 `REINDEX`。
- 近似索引的结果不是确定的；不要依赖示例 ID 顺序做业务断言。

HNSW 与 IVFFlat 的对比：

| 维度 | HNSW | IVFFlat |
|---|---|---|
| 查询性能 | 通常更好，尤其高召回 | 取决于 `lists`/`probes` |
| 召回率 | 通常较高、较稳定 | 对参数和数据分布敏感 |
| 构建速度 | 较慢、内存占用较高 | 通常更快、内存较低 |
| 索引大小 | 通常更大 | 通常更小 |
| 适用场景 | 中小规模、高召回、低延迟 | 大规模、构建资源受限、可接受调参 |

### 21.6.6 GUC 加载、过滤与混合检索

**（1）扩展 GUC 的加载特性**

`hnsw.*` 和 `ivfflat.*` 参数由扩展库注册。在一个全新的数据库会话中，如果还没有加载过 `vector` 扩展的类型/函数，直接 `SHOW hnsw.ef_search` 可能报错：

```text
ERROR:  unrecognized configuration parameter "hnsw.ef_search"
```

先执行一次向量查询或类型转换，让扩展库加载，再查看参数：

```sql
SELECT '[1]'::vector AS loaded;

SHOW hnsw.ef_search;
SHOW ivfflat.probes;
SHOW hnsw.iterative_scan;
SHOW hnsw.max_scan_tuples;
SHOW hnsw.scan_mem_multiplier;
```

示例输出：

```text
 loaded
--------
 [1]
(1 row)

 hnsw.ef_search
----------------
 40
(1 row)

 ivfflat.probes
----------------
 -1
(1 row)

 hnsw.iterative_scan
---------------------
 strict_order
(1 row)

 hnsw.max_scan_tuples
----------------------
 20000
(1 row)

 hnsw.scan_mem_multiplier
--------------------------
 1
(1 row)
```

这也是为什么在连接池、迁移脚本或监控中，不能假设扩展 GUC 在连接建立后立刻可见；应先确认扩展已加载，或在 `postgresql.conf`/连接初始化 SQL 中显式设置。

**（2）带过滤条件的向量检索**

向量检索经常伴随结构化过滤，例如"只看有库存且价格低于 100 的书"。需要注意：

- 如果过滤条件选择性很低（例如只排除 1% 的行），先用向量索引取 Top-N 再过滤，可能丢失结果或返回不足 N 行；
- 如果过滤条件选择性很高（例如只看某个分类），先过滤再精确计算距离可能更合适；
- pgvector 1.0 的 HNSW 迭代扫描可以在过滤时继续扫描索引，但仍有 `max_scan_tuples` 等限制，且 `strict_order` 下可能更慢；召回率与延迟需要实测；
- 对固定过滤条件，可以考虑**部分索引**（partial index）或按租户/分类分区，减少索引规模和过滤成本。

**（3）混合检索：pg_trgm + pgvector + postgres_fdw**

下面把三种扩展组合起来：用 `pg_trgm` 做标题模糊召回，用 `pgvector` 做语义距离排序，用 `postgres_fdw` 从远端库存表取库存。示例数据只有 10 条，重点是展示 SQL 组合方式：

```sql
SELECT b.book_id, b.title, r.stock AS remote_stock,
       round((e.embedding <=> '[0.95,0.05,0.90,0.00]'::vector)::numeric, 3) AS vec_dist,
       round(similarity(b.title, 'PostgreSQL')::numeric, 3) AS trgm_sim
FROM ch21.book_embeddings e
JOIN shop.books b USING (book_id)
JOIN ch21.remote_books r USING (book_id)
WHERE b.title % 'PostgreSQL'
ORDER BY e.embedding <=> '[0.95,0.05,0.90,0.00]'::vector
LIMIT 5;
```

示例输出：

```text
 book_id |        title        | remote_stock | vec_dist | trgm_sim
---------+---------------------+--------------+----------+----------
       2 | PostgreSQL 内核笔记 |           45 |    0.001 |    0.688
(1 row)
```

这个查询的执行路径大致是：

1. `shop.books` 用 `pg_trgm` 条件（如果有 GIN 索引可利用）筛选候选标题；
2. `ch21.book_embeddings` 计算候选书的向量距离并排序；
3. `ch21.remote_books` 通过 `postgres_fdw` 取远端库存；
4. 返回 Top-N。

在真实系统中，如果候选集很大，应先用高选择性条件缩小候选，再计算向量距离；或者反过来，先用 ANN 索引取 Top-K 候选，再用 SQL 过滤和重排。两种顺序的选择取决于过滤选择性、索引、召回要求和延迟预算，必须用真实数据做 `EXPLAIN (ANALYZE, BUFFERS)` 和召回率评估。

### 21.6.7 pgvector 的调优、运维与安全

1. **模型与维度管理**：把 `model`、`dimension`、归一化方式、生成时间写入表或元数据表；模型升级时批量重算并切换，避免新旧向量混用。查询向量必须由同一模型生成。
2. **操作符与索引匹配**：`vector_cosine_ops` 配 `<=>`，`vector_l2_ops` 配 `<->`，`vector_ip_ops` 配 `<#>`；否则索引不会被使用。混合使用多种距离时，需要评估是否建多个索引。
3. **先加载数据再建索引**：ANN 索引构建成本高，批量导入后再建索引通常更快、索引质量更好；构建期间设置合适的 `maintenance_work_mem`，监控磁盘、内存和 WAL。
4. **召回率评估**：建立固定查询集和人工标注，比较 ANN Top-K 与精确扫描 Top-K 的重叠率（recall@K）；不要只看延迟。HNSW 调 `ef_search`、`m`、`ef_construction`；IVFFlat 调 `lists`、`probes`。
5. **过滤与迭代扫描**：带 `WHERE` 的 ANN 查询要验证返回行数、召回率和执行计划；必要时使用部分索引、分区、先过滤后精确排序，或调整 `hnsw.iterative_scan`、`hnsw.max_scan_tuples`。
6. **更新、删除与膨胀**：向量表的 UPDATE/DELETE 会导致索引膨胀和召回率变化；配合 `VACUUM`、`ANALYZE`、`REINDEX CONCURRENTLY`，并监控索引大小和查询延迟。IVFFlat 在数据分布变化后应重新评估聚类中心。
7. **资源与连接**：HNSW 索引常驻内存较多，注意 `shared_buffers`、`work_mem`、`maintenance_work_mem` 和连接池并发；高并发 ANN 查询可能成为 CPU/内存瓶颈，必要时读写分离或使用专用向量库。
8. **安全与隐私**：嵌入向量可能包含敏感信息（原文的语义指纹），备份、日志、导出和权限控制要覆盖向量表；不要把 API Key、模型凭据写入表或 SQL；对多租户场景使用 RLS、schema 隔离或分区，避免跨租户召回。
9. **扩展版本与备份**：`pg_dump` 会导出 `CREATE EXTENSION vector`、向量类型列和索引定义；恢复目标库必须安装兼容版本的 pgvector。升级 pgvector 后应验证索引兼容性和查询结果。
10. **不是万能的**：向量检索不擅长精确条件、数值范围、拼写纠错和结构化过滤；实际系统通常是 `pg_trgm`/全文检索/结构化 SQL/向量检索的混合方案，并用业务规则重排。

---

## 21.7 综合实战：书店的扩展检索与库存联动

### 21.7.1 场景与目标

假设书店系统按业务拆成两个库：

- **主库（pgbook / shop）**：`books`、`categories` 等商品数据，以及 `book_embeddings` 向量表；
- **库存库（ch21_remote）**：`books_remote` 保存远端库存，通过 `postgres_fdw` 映射为 `ch21.remote_books`。

运营后台需要实现"智能找书"：

1. 用户输入关键词（例如 `PostgreSQL`），先用 `pg_trgm` 做标题模糊召回；
2. 对候选书用向量距离做语义排序；
3. 展示远端库存，库存为 0 的不展示；
4. 支持在事务中扣减远端库存，失败则回滚；
5. 用 `pg_stat_statements` 观察查询调用次数、耗时和规范化 SQL。

```mermaid
sequenceDiagram
    participant U as 用户/后台
    participant P as PostgreSQL(pgbook)
    participant G as pg_trgm
    participant V as pgvector
    participant F as postgres_fdw
    participant R as ch21_remote
    U->>P: 查询关键词 + 查询向量
    P->>G: 标题相似度召回候选
    P->>V: 计算向量距离并排序
    P->>F: 读取远端库存
    F->>R: 下推 SQL / 返回库存
    R-->>F: 库存行
    F-->>P: 合并结果
    P-->>U: Top-N 图书 + 库存
    U->>P: 事务扣减库存
    P->>F: UPDATE remote_books
    F->>R: 远端 UPDATE
    alt 业务失败/回滚
        P->>F: ROLLBACK
        F->>R: 远端 ROLLBACK
    end
```

### 21.7.2 混合检索 SQL

```sql
SELECT b.book_id, b.title, r.stock AS remote_stock,
       round(similarity(b.title, 'PostgreSQL')::numeric, 3) AS trgm_sim,
       round((e.embedding <=> '[0.95,0.05,0.90,0.00]'::vector)::numeric, 3) AS vec_dist
FROM ch21.book_embeddings e
JOIN shop.books b USING (book_id)
JOIN ch21.remote_books r USING (book_id)
WHERE b.title % 'PostgreSQL'
  AND r.stock > 0
ORDER BY e.embedding <=> '[0.95,0.05,0.90,0.00]'::vector
LIMIT 5;
```

示例输出：

```text
 book_id |        title        | remote_stock | trgm_sim | vec_dist
---------+---------------------+--------------+----------+----------
       2 | PostgreSQL 内核笔记 |           45 |    0.688 |    0.001
(1 row)
```

这条 SQL 组合了三种能力：

- `%` 是 `pg_trgm` 的相似度操作符，负责召回标题相近的书；
- `<=>` 是 `pgvector` 的余弦距离，负责语义排序；
- `ch21.remote_books` 是 `postgres_fdw` 外部表，负责读取远端库存。

注意执行顺序会影响性能和召回率：如果 `shop.books` 很大，`%` 可能产生大量候选；如果先做 ANN Top-K 再过滤库存，又可能因为过滤掉太多而返回不足。生产环境应建立真实查询集，比较"先过滤再排序"与"先 ANN 再过滤"的召回率、延迟和资源消耗。

### 21.7.3 事务内扣减远端库存与回滚

业务扣减库存必须在事务中完成，并在失败时回滚。下面演示扣减 1 本后回滚，确认远端库存恢复：

```sql
BEGIN;

UPDATE ch21.remote_books
SET stock = stock - 1
WHERE book_id = 2
RETURNING book_id, stock;

ROLLBACK;

SELECT book_id, stock
FROM ch21.remote_books
WHERE book_id = 2;
```

示例输出：

```text
BEGIN
 book_id | stock
---------+-------
       2 |    44
(1 row)

UPDATE 1
ROLLBACK
 book_id | stock
---------+-------
       2 |    45
(1 row)
```

如果这是真实下单流程，应在同一个本地事务里完成本地订单写入和远端库存扣减；但请记住 21.5.3 的结论：**FDW 不提供跨库两阶段提交**。高并发库存扣减还需要：

- 在远端 `UPDATE ... WHERE stock > 0` 中做条件更新，避免超卖；
- 对订单号/幂等键建立唯一约束，支持重试；
- 失败时回滚或补偿，记录对账日志；
- 监控远端锁等待和长事务。

### 21.7.4 可观测性：用 pg_stat_statements 复盘

执行完前面的查询后，可以用 `pg_stat_statements` 查看本章产生的调用次数和耗时：

```sql
SELECT calls, rows,
       round(total_exec_time::numeric, 3) AS total_ms,
       round(mean_exec_time::numeric, 3) AS mean_ms,
       left(query, 60) AS query_sample
FROM pg_stat_statements
WHERE dbid = (SELECT oid FROM pg_database WHERE datname = current_database())
  AND query NOT ILIKE '%pg_stat_statements%'
ORDER BY total_exec_time DESC
LIMIT 5;
```

示例输出（具体数值随执行次数和机器性能变化）：

```text
 calls | rows | total_ms | mean_ms |                        query_sample
-------+------+----------+---------+------------------------------------------------------------
     1 |    1 |    0.050 |   0.050 | SELECT b.book_id, b.title, r.stock AS remote_stock,       +
       |      |          |         |        round((similarity(b.title, 'PostgreSQL')::...
     1 |    1 |    0.028 |   0.028 | SELECT calls, rows,                                        +
       |      |          |         |        round(total_exec_time::numeric, 3) AS total_ms,...
(2 rows)
```

用这条查询可以快速发现：

- 哪条 SQL 调用次数异常多（可能是 N+1 查询或循环调用）；
- 哪条 SQL 平均耗时高（需要 `EXPLAIN (ANALYZE, BUFFERS)` 深入分析）；
- 规范化 SQL 是否按预期合并了同类查询（例如 `$1` 参数化）。

> 提示：`pg_stat_statements` 默认保留的条目数有限（`pg_stat_statements.max`，默认 5000），被淘汰的条目会从视图消失；`stats_reset` 之后统计重新开始。生产环境应结合 APM、慢查询日志和 `pg_stat_activity` 一起使用，不能只看 `pg_stat_statements`。

### 21.7.5 生产落地检查清单

- [ ] 扩展版本、PostgreSQL 版本、pgvector 版本已记录在 CMDB/README；
- [ ] `shared_preload_libraries` 已配置 `pg_stat_statements`，并验证重启后生效；
- [ ] 每个数据库都执行了 `CREATE EXTENSION`，或通过迁移工具统一管理；
- [ ] `pg_trgm` 索引使用 `GIN` 还是 `GiST` 有压测结论；阈值有业务评估；
- [ ] `postgres_fdw` 远端使用最小权限账号，SSL 开启，密码不落盘到代码；
- [ ] 关键 FDW 查询用 `EXPLAIN (VERBOSE)` 确认下推，远端有对应索引和统计信息；
- [ ] 跨库写入有幂等/补偿设计，不依赖 FDW 全局原子性；
- [ ] 向量模型、维度、归一化方式、距离操作符和索引 opclass 一致；
- [ ] ANN 索引有召回率评估（recall@K）和延迟监控，过滤查询验证返回行数；
- [ ] 向量表、外部表、扩展对象的权限、备份、恢复演练已覆盖；
- [ ] 慢查询、锁等待、连接数、索引膨胀有监控和告警。

---

## 21.8 常见误区与排错

### 误区 1：`CREATE EXTENSION` 后所有会话立即生效

**不对。** `pg_stat_statements` 需要在 `postgresql.conf` 的 `shared_preload_libraries` 中预加载并重启；`CREATE EXTENSION` 只是创建视图和函数。`pgvector` 的 `hnsw.*`/`ivfflat.*` 参数在扩展库加载后才可见；新会话直接 `SHOW hnsw.ef_search` 可能报 "unrecognized configuration parameter"。`postgres_fdw` 的扩展对象创建后即可用，但连接是会话级缓存。

### 误区 2：`pg_stat_statements` 的 `queryid` 永远稳定

**不对。** `queryid` 是规范化 SQL 的哈希，跨大版本、扩展升级或规范化规则变化时可能变化；不同数据库里相同 SQL 的 `queryid` 可能相同，但统计是按 `dbid`/`userid` 分开的。不要用它做长期业务主键；做容量分析时应同时看规范化 SQL 文本。

### 误区 3：`pg_trgm` 可以做中文分词/语义搜索

**不对。** `pg_trgm` 是字符三元组相似度，适合拼写错误、短文本模糊匹配；它不理解词义、词序和中文分词。中文分词、同义词、拼音、语义搜索需要 `zhparser`/`pg_jieba`、全文检索、向量检索或外部搜索引擎组合。`%` 的默认阈值 0.3 也不适合所有语言和业务，需按数据评估。

### 误区 4：`postgres_fdw` 是分布式数据库

**不对。** 它没有全局事务、全局快照、全局锁、跨库 2PC 和自动 DDL 同步。它适合联邦查询、报表、迁移过渡，不适合作为强一致分布式事务的替代品。跨库写入要设计幂等、补偿、对账；跨库 JOIN 要注意网络传输和远端负载。

### 误区 5：FDW 建了外部表就会自动下推

**不对。** 下推受函数 volatility、类型、collation、连接条件、服务器是否相同、成本估算等影响。用 `EXPLAIN (VERBOSE, COSTS OFF)` 看 `Remote SQL`；如果过滤/排序/连接没有出现在 `Remote SQL`，就要分析原因。`use_remote_estimate` 可能改变下推方案，但会增加规划往返，需实测。

### 误区 6：pgvector 建了索引就一定更快、更准

**不对。** 小表精确扫描可能更快；ANN 索引是近似检索，召回率受参数、数据分布、过滤条件影响；索引构建需要时间和内存；维度/操作符类不匹配时索引根本不会被使用。用 `EXPLAIN (ANALYZE, BUFFERS)` 确认索引被使用，并用 recall@K 评估召回率。

### 误区 7：向量维度/模型可以随意混用

**不对。** 不同模型、不同维度、是否归一化不同，向量空间不可比。更换模型必须全量重算，并在表里记录模型版本；查询向量必须由同一模型生成。把不同模型的向量放在同一列里做距离计算，结果没有语义意义。

### 误区 8：扩展版本等于 PostgreSQL 版本

**不对。** `pg_stat_statements`、`pg_trgm`、`postgres_fdw` 随 contrib 发布，版本通常与主版本匹配；`pgvector` 是独立项目，版本独立于 PostgreSQL。升级 PostgreSQL 大版本时，要同时检查扩展兼容性和 `ALTER EXTENSION ... UPDATE`。`pg_dump`/`pg_restore` 恢复时目标库必须安装相应扩展。

### 误区 9：`DROP EXTENSION ... CASCADE` 只是删扩展

**不对。** `CASCADE` 会删除依赖该扩展的列、索引、视图、函数等对象。生产环境删除扩展前必须检查依赖（`pg_depend`、`pg_indexes`、`pg_attribute`），先备份，再在维护窗口操作。清理实验对象时优先 `DROP SCHEMA ... CASCADE`，并确认不会影响业务 schema。

### 误区 10：把密码/密钥写进外部服务器选项或 SQL

**不对。** 外部服务器选项、用户映射、SQL 脚本、备份文件都可能泄露凭据。使用 `.pgpass`、`pg_service.conf`、SSL 证书、密钥管理服务；限制 `pg_user_mappings` 访问；不要把 API Key、数据库密码提交到版本库或写入文档。

---

## 21.9 练习

### 练习 1：用 pg_trgm 找相似书名

查询与 `Python 数据分析` 最相似的 5 本书，显示书名和相似度（保留 3 位小数）。

```sql
SELECT title, round(similarity(title, 'Python 数据分析')::numeric, 3) AS sim
FROM shop.books
ORDER BY sim DESC, title
LIMIT 5;
```

示例输出：

```text
        title        |  sim
---------------------+-------
 Python 数据分析手册 | 0.733
 数据可视化入门      | 0.111
 数据库设计实战      | 0.111
 数字时代的消费      | 0.053
 PostgreSQL 内核笔记 | 0.037
(5 rows)
```

### 练习 2：halfvec 距离与索引类型

计算 `[1,2,3]` 与 `[1,2,4]` 的 halfvec 余弦距离，并创建 `ch21.ex_halfvec` 表，插入 `[1,2,3]`、`[2,3,4]`，按与 `[1,2,3]` 的距离排序。

```sql
SELECT '[1,2,3]'::halfvec(3) <=> '[1,2,4]'::halfvec(3) AS halfvec_dist;

DROP TABLE IF EXISTS ch21.ex_halfvec;
CREATE TABLE ch21.ex_halfvec (
    id integer PRIMARY KEY,
    v halfvec(3) NOT NULL
);
INSERT INTO ch21.ex_halfvec VALUES (1, '[1,2,3]'), (2, '[2,3,4]');

SELECT id, round((v <=> '[1,2,3]'::halfvec(3))::numeric, 3) AS dist
FROM ch21.ex_halfvec
ORDER BY dist, id;
```

示例输出：

```text
     halfvec_dist
----------------------
 0.00853986601633272
(1 row)

 id | dist
----+-------
  1 | 0.000
  2 | 0.007
(2 rows)
```

### 练习 3：FDW 聚合下推与远端统计

通过 `ch21.remote_books` 和 `ch21.categories_remote` 统计每个分类的图书数量与平均价格，取数量最多的 5 个分类。

```sql
SELECT c.name, count(*) AS books, round(avg(b.price), 2) AS avg_price
FROM ch21.remote_books b
JOIN ch21.categories_remote c USING (category_id)
GROUP BY c.name
ORDER BY books DESC, c.name
LIMIT 5;
```

示例输出：

```text
   name   | books | avg_price
----------+-------+-----------
 编程语言 |     6 |    100.50
 人工智能 |     3 |    100.33
 小说     |     3 |     59.67
 数据库   |     3 |     98.67
 经济     |     3 |     71.67
(5 rows)
```

进一步思考：用 `EXPLAIN (VERBOSE, COSTS OFF)` 查看聚合是否下推到远端；如果远端表没有 `ANALYZE`，本地估算是否准确？PG19 的 `import_stats` 如何帮助？

### 练习 4：查看向量索引定义

列出 `ch21.vector_items` 上的索引定义，说明哪个索引支持 `<=>` 余弦距离查询。

```sql
SELECT indexname, indexdef
FROM pg_indexes
WHERE schemaname = 'ch21' AND tablename = 'vector_items'
ORDER BY indexname;
```

示例输出：

```text
      indexname       |                                                       indexdef
----------------------+----------------------------------------------------------------------------------------------------------------------
 vector_items_ivf_idx | CREATE INDEX vector_items_ivf_idx ON ch21.vector_items USING ivfflat (embedding vector_cosine_ops) WITH (lists='50')
 vector_items_pkey    | CREATE UNIQUE INDEX vector_items_pkey ON ch21.vector_items USING btree (id)
(2 rows)
```

`vector_items_ivf_idx` 使用 `vector_cosine_ops`，与查询中的 `<=>` 操作符匹配；主键索引用于 `id` 等值/范围查询，不用于向量排序。

### 练习 5：从 pg_stat_statements 找规范化查询

查询 `pg_stat_statements` 中针对 `shop.books` 价格过滤的规范化 SQL，显示调用次数、返回行数和平均执行时间。

```sql
-- 先执行三次不同价格阈值的查询，制造可观察的统计
SELECT count(*) FROM shop.books WHERE price > 50;
SELECT count(*) FROM shop.books WHERE price > 60;
SELECT count(*) FROM shop.books WHERE price > 70;

SELECT query, calls, rows, round(mean_exec_time::numeric, 3) AS mean_ms
FROM pg_stat_statements
WHERE query LIKE '%shop.books%price > $1%'
ORDER BY calls DESC
LIMIT 3;
```

示例输出（耗时随机器变化）：

```text
                      query                       | calls | rows | mean_ms
--------------------------------------------------+-------+------+---------
 SELECT count(*) FROM shop.books WHERE price > $1 |     3 |    3 |   0.011
(1 row)
```

三条不同价格的 `count(*)` 被规范化为同一条 `$1` 查询，`calls = 3`、`rows = 3`（每次查询返回 1 行）；这说明 `pg_stat_statements` 按规范化 SQL 聚合，而不是按字面值分组。

---

## 21.10 清理

本章实验对象都位于 `ch21`、`ch21_remote` schema 和 `ch21_loopback` 外部服务器中。清理时按依赖顺序删除：

```sql
DROP SCHEMA IF EXISTS ch21 CASCADE;
DROP SCHEMA IF EXISTS ch21_remote CASCADE;
DROP SERVER IF EXISTS ch21_loopback CASCADE;

SELECT count(*) AS leftover_schemas
FROM pg_namespace
WHERE nspname IN ('ch21', 'ch21_remote');

SELECT count(*) AS leftover_servers
FROM pg_foreign_server
WHERE srvname = 'ch21_loopback';
```

示例输出：

```text
DROP SCHEMA
DROP SCHEMA
DROP SERVER
 leftover_schemas
------------------
                0
(1 row)

 leftover_servers
------------------
                0
(1 row)
```

本章安装的扩展 `pg_stat_statements`、`pg_trgm`、`postgres_fdw`、`vector` 保留在 `shop` schema 中，供后续章节和练习使用。如果确实要卸载扩展，应先检查依赖并备份，然后在维护窗口执行（不要在验证脚本中执行）：

```text
DROP EXTENSION vector;
DROP EXTENSION postgres_fdw;
DROP EXTENSION pg_trgm;
-- pg_stat_statements 还需要从 shared_preload_libraries 移除并重启
DROP EXTENSION pg_stat_statements;
```

> **警告**：`DROP EXTENSION ... CASCADE` 会删除依赖对象；不要在生产库随意执行。`DROP SCHEMA ... CASCADE` 也会删除该 schema 下的所有表、视图、函数、索引和外部表，清理前确认 schema 没有业务对象。

---

## 21.11 本章小结

本章围绕 PostgreSQL 的扩展生态，完成了四个常用扩展的从入门到实战：

| 扩展 | 解决的问题 | 本章实验 | 关键注意点 |
|---|---|---|---|
| `pg_stat_statements` | SQL 性能观测与规范化统计 | 查询统计、reset、prepared statement 计划统计、`track_planning` | 需 `shared_preload_libraries` + 重启；统计按数据库/用户隔离；`queryid` 不保证跨版本稳定 |
| `pg_trgm` | 模糊匹配、相似度排序、`LIKE` 加速 | GIN/GiST 索引对比、阈值、中文/英文相似度 | 不是中文分词；阈值与选择性决定索引效果；GIN 与 GiST 取舍 |
| `postgres_fdw` | 跨库查询、写入、联邦查询 | 下推验证、DML/ROLLBACK、连接管理、`import_stats`、`use_remote_estimate` | 不是分布式数据库；无全局 2PC；DDL 不同步；远端权限/统计/索引 |
| `pgvector` | 向量存储、ANN 检索、混合搜索 | 类型/距离、精确检索、HNSW、IVFFlat、GUC、混合查询 | 近似结果；维度/模型/操作符类匹配；过滤召回；索引维护与资源 |

**版本与兼容性提示**：

- 本章以 PostgreSQL 19.0 和 pgvector 1.0.0 验证。`pg_stat_statements`、`pg_trgm`、`postgres_fdw` 属于 PostgreSQL contrib，版本随主版本变化；`pgvector` 是独立扩展，需单独安装并检查与 PostgreSQL 主版本的兼容性。
- `postgres_fdw` 的 `import_stats` 表选项是 PG19 新增特性；旧版本不可用。`pg_stat_statements` 的 `generic_plan_calls`/`custom_plan_calls`、`pg_stat_statements_reset(minmax_only)` 等字段/参数请以对应版本的官方文档为准。
- `pgvector` 1.0 的 HNSW 迭代扫描、`hnsw.iterative_scan` 等行为和参数在不同版本可能变化；升级扩展前应阅读 release notes 并回归召回率/延迟测试。
- 扩展的安装、升级、备份恢复、权限和卸载都应按生产变更管理执行；不要假设开发环境的扩展版本、配置和数据规模与生产一致。

**核心结论**：

1. 先理解问题，再选扩展：结构化查询用 SQL/索引，模糊匹配用 `pg_trgm`/全文检索，语义相似用向量检索，跨库访问用 FDW；不要用向量检索替代精确条件。
2. 扩展不是"装了就生效"：预加载、重启、schema、版本、权限、统计信息、备份恢复都要纳入运维。
3. 性能优化以测量为准：`EXPLAIN (ANALYZE, BUFFERS)`、`pg_stat_statements`、召回率评估、真实数据分布和压测缺一不可。
4. 安全边界要清晰：FDW 凭据、远端权限、向量数据隐私、扩展安装权限和 `DROP ... CASCADE` 风险都需要治理。
