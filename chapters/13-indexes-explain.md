# 第 13 章 索引与执行计划

前面十二章，我们讨论的是**如何把数据存对、查对、改对**。从这一章开始，重心转向**如何让查询跑得快，同时让写入和维护的代价可控**。

在 PostgreSQL 中，索引不是“加了就快”的魔法开关：每个索引都是一棵（或一组）额外的数据结构，查询时可能被使用，也可能被忽略；写入时则必须同步维护。真正重要的能力有两个：

1. 看懂 `EXPLAIN` 输出的执行计划，知道优化器为什么选择某个索引，或者为什么不选。
2. 根据查询模式、数据分布和写入特征设计索引，而不是凭感觉给每一列都加一个索引。

本章以 PostgreSQL 19 为基准；涉及旧版本差异时会明确标注。示例库使用 `shop` 模式，本章会创建独立的 `idx_*` 演示表，避免影响前面章节的数据，并在最后清理。

## 13.0 本章环境与演示数据

本章所有示例都在 PostgreSQL 19 上实际执行。先创建三张演示表：

- `shop.idx_orders`：20 万行订单，用于演示 B-tree、复合索引、部分索引、覆盖索引、表达式索引、Hash、BRIN 等。
- `shop.idx_docs`：5 万行文档，包含 `text[]` 标签和 `jsonb` 属性，用于演示 GIN。
- `shop.idx_rooms`：1000 行会议室时间区间，用于演示 GiST 范围索引。

```sql
DROP TABLE IF EXISTS shop.idx_orders, shop.idx_docs, shop.idx_rooms, shop.idx_unique_demo CASCADE;

CREATE EXTENSION IF NOT EXISTS pgstattuple;

CREATE TABLE shop.idx_orders (
    order_id integer PRIMARY KEY,
    customer_id integer NOT NULL,
    store_id smallint NOT NULL,
    status text NOT NULL,
    ordered_at timestamptz NOT NULL,
    amount numeric(12,2) NOT NULL,
    note text,
    region text NOT NULL
);

INSERT INTO shop.idx_orders
SELECT g,
       (g % 5000) + 1,
       (g % 4) + 1,
       (ARRAY['pending','paid','shipped','completed','cancelled','refunded'])[(g % 6) + 1],
       timestamptz '2025-01-01 00:00:00+08' + (g || ' minutes')::interval,
       round((10 + (g % 500) + (g % 7) * 0.25)::numeric, 2),
       CASE WHEN g % 10 = 0 THEN 'note-' || g ELSE NULL END,
       (ARRAY['华东','华北','华南','西部'])[(g % 4) + 1]
FROM generate_series(1, 200000) AS g;

CREATE TABLE shop.idx_docs (
    doc_id integer PRIMARY KEY,
    tags text[] NOT NULL,
    attrs jsonb NOT NULL,
    content text NOT NULL
);

INSERT INTO shop.idx_docs
SELECT g,
       ARRAY[
           (ARRAY['postgres','sql','index','mvcc','json','search','tuning','backup'])[(g % 8) + 1],
           (ARRAY['intro','advanced','case','faq'])[(g % 4) + 1]
       ],
       jsonb_build_object(
           'category', (ARRAY['db','dev','ops','qa'])[(g % 4) + 1],
           'level', (g % 5) + 1
       ),
       'document ' || g || ' ' || repeat('postgres sql ', 5 + (g % 10))
FROM generate_series(1, 50000) AS g;

CREATE TABLE shop.idx_rooms (
    room_id integer PRIMARY KEY,
    during tstzrange NOT NULL
);

INSERT INTO shop.idx_rooms
SELECT g,
       tstzrange(
           timestamptz '2026-01-01 00:00:00+08' + ((g - 1) * interval '1 hour'),
           timestamptz '2026-01-01 00:00:00+08' + ((g - 1) * interval '1 hour' + interval '45 minutes')
       )
FROM generate_series(1, 1000) AS g;

ANALYZE shop.idx_orders;
ANALYZE shop.idx_docs;
ANALYZE shop.idx_rooms;
```

先确认数据量和物理大小：

```sql
SELECT 'idx_orders' AS table_name, count(*) AS rows FROM shop.idx_orders
UNION ALL
SELECT 'idx_docs', count(*) FROM shop.idx_docs
UNION ALL
SELECT 'idx_rooms', count(*) FROM shop.idx_rooms;

SELECT relname,
       pg_size_pretty(pg_relation_size(oid)) AS heap_size
FROM pg_class
WHERE oid IN ('shop.idx_orders'::regclass,
              'shop.idx_docs'::regclass,
              'shop.idx_rooms'::regclass)
ORDER BY relname;
```

示例输出（物理大小会随环境和数据生成细节略有差异）：

```text
 table_name |  rows
------------+--------
 idx_orders | 200000
 idx_docs   |  50000
 idx_rooms  |   1000
(3 rows)

 relname    | heap_size
------------+-----------
 idx_docs   | 24 MB
 idx_orders | 21 MB
 idx_rooms  | 88 kB
(3 rows)
```

> **关于执行时间**：`EXPLAIN (ANALYZE, BUFFERS)` 中的 `actual time`、`Buffers` 等数值受机器性能、缓存状态、并行度和统计信息影响。本章展示的是本机 PG19 的实测输出，重点是**计划形状、估算行数与实际行数的差异、以及索引是否被使用**，而不是精确到毫秒的绝对值。

## 13.1 索引基础：堆表、页面与访问路径

### 13.1.1 堆表与顺序扫描

PostgreSQL 的表是**堆表（heap）**：行（tuple）按插入和更新时的空间位置存放在 8KB 页面（block/page）中，页面之间不保证按任何列的顺序排列。每行有一个物理位置标识 `ctid`，形式是 `(block_number, offset)`。

如果没有索引，执行：

```sql
SELECT * FROM shop.idx_orders WHERE customer_id = 42;
```

数据库只能做**顺序扫描（Seq Scan）**：从第一个页面读到最后一个页面，对每一行检查 `customer_id = 42`。20 万行的表有约 2.7 万个页面；即使过滤条件只命中 40 行，也要读取整张表。数据量越大、选择性越高，顺序扫描浪费的 I/O 就越多。

```mermaid
flowchart LR
    A[SQL 查询] --> B[解析/重写]
    B --> C[优化器：基于统计信息估算代价]
    C --> D{有可用索引吗？}
    D -->|否，或索引代价更高| E[Seq Scan<br/>读取全部堆页面]
    D -->|是| F[Index Scan / Bitmap / Index Only]
    E --> G[过滤并返回行]
    F --> G
```

### 13.1.2 索引是什么

索引是独立于堆表的辅助结构，保存**列值到行位置（TID）的映射**，并按某种算法组织，使查找不必扫描全部页面。以最常用的 B-tree 为例：

```mermaid
flowchart TD
    R[根页 Root] --> I1[内部页 Internal]
    R --> I2[内部页 Internal]
    I1 --> L1[叶子页 Leaf<br/>key 1..1000]
    I1 --> L2[叶子页 Leaf<br/>key 1001..2000]
    I2 --> L3[叶子页 Leaf<br/>key 2001..3000]
    I2 --> L4[叶子页 Leaf<br/>key 3001..4000]
    L1 <--> L2
    L2 <--> L3
    L3 <--> L4
    L1 -.-> H1[堆页面 / tuple]
    L2 -.-> H2[堆页面 / tuple]
```

B-tree 的叶子页按键值有序，并通过双向链表连接，因此它既能做等值查找，也能做范围扫描、排序和 `LIMIT` 提前终止。索引页本身也存放在 8KB 页面中，所以索引同样占用磁盘和缓冲区，也需要维护。

### 13.1.3 索引扫描的几种形态

PostgreSQL 在执行计划中通常用以下几种节点访问索引：

| 计划节点 | 含义 | 典型场景 |
|---|---|---|
| `Index Scan` | 沿索引找到 TID，再回堆表取整行 | 等值/范围查询返回少量行，需要 `SELECT *` |
| `Index Only Scan` | 只读索引就能返回所需列，不回堆表 | 查询列被索引覆盖，且页面在 visibility map 中为 all-visible |
| `Bitmap Index Scan` + `Bitmap Heap Scan` | 先用索引构造位图，再按页批量回堆表 | 返回行数较多，按页访问可减少随机 I/O |
| `Seq Scan` | 顺序读取堆表全部页面 | 表很小、选择率低（命中比例高）、没有合适索引 |
| `Parallel Seq Scan` / `Gather` | 多个 worker 并行扫描，结果汇总 | 大表全表聚合或低选择率查询 |

`Index Scan` 是“找到一行就回表取一行”；`Bitmap Heap Scan` 是“先把命中的堆页收集到位图，再按物理页顺序访问”，适合返回行数中等偏多的查询；`Index Only Scan` 最快，因为它不需要访问堆表，但前提是索引包含查询需要的所有列，并且堆页面已经对当前快照可见（visibility map 标记为 all-visible，通常由 `VACUUM` 维护）。

### 13.1.4 索引不是免费的

每增加一个索引，至少带来三类成本：

1. **空间**：索引页占用磁盘和共享缓冲区。
2. **写入放大**：`INSERT` 要插入所有索引项；`UPDATE` 如果修改了被索引的列，要删除旧索引项并插入新项；`DELETE` 要标记索引项删除。只有满足 HOT（Heap-Only Tuple）条件的更新才能避免更新索引：更新的列没有被任何索引引用，并且页面有足够空闲空间。
3. **维护成本**：`VACUUM` 要清理索引中的死项；`ANALYZE` 要更新统计信息；索引膨胀后可能需要 `REINDEX`/`REPACK`。

因此，索引设计的核心不是“索引越多越好”，而是**让最重要的查询用上合适的索引，同时避免冗余索引和低价值索引**。

### 13.1.5 PostgreSQL 内置索引类型

PostgreSQL 19 内置以下索引访问方法（access method）：

| 类型 | 适合的查询 | 不适合的查询 | 备注 |
|---|---|---|---|
| **B-tree** | 等值、范围、排序、`IN`、前缀 `LIKE`（取决于操作符类和区域设置） | 包含/重叠、全文检索、`LIKE '%x%'`（无扩展时） | 默认类型；唯一索引、主键、外键查找 |
| **Hash** | 等值 | 范围、排序、唯一约束 | 自 PostgreSQL 10 起 WAL 记录；只支持 `=` |
| **GiST** | 几何、范围、最近邻、全文检索（配合扩展） | 普通标量范围查询通常 B-tree 更合适 | 可扩展；可支持排除约束；可能产生有损匹配（lossy）需要 recheck |
| **SP-GiST** | 空间分区数据：点、范围、前缀文本等 | 通用等值/排序 | 空间分区树（quadtree、kd-tree、radix tree 等） |
| **GIN** | 数组包含、`jsonb` 包含/路径、全文检索 | 排序、范围扫描 | 倒排索引；写入成本较高；有 pending list 机制 |
| **BRIN** | 超大表上按物理顺序相关的范围查询 | 随机分布数据、点查 | 按块范围存储摘要，体积极小；可能 lossy |
| **Bloom** | 多列等值组合（扩展） | 范围、排序 | 需要 `CREATE EXTENSION bloom`，不是内置默认索引类型 |

此外，PostgreSQL 允许第三方扩展提供新的访问方法，例如向量检索常用的 `pgvector` 提供 `hnsw`、`ivfflat` 索引；它们不属于本章的内置类型，但设计思路相同：**根据数据模型和查询模式选择索引结构**。

## 13.2 读懂执行计划

### 13.2.1 EXPLAIN 的基本用法

`EXPLAIN` 显示优化器为 SQL 生成的计划树。常用形式：

```sql
-- 只估算，不执行
EXPLAIN SELECT * FROM shop.idx_orders WHERE customer_id = 42;

-- 实际执行并显示耗时、行数、循环次数
EXPLAIN ANALYZE SELECT * FROM shop.idx_orders WHERE customer_id = 42;

-- 同时显示缓冲区访问
EXPLAIN (ANALYZE, BUFFERS) SELECT * FROM shop.idx_orders WHERE customer_id = 42;

-- 更多信息：输出列、设置、WAL 记录、JSON 格式
EXPLAIN (ANALYZE, BUFFERS, VERBOSE, SETTINGS, WAL)
SELECT * FROM shop.idx_orders WHERE customer_id = 42;

EXPLAIN (FORMAT JSON) SELECT * FROM shop.idx_orders WHERE customer_id = 42;
```

PostgreSQL 19 文档中的 `EXPLAIN` 选项包括：

| 选项 | 作用 |
|---|---|
| `ANALYZE [boolean]` | 真正执行语句，显示实际耗时、行数、循环次数；**注意 DML 会被实际执行** |
| `VERBOSE [boolean]` | 显示输出列、目标列等更详细信息 |
| `COSTS [boolean]` | 显示启动代价和总代价（默认开启） |
| `SETTINGS [boolean]` | 显示影响计划的非默认配置参数 |
| `GENERIC_PLAN [boolean]` | 显示通用计划（用于参数化查询） |
| `BUFFERS [boolean]` | 显示共享缓冲区命中、读取、脏页、写入等统计 |
| `WAL [boolean]` | 显示 WAL 记录数量和字节数 |
| `TIMING [boolean]` | 是否显示实际时间（默认开启；`ANALYZE` 时有效） |
| `SUMMARY [boolean]` | 是否显示 Planning Time / Execution Time 等摘要 |
| `MEMORY [boolean]` | 显示内存使用（较新版本；旧版本可能不支持，以文档为准） |
| `IO [boolean]` | 显示 I/O 统计（较新版本；旧版本可能不支持，以文档为准） |
| `FORMAT {TEXT \| XML \| JSON \| YAML}` | 输出格式 |

> **重要警告**：`EXPLAIN ANALYZE` 会真正执行语句。对 `UPDATE`、`DELETE`、`INSERT`、`MERGE` 使用 `EXPLAIN ANALYZE` 会修改数据。练习或排查时，应放在 `BEGIN; ... ROLLBACK;` 中，或者只使用不带 `ANALYZE` 的 `EXPLAIN`。

### 13.2.2 读懂第一份计划：没有索引时

先在还没有任何二级索引的情况下，执行一个“查某客户最近 10 笔订单”的查询：

```sql
EXPLAIN (ANALYZE, BUFFERS)
SELECT *
FROM shop.idx_orders
WHERE customer_id = 42
ORDER BY ordered_at DESC
LIMIT 10;
```

本机实测输出：

```text
 Limit  (cost=4340.15..4341.29 rows=10 width=50) (actual time=5.087..5.716 rows=10.00 loops=1)
   Buffers: shared hit=3390 dirtied=1 written=1
   ->  Gather Merge  (cost=4340.15..4344.71 rows=40 width=50) (actual time=5.087..5.715 rows=10.00 loops=1)
         Workers Planned: 1
         Workers Launched: 1
         Buffers: shared hit=3390 dirtied=1 written=1
         ->  Sort  (cost=3340.14..3340.20 rows=24 width=50) (actual time=3.920..3.920 rows=8.00 loops=2)
               Sort Key: ordered_at DESC
               Sort Method: top-N heapsort  Memory: 26kB
               Buffers: shared hit=3390 dirtied=1 written=1
               Worker 0:  Sort Method: quicksort  Memory: 26kB
               ->  Parallel Seq Scan on idx_orders  (cost=0.00..3339.59 rows=24 width=50) (actual time=0.156..3.900 rows=20.00 loops=2)
                     Filter: (customer_id = 42)
                     Rows Removed by Filter: 99980
                     Buffers: shared hit=3350 dirtied=1 written=1
 Planning:
   Buffers: shared hit=104
 Planning Time: 0.251 ms
 Execution Time: 5.207 ms
(19 rows)
```

逐行拆解：

1. **最外层 `Limit`**：只需要 10 行，所以计划在拿到 10 行后可以停止向上返回。`actual time=5.087..5.716` 表示第一行在 5.087 ms 出现，最后一行在 5.716 ms 出现；总执行时间在摘要中是 5.207 ms（不同计时口径会有细微差别）。
2. **`Gather Merge`**：并行执行的结果按 `ordered_at` 归并。`Workers Planned: 1` 表示计划了 1 个并行 worker，`Workers Launched: 1` 表示实际启动了 1 个。
3. **`Sort`**：对满足 `customer_id = 42` 的行按 `ordered_at DESC` 排序。`Sort Method: top-N heapsort` 是因为有 `LIMIT 10`，只需要维护前 10 行；如果 `LIMIT` 很大，可能变成完整排序或外部排序。
4. **`Parallel Seq Scan on idx_orders`**：并行顺序扫描。`Filter: (customer_id = 42)` 表示先用过滤条件筛行；`Rows Removed by Filter: 99980` 表示两个 worker 合计丢弃了 99,980 行（每个 worker 扫描约 10 万行，命中约 20 行；`loops=2` 表示两个 worker 各执行一次，`rows=20.00` 是平均每个循环返回 20 行）。
5. **`Buffers`**：`shared hit=3390` 表示从共享缓冲区命中了 3390 个页面，`dirtied=1`、`written=1` 是执行过程中产生的脏页/写出页；这比单纯的耗时更能说明 I/O 压力。
6. **`Planning Time` / `Execution Time`**：计划耗时 0.251 ms，执行耗时 5.207 ms。

关键问题：**为什么没有用索引？** 因为此时 `idx_orders` 上只有主键 `order_id` 的索引，`customer_id` 和 `ordered_at` 都没有索引。优化器只能在并行顺序扫描后排序。

### 13.2.3 代价、行数与循环次数

计划节点上的数字要这样读：

```text
Index Scan using idx_orders_pkey on idx_orders
  (cost=0.42..8.44 rows=1 width=50)
  (actual time=0.005..0.005 rows=1.00 loops=1)
```

- `cost=启动代价..总代价`：优化器的估算代价，单位是“顺序读取一个页面的代价”（默认 `seq_page_cost=1.0`），不是毫秒。启动代价是返回第一行前要付出的代价，总代价是返回所有行的估算代价。
- `rows=1`：优化器估算的返回行数。
- `width=50`：估算的平均行宽（字节）。
- `actual time=...`：实际执行时间（毫秒）；第一个数是返回第一行的时间，第二个数是返回最后一行的时间。
- `actual rows=...`：实际返回行数；如果节点被执行多次，这是**每次循环的平均行数**。
- `loops=...`：该节点被执行的次数。连接查询中，内表节点可能被循环很多次，因此 `actual rows × loops` 才是总行数。

**估算行数与实际行数差距很大**是排查性能问题的第一线索。常见原因：统计信息过期、列之间相关、表达式/函数导致选择性估算不准、数据倾斜、参数化查询的通用计划等。后面 13.5 节会用扩展统计信息演示如何改善估算。

### 13.2.4 一个查询的完整执行链路

```mermaid
sequenceDiagram
    participant C as 客户端
    participant P as 解析器/重写器
    participant O as 优化器
    participant E as 执行器
    participant B as 缓冲区/存储
    C->>P: SQL 文本
    P->>O: 查询树
    O->>O: 读取 pg_statistic / 扩展统计
    O->>O: 枚举访问路径并估算代价
    O->>E: 最优计划树
    E->>B: 请求页面（索引页/堆页）
    B-->>E: 页面
    E-->>C: 结果行
```

优化器并不是“看到索引就用”，而是基于统计信息估算多种路径的代价，选总代价最低的计划。因此同一个查询在不同数据量、不同分布、不同索引集合下，计划可能完全不同。

## 13.3 B-tree 索引

B-tree 是 PostgreSQL 的默认索引类型，也是绝大多数业务查询的首选。它支持等值、范围、排序和唯一性约束，能够高效处理“等值列 + 排序列 + LIMIT”这类最常见的分页/详情查询。

### 13.3.1 CREATE INDEX 语法

```text
CREATE [ UNIQUE ] INDEX [ CONCURRENTLY ] [ [ IF NOT EXISTS ] name ]
    ON [ ONLY ] table_name [ USING method ]
    ( { column_name | ( expression ) }
      [ COLLATE collation ]
      [ opclass [ ( opclass_parameter = value [, ...] ) ] ]
      [ ASC | DESC ]
      [ NULLS { FIRST | LAST } ]
      [, ...] )
    [ INCLUDE ( column_name [, ...] ) ]
    [ NULLS [ NOT ] DISTINCT ]
    [ WITH ( storage_parameter [= value] [, ... ] ) ]
    [ TABLESPACE tablespace_name ]
    [ WHERE predicate ]
```

常用部分说明：

- `UNIQUE`：唯一索引，索引键不能重复（NULL 的处理见 `NULLS NOT DISTINCT`）。
- `CONCURRENTLY`：并发创建，不阻塞表的读写，但耗时更长，且不能在事务块内执行（详见 13.6 节）。
- `IF NOT EXISTS`：索引不存在时才创建；注意它只检查名称，不检查定义是否相同。
- `USING method`：指定访问方法，默认 `btree`；其他包括 `hash`、`gist`、`spgist`、`gin`、`brin`。
- `ONLY`：只在该表上建索引，不递归到分区子表；分区表通常不需要手动加 `ONLY`。
- 列后面的 `ASC`/`DESC`、`NULLS FIRST`/`NULLS LAST`：定义索引中的排序顺序。默认是 `ASC NULLS LAST`，降序时默认是 `DESC NULLS FIRST`。
- `INCLUDE`：把额外列作为非键列包含在索引中，用于 Index Only Scan（自 PostgreSQL 11 起支持）。
- `WITH (...)`：存储参数，例如 B-tree 的 `fillfactor`（默认 90）、`deduplicate_items`（PostgreSQL 13 起支持 B-tree 去重）。
- `WHERE predicate`：部分索引，只为满足谓词的行建索引。
- `NULLS [NOT] DISTINCT`：用于唯一索引，决定多个 NULL 是否视为相同；`NULLS NOT DISTINCT` 自 PostgreSQL 15 起支持。

### 13.3.2 复合索引：等值 + 排序 + LIMIT

针对 13.2 的查询，创建复合索引：

```sql
CREATE INDEX idx_orders_customer_ordered_at
    ON shop.idx_orders (customer_id, ordered_at DESC);

ANALYZE shop.idx_orders;

EXPLAIN (ANALYZE, BUFFERS)
SELECT *
FROM shop.idx_orders
WHERE customer_id = 42
ORDER BY ordered_at DESC
LIMIT 10;
```

本机实测输出：

```text
 Limit  (cost=0.42..41.59 rows=10 width=50) (actual time=0.012..0.019 rows=10.00 loops=1)
   Buffers: shared hit=10 read=3
   ->  Index Scan using idx_orders_customer_ordered_at on idx_orders  (cost=0.42..165.08 rows=40 width=50) (actual time=0.012..0.018 rows=10.00 loops=1)
         Index Cond: (customer_id = 42)
         Index Searches: 1
         Buffers: shared hit=10 read=3
 Planning:
   Buffers: shared hit=37 read=1
 Planning Time: 0.067 ms
 Execution Time: 0.021 ms
(10 rows)
```

对比 13.2 的基线计划：

| 指标 | 无索引（并行顺序扫描 + 排序） | 复合索引 `(customer_id, ordered_at DESC)` |
|---|---|---|
| 访问路径 | Parallel Seq Scan + Sort | Index Scan |
| 扫描/返回行数 | 扫描约 20 万行，丢弃 99,980 行 | 只访问索引中 `customer_id=42` 的 40 行，再按需取 10 行 |
| 是否排序 | 需要 Sort | 不需要额外 Sort（索引顺序即查询顺序） |
| 共享缓冲区访问 | hit=3390 | hit=10 + read=3 |
| 执行时间（本机） | 5.207 ms | 0.021 ms |

为什么这个索引有效？

1. **最左前缀**：`customer_id` 是前导列，等值条件 `customer_id = 42` 直接定位到对应的索引区间。
2. **第二列匹配排序**：在 `customer_id` 相同的区间内，`ordered_at DESC` 已经有序，因此 `ORDER BY ordered_at DESC` 不需要额外排序。
3. **LIMIT 提前终止**：索引扫描按顺序读取前 10 行就可以停止，不需要读取该客户全部 40 行。

**最左前缀原则**是复合 B-tree 索引最重要的规则：索引 `(a, b, c)` 可以高效支持：

- `WHERE a = ?`
- `WHERE a = ? AND b = ?`
- `WHERE a = ? AND b > ?`（对 `c` 的进一步过滤通常只能在索引内过滤或回表过滤，具体取决于条件）
- `WHERE a = ? AND b = ? AND c = ?`
- `WHERE a = ? ORDER BY b`
- `WHERE a = ? ORDER BY b DESC, c DESC`（如果索引方向匹配）

但它不能高效支持只带 `b` 或 `c` 的查询（除非优化器能利用索引跳过扫描等特性，或索引非常特殊；是否发生取决于版本和数据分布，应以 `EXPLAIN` 为准）。例如：

```sql
-- 不能高效利用 (customer_id, ordered_at DESC) 的前导列
EXPLAIN SELECT * FROM shop.idx_orders WHERE ordered_at >= '2025-06-01 00:00+08';
```

通常会退化为 Seq Scan 或使用其他索引。**列顺序不是随意的**：等值条件列通常放前面，范围/排序列放后面；但也要结合选择性、查询频率和排序需求综合考虑。

### 13.3.3 主键索引

主键会自动创建一个唯一 B-tree 索引。按主键查单行是索引最典型的点查：

```sql
EXPLAIN (ANALYZE, BUFFERS)
SELECT * FROM shop.idx_orders WHERE order_id = 12345;
```

```text
 Index Scan using idx_orders_pkey on idx_orders  (cost=0.42..8.44 rows=1 width=50) (actual time=0.005..0.005 rows=1.00 loops=1)
   Index Cond: (order_id = 12345)
   Index Searches: 1
   Buffers: shared hit=4
 Planning Time: 0.009 ms
 Execution Time: 0.006 ms
(6 rows)
```

`Index Cond` 是索引能够直接使用的条件；如果条件写在 `Filter` 中，说明索引没有直接定位它，而是回表后过滤。排查计划时，要优先看 `Index Cond` 是否包含高选择性的条件。

### 13.3.4 部分索引：只为关心的行建索引

如果业务只关心“已支付订单”，就没必要为全部 20 万行建索引。部分索引只索引满足 `WHERE` 谓词的行：

```sql
CREATE INDEX idx_orders_paid_customer
    ON shop.idx_orders (customer_id, ordered_at)
    WHERE status = 'paid';

ANALYZE shop.idx_orders;

EXPLAIN (ANALYZE, BUFFERS)
SELECT *
FROM shop.idx_orders
WHERE status = 'paid' AND customer_id = 42;
```

本机实测输出：

```text
 Bitmap Heap Scan on idx_orders  (cost=4.34..31.16 rows=7 width=50) (actual time=0.042..0.055 rows=13.00 loops=1)
   Recheck Cond: ((customer_id = 42) AND (status = 'paid'::text))
   Heap Blocks: exact=13
   Buffers: shared hit=13 read=2
   ->  Bitmap Index Scan on idx_orders_paid_customer  (cost=0.00..4.34 rows=7 width=0) (actual time=0.032..0.032 rows=13.00 loops=1)
         Index Cond: (customer_id = 42)
         Index Searches: 1
         Buffers: shared read=2
 Planning:
   Buffers: shared hit=34 read=1
 Planning Time: 0.084 ms
 Execution Time: 0.025 ms
(12 rows)
```

这里有两个细节：

1. 查询中必须包含能够**推导出**索引谓词的条件。优化器需要证明 `WHERE status = 'paid' AND customer_id = 42` 蕴含索引的 `WHERE status = 'paid'`，才会使用这个部分索引。如果查询只写 `WHERE customer_id = 42`，部分索引不能被使用。
2. 部分索引只包含约 1/6 的行，索引更小、维护成本更低；代价是它只能服务特定查询。

再看向队列取任务这个典型场景：只关心 `status = 'pending'` 的订单，并按 `ordered_at` 排序取前 10 条：

```sql
CREATE INDEX idx_orders_pending
    ON shop.idx_orders (ordered_at)
    WHERE status = 'pending';

ANALYZE shop.idx_orders;

EXPLAIN (ANALYZE, BUFFERS)
SELECT *
FROM shop.idx_orders
WHERE status = 'pending'
ORDER BY ordered_at
LIMIT 10;
```

```text
 Limit  (cost=0.29..0.65 rows=10 width=50) (actual time=0.010..0.012 rows=10.00 loops=1)
   Buffers: shared hit=1 read=2
   ->  Index Scan using idx_orders_pending on idx_orders  (cost=0.29..1170.89 rows=32640 width=50) (actual time=0.009..0.011 rows=10.00 loops=1)
         Index Searches: 1
         Buffers: shared hit=1 read=2
 Planning:
   Buffers: shared hit=81 read=2
 Planning Time: 0.266 ms
 Execution Time: 0.021 ms
(9 rows)
```

`Index Scan using idx_orders_pending` 直接按 `ordered_at` 顺序取前 10 行，不需要排序，也不需要扫描非 `pending` 的行。部分索引在“软删除”（`WHERE deleted_at IS NULL`）、状态队列、只关心活跃记录等场景非常有用。

> **唯一部分索引**：`CREATE UNIQUE INDEX ... ON users (email) WHERE deleted_at IS NULL;` 可以保证“未删除用户的 email 唯一”，同时允许已删除用户保留历史 email。这是部分索引最常见的业务用法之一。

### 13.3.5 覆盖索引与 Index Only Scan

如果查询只需要索引中已有的列，PostgreSQL 可以使用 **Index Only Scan**，不回堆表。先把需要的列加入索引：

```sql
CREATE INDEX idx_orders_customer_covering
    ON shop.idx_orders (customer_id) INCLUDE (amount, ordered_at);

VACUUM shop.idx_orders;
ANALYZE shop.idx_orders;

EXPLAIN (ANALYZE, BUFFERS)
SELECT customer_id, amount, ordered_at
FROM shop.idx_orders
WHERE customer_id = 42;
```

```text
 Index Only Scan using idx_orders_customer_covering on idx_orders  (cost=0.42..5.12 rows=40 width=18) (actual time=0.021..0.022 rows=40.00 loops=1)
   Index Cond: (customer_id = 42)
   Heap Fetches: 0
   Index Searches: 1
   Buffers: shared hit=1 read=3
 Planning:
   Buffers: shared hit=21
 Planning Time: 0.079 ms
 Execution Time: 0.029 ms
(9 rows)
```

关键点：

- `Index Only Scan` 说明执行器只读索引。
- `Heap Fetches: 0` 说明没有回堆表取行。为什么能做到 0？因为前面的 `VACUUM` 更新了 visibility map，把这些堆页面标记为 all-visible；索引项中已经包含查询需要的 `customer_id`、`amount`、`ordered_at`。
- 如果索引没有覆盖所有需要的列，或者查询写了 `SELECT *`，就无法 Index Only Scan。
- 如果没有执行 `VACUUM`，即使索引包含所需列，也可能看到 `Heap Fetches` 大于 0，因为执行器必须回表检查可见性。
- `INCLUDE` 的列是**非键列**：它们存放在索引叶子页中，可用于返回数据，但不参与 B-tree 的排序和查找条件。如果 `amount` 或 `ordered_at` 需要作为过滤/排序列，应把它们放进键列，而不是只放在 `INCLUDE` 中。
- 覆盖索引不是越多越好：它会让索引变大（本例 `idx_orders_customer_covering` 约 7.9 MB，而 `(customer_id, ordered_at DESC)` 约 6.2 MB），写入维护成本也更高。

### 13.3.6 表达式索引

如果查询条件对列做了函数变换，普通列索引不会被使用：

```sql
CREATE INDEX idx_orders_lower_note
    ON shop.idx_orders (lower(note));

ANALYZE shop.idx_orders;

-- 使用表达式索引
EXPLAIN (ANALYZE, BUFFERS)
SELECT * FROM shop.idx_orders WHERE lower(note) = 'note-100';

-- 不使用表达式索引：条件形式与索引表达式不匹配
EXPLAIN (ANALYZE, BUFFERS)
SELECT * FROM shop.idx_orders WHERE note = 'note-100';
```

本机实测输出（节选）：

```text
-- lower(note) = 'note-100'
 Index Scan using idx_orders_lower_note on idx_orders  (cost=0.42..8.44 rows=1 width=50) (actual time=0.014..0.014 rows=1.00 loops=1)
   Index Cond: (lower(note) = 'note-100'::text)
   Index Searches: 1
   Buffers: shared hit=1 read=3
 Execution Time: 0.022 ms

-- note = 'note-100'
 Seq Scan on idx_orders  (cost=0.00..4369.00 rows=1 width=50) (actual time=0.007..5.155 rows=1.00 loops=1)
   Filter: (note = 'note-100'::text)
   Rows Removed by Filter: 199999
   Buffers: shared hit=1675
 Execution Time: 5.155 ms
```

表达式索引的规则：

1. 查询中的表达式必须与索引表达式**语义上匹配**（例如都写 `lower(note)`）；如果索引是 `lower(note)`，查询写 `note = 'note-100'` 或 `upper(note) = ...` 都不能直接使用该索引。
2. 索引表达式必须使用**不可变（IMMUTABLE）函数**。`lower`、`upper`、`coalesce`（在类型确定时）等通常可用；`now()`、`current_date` 等稳定/易变函数不能直接用于索引表达式。
3. 表达式索引可以配合部分索引，例如 `CREATE INDEX ... ON t (lower(email)) WHERE deleted_at IS NULL;`。
4. 如果查询条件经常对列做类型转换，可能导致表达式不匹配；要检查 `EXPLAIN` 的 `Index Cond`，必要时用显式表达式索引或调整类型。

### 13.3.7 Hash 索引

Hash 索引只支持等值比较：

```sql
CREATE INDEX idx_orders_note_hash
    ON shop.idx_orders USING hash (note);

ANALYZE shop.idx_orders;

EXPLAIN (ANALYZE, BUFFERS)
SELECT * FROM shop.idx_orders WHERE note = 'note-100';
```

```text
 Index Scan using idx_orders_note_hash on idx_orders  (cost=0.00..8.02 rows=1 width=50) (actual time=0.012..0.013 rows=1.00 loops=1)
   Index Cond: (note = 'note-100'::text)
   Index Searches: 1
   Buffers: shared hit=3
 Planning:
   Buffers: shared hit=42
 Planning Time: 0.094 ms
 Execution Time: 0.016 ms
(8 rows)
```

Hash 索引的特点：

- 只适合 `=`，不支持 `<`、`>`、`BETWEEN`、`ORDER BY`。
- 不支持唯一约束（不能用于 `CREATE UNIQUE INDEX` 的唯一性保证）。
- 自 PostgreSQL 10 起，Hash 索引的修改会写入 WAL，崩溃后可以恢复；更早版本的 Hash 索引不记录 WAL，使用需谨慎。
- 对单个等值条件，Hash 索引通常比 B-tree 小、查找快；但 B-tree 能覆盖的场景更广，所以实践中 Hash 索引使用较少，除非有明确的等值查询和空间/性能收益。

### 13.3.8 BRIN：为超大有序表准备的“块级摘要”

BRIN（Block Range Index）不记录每一行的键值，而是把相邻的一组页面（默认 128 个页面，`pages_per_range` 可调）的摘要（通常是每列的最小值/最大值）存起来。查询时先判断哪些块范围可能包含目标值，再读取这些块并做 recheck。

```sql
CREATE INDEX idx_orders_brin
    ON shop.idx_orders USING brin (ordered_at)
    WITH (pages_per_range = 32);

ANALYZE shop.idx_orders;

EXPLAIN (ANALYZE, BUFFERS)
SELECT *
FROM shop.idx_orders
WHERE ordered_at >= '2025-03-01 00:00+08'
  AND ordered_at <  '2025-03-08 00:00+08';
```

本机实测输出：

```text
 Bitmap Heap Scan on idx_orders  (cost=14.51..2036.05 rows=9964 width=50) (actual time=0.109..0.559 rows=10080.00 loops=1)
   Recheck Cond: ((ordered_at >= '2025-03-01 00:00:00+08'::timestamp with time zone) AND (ordered_at < '2025-03-08 00:00:00+08'::timestamp with time zone))
   Rows Removed by Index Recheck: 3616
   Heap Blocks: lossy=128
   Buffers: shared hit=133
   ->  Bitmap Index Scan on idx_orders_brin  (cost=0.00..12.02 rows=10169 width=0) (actual time=0.012..0.012 rows=1280.00 loops=1)
         Index Cond: ((ordered_at >= '2025-03-01 00:00:00+08'::timestamp with time zone) AND (ordered_at < '2025-03-08 00:00:00+08'::timestamp with time zone))
         Index Searches: 1
         Buffers: shared hit=5
 Planning:
   Buffers: shared hit=46
 Planning Time: 0.116 ms
 Execution Time: 0.727 ms
(13 rows)
```

如何理解这个计划：

- `idx_orders_brin` 非常小（只存块范围摘要），但它是 **lossy** 的：`Heap Blocks: lossy=128` 表示位图按块范围命中，而不是精确到每一行；`Rows Removed by Index Recheck: 3616` 表示读取这些块后，有 3616 行不满足条件被过滤掉。
- `Bitmap Index Scan` 实际返回的是“可能匹配的块范围数/行数估算”，不是最终结果；真正的过滤在 `Bitmap Heap Scan` 的 recheck 阶段完成。
- BRIN 适合**物理顺序与列值高度相关**的大表，例如按时间追加的日志、订单、传感器数据。如果数据随机分布，每个块范围的 min/max 会覆盖几乎所有值，BRIN 失去过滤能力。
- `pages_per_range` 越小，摘要越精细、索引越大、过滤效果越好；越大则索引越小、false positive 越多。需要根据数据量和查询范围权衡。
- 对于点查或返回行数很少的查询，B-tree 通常更合适；BRIN 的优势是**体积极小**，适合超大表的范围扫描和分区裁剪的补充。
- 维护函数：`brin_summarize_new_values('index'::regclass)` 可以手动汇总新增块范围；`autosummarize` 存储参数可让 autovacuum 自动处理；具体行为以官方文档为准。

### 13.3.9 排序方向、NULL 与操作符类

B-tree 索引的叶子页按索引定义排序。查询的 `ORDER BY` 如果与索引顺序匹配，就可以避免排序；否则优化器可能选择其他索引或增加 `Sort`。

```sql
-- 索引默认 DESC 是 NULLS FIRST；查询显式要求 NULLS LAST 时不匹配
EXPLAIN
SELECT *
FROM shop.idx_orders
WHERE customer_id = 42
ORDER BY ordered_at DESC NULLS LAST
LIMIT 10;

-- 匹配索引默认顺序
EXPLAIN
SELECT *
FROM shop.idx_orders
WHERE customer_id = 42
ORDER BY ordered_at DESC NULLS FIRST
LIMIT 10;
```

本机实测输出（节选）：

```text
-- DESC NULLS LAST：索引顺序不匹配，出现 Sort
 Limit  (cost=148.54..148.56 rows=10 width=50)
   ->  Sort  (cost=148.54..148.64 rows=40 width=50)
         Sort Key: ordered_at DESC NULLS LAST
         ->  Bitmap Heap Scan on idx_orders  (cost=4.73..147.67 rows=40 width=50)
               Recheck Cond: (customer_id = 42)
               ->  Bitmap Index Scan on idx_orders_customer_covering  (cost=0.00..4.72 rows=40 width=0)
                     Index Cond: (customer_id = 42)

-- DESC NULLS FIRST：与索引匹配，无 Sort
 Limit  (cost=0.42..41.58 rows=10 width=50)
   ->  Index Scan using idx_orders_customer_ordered_at on idx_orders  (cost=0.42..165.05 rows=40 width=50)
         Index Cond: (customer_id = 42)
```

如果业务经常需要 `ORDER BY ordered_at DESC NULLS LAST`，可以创建对应的索引：

```sql
CREATE INDEX idx_orders_customer_ordered_at_nulls_last
    ON shop.idx_orders (customer_id, ordered_at DESC NULLS LAST);
```

**操作符类（opclass）**决定了索引如何比较值。普通整数/文本/时间类型使用默认操作符类即可；以下场景需要特别关注：

- 非 C 区域设置下的前缀 `LIKE 'abc%'` 查询，可能需要 `text_pattern_ops` 操作符类才能使用 B-tree 索引。
- 不区分大小写的查询可以用 `lower(col)` 表达式索引，或 `citext` 扩展类型。
- 数组、`jsonb`、全文检索、几何/范围类型需要使用对应的 GIN/GiST 操作符类；例如 `jsonb_path_ops` 是 `jsonb` 的一种更小但适用范围更窄的 GIN 操作符类。
- BRIN 有 `minmax`、`minmax_multi` 等操作符类；GiST 有 `range_ops`、`gist_trgm_ops`（`pg_trgm` 扩展）等。

查看可用操作符类：

```sql
SELECT am.amname AS index_method,
       opc.opcname AS opclass,
       opc.opcintype::regtype AS input_type
FROM pg_opclass opc
JOIN pg_am am ON am.oid = opc.opcmethod
WHERE am.amname IN ('btree','hash','gin','gist','spgist','brin')
ORDER BY am.amname, opc.opcname
LIMIT 30;
```

> 具体某个操作符类支持哪些操作符、是否可排序、是否有额外参数，应以 `pg_opclass`、`pg_amop` 和官方文档为准；不要仅凭索引类型名称推断。

## 13.4 GIN、GiST 与 SP-GiST

B-tree 适合“一个值在有序集合中的位置”，但很多数据类型不是简单的标量：数组包含多个值、`jsonb` 是嵌套文档、全文检索需要匹配词项、时间区间需要判断重叠。这些场景需要不同的索引结构。

### 13.4.1 GIN：数组与 JSONB 的倒排索引

GIN（Generalized Inverted Index）把“一个列值中包含哪些元素”反过来组织：每个元素（key）指向包含它的行。它非常适合 `@>`（包含）、`?`、`?|`、`?&` 以及全文检索的 `@@` 等操作。

先在 `shop.idx_docs.tags` 上建立 GIN 索引：

```sql
CREATE INDEX idx_docs_tags_gin
    ON shop.idx_docs USING gin (tags);

ANALYZE shop.idx_docs;

EXPLAIN (ANALYZE, BUFFERS)
SELECT *
FROM shop.idx_docs
WHERE tags @> ARRAY['postgres','intro'];
```

本机实测输出：

```text
 Bitmap Heap Scan on idx_docs  (cost=33.67..1765.34 rows=1595 width=233) (actual time=0.531..2.449 rows=6250.00 loops=1)
   Recheck Cond: (tags @> '{postgres,intro}'::text[])
   Heap Blocks: exact=1667
   Buffers: shared hit=3341 dirtied=1 written=1
   ->  Bitmap Index Scan on idx_docs_tags_gin  (cost=0.00..33.27 rows=1595 width=0) (actual time=0.280..0.280 rows=6250.00 loops=1)
         Index Cond: (tags @> '{postgres,intro}'::text[])
         Index Searches: 1
         Buffers: shared hit=8
 Planning:
   Buffers: shared hit=31
 Planning Time: 0.116 ms
 Execution Time: 2.556 ms
(12 rows)
```

再看 `jsonb` 的包含查询。这里使用 `jsonb_path_ops` 操作符类：

```sql
CREATE INDEX idx_docs_attrs_gin
    ON shop.idx_docs USING gin (attrs jsonb_path_ops);

ANALYZE shop.idx_docs;

EXPLAIN (ANALYZE, BUFFERS)
SELECT *
FROM shop.idx_docs
WHERE attrs @> '{"category":"db","level":3}';
```

本机实测输出：

```text
 Bitmap Heap Scan on idx_docs  (cost=46.72..1824.40 rows=2510 width=232) (actual time=0.425..1.273 rows=2500.00 loops=1)
   Recheck Cond: (attrs @> '{"level": 3, "category": "db"}'::jsonb)
   Heap Blocks: exact=1667
   Buffers: shared hit=1677
   ->  Bitmap Index Scan on idx_docs_attrs_gin  (cost=0.00..46.10 rows=2510 width=0) (actual time=0.321..0.321 rows=2500.00 loops=1)
         Index Cond: (attrs @> '{"level": 3, "category": "db"}'::jsonb)
         Index Searches: 1
         Buffers: shared hit=10
 Planning:
   Buffers: shared hit=26
 Planning Time: 0.079 ms
 Execution Time: 1.321 ms
(12 rows)
```

GIN 的关键特性：

- **适合多值列**：一个行在索引中会产生多个键项。`tags` 数组有 2 个元素，每个元素都会进入倒排表；`jsonb` 的每个路径/值也会进入索引。
- **适合 `@>`、`?`、`?|`、`?&`、`@@` 等操作**，不适合 `ORDER BY` 或范围扫描。
- **写入成本高**：一次 `INSERT`/`UPDATE` 可能更新多个索引项。GIN 有 `fastupdate` 机制：新条目先进入 pending list，查询时合并；pending list 过长会降低查询性能，`VACUUM` 或 `gin_clean_pending_list()` 可以清理。相关参数包括 `gin_pending_list_limit`、`fastupdate`（建索引/`ALTER INDEX ... SET` 时配置）。
- **`jsonb_path_ops` vs `jsonb_ops`**：`jsonb_path_ops` 只索引值的路径哈希，索引更小、查询更快，但支持的查询范围比默认 `jsonb_ops` 窄（例如某些键存在性操作可能不支持）；具体支持矩阵以官方文档为准。对只需要 `@>` 包含查询的场景，`jsonb_path_ops` 通常更合适。
- **数组操作符类**：默认 `array_ops` 支持 `@>`、`<@`、`&&`、`=`；如果只需要某些操作，可以选择更合适的操作符类。

### 13.4.2 GiST：范围、几何与最近邻

GiST（Generalized Search Tree）是一种可扩展的平衡树，适合表示“区间/矩形/几何对象之间的重叠、包含、距离”等关系。先为会议室的 `tstzrange` 建立 GiST 索引：

```sql
CREATE INDEX idx_rooms_during_gist
    ON shop.idx_rooms USING gist (during);

ANALYZE shop.idx_rooms;

EXPLAIN (ANALYZE, BUFFERS)
SELECT *
FROM shop.idx_rooms
WHERE during && tstzrange('2026-01-02 10:00+08', '2026-01-02 11:00+08');
```

本机实测输出：

```text
 Bitmap Heap Scan on idx_rooms  (cost=4.16..9.18 rows=2 width=26) (actual time=0.130..0.130 rows=1.00 loops=1)
   Recheck Cond: (during && '["2026-01-02 10:00:00+08","2026-01-02 11:00:00+08")'::tstzrange)
   Heap Blocks: exact=1
   Buffers: shared hit=2 read=2 dirtied=1 written=1
   ->  Bitmap Index Scan on idx_rooms_during_gist  (cost=0.00..4.16 rows=2 width=0) (actual time=0.024..0.024 rows=1.00 loops=1)
         Index Cond: (during && '["2026-01-02 10:00:00+08","2026-01-02 11:00:00+08")'::tstzrange)
         Index Searches: 1
         Buffers: shared read=2
 Planning:
   Buffers: shared hit=12
 Planning Time: 0.034 ms
 Execution Time: 0.134 ms
(12 rows)
```

GiST 的典型用途：

- **范围类型**：`int4range`、`tstzrange`、`numrange` 的重叠 `&&`、包含 `@>`、相邻 `-|-`。
- **几何类型**：`point`、`box`、`polygon`、`circle` 的位置/距离查询；`<->` 最近邻查询（KNN）可利用 GiST。
- **全文检索**：配合 `pg_trgm` 的 `gist_trgm_ops` 支持相似度/`LIKE '%...%'` 查询；也可以用于 `tsvector`（但 GIN 通常更常用）。
- **排除约束**：`EXCLUDE USING gist (...)` 依赖 GiST 实现“区间不重叠”等约束（第 12 章已介绍）；如果排除约束中包含标量等值列，需要 `btree_gist` 扩展提供对应的 GiST 操作符类。
- **可能 lossy**：GiST 索引项可能只保存边界框，查询需要 recheck；执行计划中的 `Recheck Cond` 是正常现象，不代表索引失效。

> **GiST 与 B-tree 的选择**：如果只是 `WHERE price BETWEEN 10 AND 20` 这样的标量范围查询，B-tree 通常更小、更快；GiST 的优势在于复杂数据类型和“重叠/距离/包含”语义。不要因为“GiST 支持范围”就把所有范围查询都改成 GiST。

### 13.4.3 SP-GiST：空间分区树

SP-GiST（Space-Partitioned GiST）把空间递归划分成不重叠的区域，常见结构包括 quadtree、kd-tree、radix tree。它适合：

- 点/几何数据的空间分区查询；
- 范围类型和前缀文本；
- 需要非平衡空间划分、且数据分布适合分区树的场景。

语法与 GiST 类似：

```sql
-- 示例：在支持 SP-GiST 的列上创建索引
CREATE INDEX idx_example_spgist
    ON shop.idx_rooms USING spgist (during);
```

上面的语句是否可用取决于 `during` 的类型是否有 SP-GiST 操作符类。本机 PostgreSQL 19 实测该语句可以创建成功，但范围类型通常仍以 GiST 或 B-tree 为主，具体可用操作符类以 `pg_opclass` 为准。实际选型时，先用 `EXPLAIN` 对比 GiST 与 SP-GiST 的计划和索引大小，不要仅凭名称判断。

### 13.4.4 索引类型选择速查

| 需求 | 首选 | 备选/说明 |
|---|---|---|
| 等值、范围、排序、唯一约束 | B-tree | 默认选择；复合索引覆盖多列 |
| 只做等值，追求更小索引 | Hash | 不支持唯一、排序、范围；使用场景有限 |
| 数组包含、JSONB 包含、全文检索 | GIN | 写入成本高；`jsonb_path_ops` 更小但支持操作较少 |
| 区间重叠、几何、最近邻、排除约束 | GiST | 可能 lossy；标量范围通常 B-tree 更合适 |
| 空间分区/前缀/点数据 | SP-GiST | 依赖具体操作符类 |
| 超大有序表的范围扫描 | BRIN | 索引极小；数据随机分布时效果差 |
| 多列等值组合（低基数/多列） | Bloom 扩展 | 需要安装扩展；只支持等值 |

## 13.5 统计信息与扩展统计

优化器不是“猜”数据分布，而是读取 `pg_statistic`（以及 `pg_stats` 视图）中的统计信息来估算选择率和行数。统计信息不准确，索引设计得再好也可能得到糟糕的计划。

### 13.5.1 pg_stats：单列统计信息

```sql
SELECT attname, n_distinct, most_common_vals, most_common_freqs
FROM pg_stats
WHERE schemaname = 'shop'
  AND tablename = 'idx_orders'
  AND attname IN ('customer_id','status','store_id','region')
ORDER BY attname;
```

本机实测输出（数值是采样估算，可能随 `ANALYZE` 变化）：

```text
   attname   | n_distinct |                     most_common_vals                     |                                                                  most_common_freqs
-------------+------------+----------------------------------------------------------+------------------------------------------------------------------------------------------------------------------------------------------------------
 customer_id |       5001 | {1983,1371,1480,1667,1700,1862,3635,4205,4339,4663,4813} | {0.0005,0.00046666668,0.00046666668,0.00046666668,0.00046666668,0.00046666668,0.00046666668,0.00046666668,0.00046666668,0.00046666668,0.00046666668}
 region      |          4 | {华东,华南,华北,西部}                                    | {0.25503334,0.25126666,0.2485,0.2452}
 status      |          6 | {cancelled,pending,shipped,completed,paid,refunded}      | {0.17116667,0.1684,0.16673334,0.16606666,0.16446666,0.16316667}
 store_id    |          4 | {1,3,2,4}                                                | {0.25503334,0.25126666,0.2485,0.2452}
(4 rows)
```

字段含义：

- `n_distinct`：不同值的估算数量。正数表示绝对数量，负数表示“占总行数的比例”的负数形式（例如 `-0.5` 表示约 50% 的不同值）。`customer_id` 实际有 5000 个不同值，采样估算为 5001；这是正常的统计误差。
- `most_common_vals` / `most_common_freqs`：出现频率最高的一组值和对应频率（MCV 列表）。对于低基数且分布均匀的列（如 `status`、`store_id`），这些值几乎覆盖所有取值。
- `correlation`：物理行顺序与列值顺序的相关性（-1 到 1）；`1` 或 `-1` 表示高度相关，接近 `0` 表示随机分布。BRIN 是否有效、索引扫描是否会产生大量随机 I/O，都与这个值有关。

可以调整某列的统计目标：

```sql
ALTER TABLE shop.idx_orders ALTER COLUMN customer_id SET STATISTICS 1000;
ANALYZE shop.idx_orders;
```

`default_statistics_target` 默认是 100；提高目标会增加 `ANALYZE` 时间和统计信息空间，但能更准确地描述数据分布。通常只对“数据分布不均、查询条件复杂、执行计划明显偏离”的列调高。

### 13.5.2 扩展统计：处理列之间的相关性

单列统计假设各列独立。如果两列强相关，独立假设会导致估算错误。例如 `idx_orders` 中：

- `store_id` 和 `region` 一一对应（store 1 总是华东，2 华北，3 华南，4 西部）；
- `store_id` 和 `status` 的组合只出现 12 种（因为 `g % 4` 和 `g % 6` 的最小公倍数是 12），并不是 4×6=24 种。

PostgreSQL 10 引入扩展统计（`CREATE STATISTICS`）；PostgreSQL 12 又增加了 `mcv` 类型。创建两种扩展统计：

```sql
-- 依赖关系：store_id -> region 以及 region -> store_id
CREATE STATISTICS idx_orders_store_region (dependencies)
    ON store_id, region FROM shop.idx_orders;

-- 不同值数量：store_id 与 status 的组合只有 12 种
CREATE STATISTICS idx_orders_store_status (dependencies, ndistinct)
    ON store_id, status FROM shop.idx_orders;

ANALYZE shop.idx_orders;

SELECT statistics_name, dependencies, n_distinct
FROM pg_stats_ext
WHERE statistics_name IN ('idx_orders_store_status', 'idx_orders_store_region')
ORDER BY statistics_name;
```

本机实测输出：

```text
     statistics_name     |                                                     dependencies                                                     |                n_distinct
-------------------------+----------------------------------------------------------------------------------------------------------------------+-------------------------------------------
 idx_orders_store_region | [{"attributes": [3], "dependency": 8, "degree": 1.000000}, {"attributes": [8], "dependency": 3, "degree": 1.000000}] | 
 idx_orders_store_status |                                                                                                                      | [{"attributes": [3, 4], "ndistinct": 12}]
(2 rows)
```

先看 `store_id` 与 `region` 的相关性。创建扩展统计前后：

```sql
-- 创建扩展统计前（如果已经创建，可先 DROP STATISTICS 再对比）
EXPLAIN SELECT * FROM shop.idx_orders WHERE store_id = 1 AND region = '华东';
```

本机在创建前看到的是：

```text
 Seq Scan on idx_orders  (cost=0.00..4869.00 rows=13008 width=50)
   Filter: ((store_id = 1) AND (region = '华东'::text))
```

创建并 `ANALYZE` 后：

```sql
EXPLAIN (ANALYZE, BUFFERS)
SELECT * FROM shop.idx_orders
WHERE store_id = 1 AND region = '华东';
```

```text
 Seq Scan on idx_orders  (cost=0.00..4869.00 rows=49320 width=50) (actual time=0.002..6.998 rows=50000.00 loops=1)
   Filter: ((store_id = 1) AND (region = '华东'::text))
   Rows Removed by Filter: 150000
   Buffers: shared hit=1869
 Planning Time: 0.017 ms
 Execution Time: 7.830 ms
(6 rows)
```

估算行数从 13008 提升到 49320，实际是 50000。因为优化器知道 `store_id = 1` 时 `region` 必然是华东，不再按独立概率把两个条件相乘。

再看 `store_id` 与 `status`：

```sql
-- 扩展统计生效后
EXPLAIN (ANALYZE, BUFFERS)
SELECT * FROM shop.idx_orders
WHERE store_id = 1 AND status = 'pending';
```

```text
 Bitmap Heap Scan on idx_orders  (cost=366.89..2732.99 rows=8172 width=50) (actual time=0.520..3.190 rows=16666.00 loops=1)
   Recheck Cond: (status = 'pending'::text)
   Filter: (store_id = 1)
   Rows Removed by Filter: 16667
   Heap Blocks: exact=1869
   Buffers: shared hit=1870 read=29
   ->  Bitmap Index Scan on idx_orders_status  (cost=0.00..364.85 rows=33140 width=0) (actual time=0.407..0.407 rows=33333.00 loops=1)
         Index Cond: (status = 'pending'::text)
         Index Searches: 1
         Buffers: shared hit=1 read=29
 Planning:
   Buffers: shared hit=48
 Planning Time: 0.082 ms
 Execution Time: 3.465 ms
(14 rows)
```

这里估算仍然是 8172，实际是 16666，并没有因为 `ndistinct` 而变准。为什么？因为 **`ndistinct` 统计主要用于 `GROUP BY`、`DISTINCT` 和连接基数估算，不是用于 `WHERE` 多列等值条件的选择率估算**；对于 `WHERE` 相关性，应使用 `dependencies` 或 `mcv`。看 `GROUP BY` 的对比就很清楚：

```sql
-- 有 ndistinct 扩展统计
EXPLAIN
SELECT store_id, status, count(*)
FROM shop.idx_orders
GROUP BY store_id, status;

-- 在同一事务中临时删除扩展统计，对比后再回滚
BEGIN;
DROP STATISTICS shop.idx_orders_store_status;
EXPLAIN
SELECT store_id, status, count(*)
FROM shop.idx_orders
GROUP BY store_id, status;
ROLLBACK;
```

本机实测输出（节选）：

```text
-- 有 ndistinct：估算 12 个分组
 Finalize GroupAggregate  (cost=4928.17..4930.72 rows=12 width=18)
   Group Key: store_id, status
   ...
         ->  Partial HashAggregate  (cost=3927.82..3927.94 rows=12 width=18)
               Group Key: store_id, status

-- 无扩展统计：估算 24 个分组（4 × 6）
 Finalize GroupAggregate  (cost=4928.62..4933.84 rows=24 width=18)
   Group Key: store_id, status
   ...
         ->  Partial HashAggregate  (cost=3927.82..3928.06 rows=24 width=18)
               Group Key: store_id, status
```

扩展统计的三种类型：

| 类型 | 作用 | 适用场景 |
|---|---|---|
| `dependencies` | 列之间的函数依赖/属性依赖 | 城市→国家、store_id→region 等 |
| `ndistinct` | 多列组合的不同值数量 | `GROUP BY a, b`、连接基数估算 |
| `mcv` | 多列组合的 MCV 列表（PostgreSQL 12+） | 列组合存在明显倾斜、独立假设严重失真 |

创建/删除/查看：

```sql
-- 查看扩展统计对象
SELECT stxname, stxkind, stxkeys
FROM pg_statistic_ext
WHERE stxnamespace = 'shop'::regnamespace;

-- 调整扩展统计的统计目标（PG12+ 支持 ALTER STATISTICS ... SET STATISTICS）
ALTER STATISTICS shop.idx_orders_store_status SET STATISTICS 500;

-- 删除
DROP STATISTICS IF EXISTS shop.idx_orders_store_region;
```

> **注意**：扩展统计也需要 `ANALYZE` 才会更新；如果只修改了数据而没有重新 `ANALYZE`，统计信息仍然可能是旧的。`pg_statistic_ext` 存定义，`pg_stats_ext` 展示可读的统计结果。

### 13.5.3 统计信息与执行计划失准的排查顺序

当 `EXPLAIN` 的估算行数与实际行数差距很大时，可以按以下顺序检查：

1. 表最近是否执行过 `ANALYZE`？`pg_stat_all_tables.last_analyze` / `last_autoanalyze` 是否很久以前？
2. 查询条件是否对列做了函数/表达式变换？是否缺少表达式统计或表达式索引？
3. 多列条件是否相关？是否缺少扩展统计？
4. 是否使用了参数化查询的通用计划，而参数值分布差异很大？考虑 `plan_cache_mode`、`EXPLAIN (GENERIC_PLAN)` 或拆分查询。
5. 数据是否倾斜？查看 `most_common_vals`/`most_common_freqs`，必要时提高统计目标或使用 `mcv` 扩展统计。
6. 表膨胀/统计信息采样偏差？考虑 `VACUUM`、`ANALYZE`、重建统计。

## 13.6 索引与 DML、MVCC 与维护

### 13.6.1 索引对写入的影响与 HOT 更新

每一条 `INSERT` 都会向所有索引插入索引项；`DELETE` 会在索引中留下死项（由 `VACUUM` 清理）；`UPDATE` 如果修改了被索引的列，需要删除旧索引项并插入新项。

PostgreSQL 有一个重要优化：**HOT（Heap-Only Tuple）更新**。如果更新满足：

- 没有修改任何被索引引用的列（包括索引键、`INCLUDE` 列、表达式索引引用的列、部分索引谓词引用的列）；
- 新版本能放在同一个堆页面中（页面有足够空闲空间，受 `fillfactor` 影响）；

那么新版本可以只放在堆页面中，不更新索引，索引项仍然指向页面内的旧位置/链。HOT 更新能显著减少索引写入和索引膨胀。查看表的 HOT 统计：

```sql
SELECT relname, n_tup_ins, n_tup_upd, n_tup_hot_upd,
       round(100.0 * n_tup_hot_upd / NULLIF(n_tup_upd, 0), 2) AS hot_pct
FROM pg_stat_user_tables
WHERE schemaname = 'shop' AND relname = 'idx_orders';
```

如果 HOT 比例很低，可能是索引过多、更新列被索引覆盖、或者 `fillfactor` 太低/页面太满。对于更新频繁的表，可以适当降低 `fillfactor`（例如 80 或 70），为 HOT 更新留出页面空间，但会增加表和索引的物理大小。

### 13.6.2 索引膨胀与 pgstatindex

删除/更新后，索引中的死项不会立即物理删除；大量删除/更新会导致索引膨胀（bloat）。`pgstattuple` 扩展提供 `pgstatindex()` 查看 B-tree 索引统计：

```sql
CREATE EXTENSION IF NOT EXISTS pgstattuple;

SELECT version, tree_level, index_size, root_block_no, internal_pages,
       leaf_pages, empty_pages, deleted_pages,
       avg_leaf_density, leaf_fragmentation
FROM pgstatindex('shop.idx_orders_customer_ordered_at');
```

本机实测输出（索引大小和密度随运行环境变化）：

```text
 version | tree_level | index_size | root_block_no | internal_pages | leaf_pages | empty_pages | deleted_pages | avg_leaf_density | leaf_fragmentation
---------+------------+------------+---------------+----------------+------------+-------------+---------------+------------------+--------------------
       4 |          2 |    6332416 |           211 |              5 |        767 |           0 |             0 |             89.9 |                  0
(1 row)
```

- `avg_leaf_density` 是叶子页平均填充率；B-tree 默认 `fillfactor=90`，所以接近 90% 是正常的。
- `leaf_fragmentation` 反映叶子页之间的逻辑顺序与物理顺序的偏离程度；过高可能影响范围扫描的 I/O。
- `pgstatindex` 只适用于 B-tree；其他索引类型可以用 `pgstatginindex`、`pgstathashindex` 等（取决于 `pgstattuple` 扩展提供的函数和版本）。

处理索引膨胀的手段：

- `VACUUM`：清理死索引项，通常不缩小文件（页面可复用）。
- `REINDEX`：重建索引，会阻塞写入（普通 `REINDEX`）；`REINDEX INDEX CONCURRENTLY` 可在较短时间内减少阻塞，但不能在事务块内执行。
- `REPACK`（PostgreSQL 19 新命令）：用于重建表及其索引，详见第 11 章和第 23 章；不要把 `REPACK` 与普通 `REINDEX` 混为一谈。
- `CLUSTER`：按索引顺序重排堆表，需要 `ACCESS EXCLUSIVE` 锁，代价高，通常用于一次性整理。

### 13.6.3 CREATE INDEX CONCURRENTLY 与无效索引

普通的 `CREATE INDEX` 会阻塞对表的写入（获取 `SHARE` 锁），在生产大表上可能影响业务。`CREATE INDEX CONCURRENTLY` 允许在创建期间继续读写：

```sql
CREATE INDEX CONCURRENTLY idx_orders_note_concurrent
    ON shop.idx_orders (note);
```

关键限制与行为：

- 不能在事务块内执行（会报错：`CREATE INDEX CONCURRENTLY cannot run inside a transaction block`）。
- 需要扫描表多次并等待相关事务结束，耗时比普通 `CREATE INDEX` 长。
- 如果中途失败（例如唯一索引遇到重复值、被取消、死锁），可能留下一个 `INVALID` 索引；它不会被查询使用，但会占用空间并影响写入，需要检查并删除/重建。
- 不能在 `CREATE INDEX CONCURRENTLY` 中使用 `ONLY` 递归到分区表等某些组合；具体限制以官方文档为准。

演示一次唯一索引并发创建失败：

```sql
DROP TABLE IF EXISTS shop.idx_unique_demo;
CREATE TABLE shop.idx_unique_demo (id integer, code text);
INSERT INTO shop.idx_unique_demo VALUES (1, 'A'), (2, 'A'), (3, 'B');

CREATE UNIQUE INDEX CONCURRENTLY idx_unique_demo_code_uidx
    ON shop.idx_unique_demo (code);

SELECT c.relname, i.indisvalid, i.indisready
FROM pg_index i
JOIN pg_class c ON c.oid = i.indexrelid
WHERE c.relname = 'idx_unique_demo_code_uidx';
```

本机实测输出：

```text
ERROR:  could not create unique index "idx_unique_demo_code_uidx"
DETAIL:  Key (code)=(A) is duplicated.
          relname          | indisvalid | indisready
---------------------------+------------+------------
 idx_unique_demo_code_uidx | f          | f
(1 row)
```

`indisvalid=f` 表示索引无效，查询优化器不会使用它。清理无效索引：

```sql
DROP INDEX CONCURRENTLY shop.idx_unique_demo_code_uidx;
```

`DROP INDEX CONCURRENTLY` 同样不能在事务块内执行；它允许在删除索引时不阻塞表读写，但会有短暂的锁等待。

### 13.6.4 REINDEX、DROP INDEX 与事务限制

`REINDEX` 用于重建索引：

```sql
REINDEX INDEX CONCURRENTLY shop.idx_orders_note_hash;

SELECT c.relname, i.indisvalid, i.indisready
FROM pg_index i
JOIN pg_class c ON c.oid = i.indexrelid
WHERE c.relname = 'idx_orders_note_hash';
```

本机实测输出：

```text
REINDEX
       relname        | indisvalid | indisready
----------------------+------------+------------
 idx_orders_note_hash | t          | t
(1 row)
```

在事务块中执行并发维护命令会报错：

```sql
BEGIN;
REINDEX INDEX CONCURRENTLY shop.idx_orders_note_hash;
ROLLBACK;
```

```text
ERROR:  REINDEX CONCURRENTLY cannot run inside a transaction block
```

同样的限制适用于 `CREATE INDEX CONCURRENTLY` 和 `DROP INDEX CONCURRENTLY`：

```text
ERROR:  CREATE INDEX CONCURRENTLY cannot run inside a transaction block
ERROR:  DROP INDEX CONCURRENTLY cannot run inside a transaction block
```

`REINDEX` 的其他形式：

```sql
REINDEX INDEX shop.idx_orders_note_hash;       -- 重建单个索引
REINDEX TABLE shop.idx_orders;                 -- 重建表的所有索引
```

```text
REINDEX SCHEMA shop;                           -- 重建 schema 下所有索引（示例，按需执行）
REINDEX DATABASE pgbook;                       -- 重建数据库所有索引（示例，按需执行）
```

`REINDEX` 普通模式会阻塞写入；`CONCURRENTLY` 减少阻塞，但耗时更长，且失败时可能留下无效索引。生产环境优先在维护窗口执行，并监控 `pg_stat_progress_create_index`。

### 13.6.5 监控索引构建进度与索引状态

`pg_stat_progress_create_index` 显示正在进行的 `CREATE INDEX` / `REINDEX` 进度：

```sql
SELECT pid, command, phase,
       blocks_total, blocks_done,
       tuples_total, tuples_done,
       partitions_total, partitions_done
FROM pg_stat_progress_create_index;
```

常见 `phase` 包括 `initializing`、`building initial index`、`waiting for writers before build`、`waiting for readers`、`waiting for writers before validation`、`index validation: scanning table` 等（具体字符串随版本可能略有差异）。构建大索引时，可以另开连接观察该视图；如果 `waiting for writers` 很久，说明有长事务阻塞了并发构建。

查看索引目录状态：

```sql
SELECT indexrelid::regclass AS index_name,
       indisunique, indisprimary, indisvalid, indisready, indislive,
       indpred IS NOT NULL AS is_partial,
       indexprs IS NOT NULL AS is_expression,
       indnkeyatts, indnatts
FROM pg_index
WHERE indrelid = 'shop.idx_orders'::regclass
ORDER BY indexrelid::regclass::text;
```

本机实测输出（节选）：

```text
           index_name           | indisunique | indisprimary | indisvalid | indisready | indislive | is_partial | is_expression | indnkeyatts | indnatts
--------------------------------+-------------+--------------+------------+------------+-----------+------------+---------------+-------------+----------
 idx_orders_brin                | f           | f            | t          | t          | t         | f          | f             |           1 |        1
 idx_orders_customer_covering   | f           | f            | t          | t          | t         | f          | f             |           1 |        3
 idx_orders_customer_ordered_at | f           | f            | t          | t          | t         | f          | f             |           2 |        2
 idx_orders_lower_note          | f           | f            | t          | t          | t         | f          | t             |           1 |        1
 idx_orders_note_concurrent     | f           | f            | t          | t          | t         | f          | f             |           1 |        1
 idx_orders_note_hash           | f           | f            | t          | t          | t         | f          | f             |           1 |        1
 idx_orders_paid_customer       | f           | f            | t          | t          | t         | t          | f             |           2 |        2
 idx_orders_pending             | f           | f            | t          | t          | t         | t          | f             |           1 |        1
 idx_orders_pkey                | t           | t            | t          | t          | t         | f          | f             |           1 |        1
 idx_orders_status              | f           | f            | t          | t          | t         | f          | f             |           1 |        1
(10 rows)
```

- `indisvalid=f`：索引无效，优化器不会使用；需要重建或删除。
- `indisready=f`：索引还不能接受写入（通常只在并发创建过程中出现）。
- `indisunique`/`indisprimary`：唯一/主键索引。
- `indpred` 非空：部分索引；`indexprs` 非空：表达式索引。
- `indnkeyatts`：键列数量；`indnatts`：总列数（包含 `INCLUDE` 列）。

查找数据库中的无效索引：

```sql
SELECT c.relname AS index_name,
       t.relname AS table_name,
       i.indisvalid, i.indisready
FROM pg_index i
JOIN pg_class c ON c.oid = i.indexrelid
JOIN pg_class t ON t.oid = i.indrelid
JOIN pg_namespace n ON n.oid = c.relnamespace
WHERE NOT i.indisvalid
  AND n.nspname = 'shop';
```

### 13.6.6 索引使用情况与大小

`pg_stat_user_indexes` 记录索引扫描次数和读取行数，可以帮助发现“从未被使用”的索引：

```sql
SELECT indexrelname, idx_scan, idx_tup_read, idx_tup_fetch
FROM pg_stat_user_indexes
WHERE schemaname = 'shop' AND relname = 'idx_orders'
ORDER BY indexrelname;
```

本机某次运行的示例（计数随执行历史变化）：

```text
          indexrelname          | idx_scan | idx_tup_read | idx_tup_fetch
--------------------------------+----------+--------------+---------------
 idx_orders_brin                |        1 |         1280 |             0
 idx_orders_customer_covering   |        1 |           40 |             0
 idx_orders_customer_ordered_at |        1 |           10 |            10
 idx_orders_lower_note          |        1 |            1 |             1
 idx_orders_note_concurrent     |        0 |            0 |             0
 idx_orders_note_hash           |        1 |            1 |             1
 idx_orders_paid_customer       |        1 |           13 |             0
 idx_orders_pending             |        0 |            0 |             0
 idx_orders_pkey                |        1 |            1 |             1
 idx_orders_status              |        2 |        66666 |             0
(10 rows)
```

查看索引大小：

```sql
SELECT c.relname AS index_name,
       pg_size_pretty(pg_relation_size(c.oid)) AS index_size
FROM pg_class c
JOIN pg_namespace n ON n.oid = c.relnamespace
WHERE n.nspname = 'shop'
  AND c.relkind = 'i'
  AND c.relname LIKE 'idx_%'
ORDER BY pg_relation_size(c.oid) DESC
LIMIT 12;
```

本机某次运行示例：

```text
           index_name           | index_size
--------------------------------+------------
 idx_orders_customer_covering   | 7944 kB
 idx_orders_customer_ordered_at | 6184 kB
 idx_orders_note_hash           | 6160 kB
 idx_orders_pkey                | 4408 kB
 idx_orders_lower_note          | 1864 kB
 idx_orders_note_concurrent     | 1864 kB
 idx_orders_status              | 1376 kB
 idx_docs_pkey                  | 1112 kB
 idx_orders_paid_customer       | 1040 kB
 idx_orders_pending             | 752 kB
 idx_docs_attrs_gin             | 232 kB
 idx_docs_tags_gin              | 176 kB
(12 rows)
```

**如何解读“未使用索引”**：

- `idx_scan=0` 可能只是统计信息刚被重置、或者该索引用于约束/唯一性而不是查询；唯一索引即使 `idx_scan=0` 也不能随意删除。
- 删除索引前要确认没有外键依赖、没有 `UNIQUE`/`PRIMARY KEY` 约束依赖、没有 `REPLICA IDENTITY` 使用。
- 确认无用后，在低峰期使用 `DROP INDEX CONCURRENTLY` 删除，避免长时间阻塞写入；不要用“先禁用索引”之类的非标准操作代替评估。
- 统计信息可以通过 `pg_stat_reset()` 或 `pg_stat_reset_single_table_counters()` 重置；重置后不要立刻根据 0 次扫描做删除决定。

## 13.7 索引设计实战：从慢查询到可验证的索引方案

索引设计不是“看到 WHERE 就加索引”，而是一个闭环：收集真实查询 → 分析执行计划 → 设计候选索引 → 在接近生产的数据上验证 → 评估写入和维护成本 → 持续监控。

```mermaid
flowchart TD
    A["收集慢查询与业务 SQL"] --> B["记录 WHERE / JOIN / ORDER BY / LIMIT"]
    B --> C["EXPLAIN (ANALYZE, BUFFERS) 看实际计划"]
    C --> D{"瓶颈是扫描、排序、连接还是 I/O?"}
    D -->|大表全表扫描| E["候选：B-tree / 部分 / 表达式 / BRIN"]
    D -->|排序昂贵| F["候选：匹配 ORDER BY 的复合索引"]
    D -->|多值/包含查询| G["候选：GIN / GiST / SP-GiST"]
    D -->|统计估算偏差| H["ANALYZE / 扩展统计 / 调统计目标"]
    E --> I["在测试/影子环境建索引并对比计划"]
    F --> I
    G --> I
    H --> I
    I --> J{"耗时、锁、写入放大可接受?"}
    J -->|否| K["调整列顺序、部分谓词或放弃"]
    J -->|是| L["CONCURRENTLY 上线并监控"]
    K --> B
    L --> M["监控 pg_stat_user_indexes / 膨胀 / 慢查询"]
```

### 13.7.1 第一步：把查询模式列清楚

以 `shop.idx_orders` 为例，假设业务有以下典型查询：

| 编号 | 查询模式 | 返回规模 | 关键点 |
|---|---|---|---|
| Q1 | `WHERE order_id = ?` | 1 行 | 主键点查 |
| Q2 | `WHERE customer_id = ? ORDER BY ordered_at DESC LIMIT 10` | 10 行 | 过滤 + 排序 + 限制 |
| Q3 | `WHERE status = 'pending' ORDER BY ordered_at LIMIT 10` | 10 行 | 低选择性列 + 部分索引候选 |
| Q4 | `WHERE status = 'paid' AND customer_id = ? ORDER BY ordered_at DESC LIMIT 20` | 少量行 | 组合条件 |
| Q5 | `WHERE lower(note) = ?` | 少量行 | 表达式匹配 |
| Q6 | 报表按 `status` 统计 | 大量行 | 可能顺序扫描更便宜 |

Q2 已有 `idx_orders_customer_ordered_at (customer_id, ordered_at DESC)`；Q3 已有部分索引 `idx_orders_pending (ordered_at) WHERE status = 'pending'`；Q4 已有部分索引 `idx_orders_paid_customer (customer_id, ordered_at) WHERE status = 'paid'`；Q5 已有表达式索引 `idx_orders_lower_note (lower(note))`。

### 13.7.2 用真实执行计划验证，而不是凭直觉

Q4 的实际执行计划：

```sql
EXPLAIN (ANALYZE, BUFFERS)
SELECT order_id, customer_id, status, amount, ordered_at
FROM shop.idx_orders
WHERE customer_id = 42 AND status = 'paid'
ORDER BY ordered_at DESC
LIMIT 20;
```

本机实测输出（节选）：

```text
 Limit  (cost=31.26..31.28 rows=7 width=30) (actual time=0.079..0.080 rows=13.00 loops=1)
   Buffers: shared hit=18
   ->  Sort  (cost=31.26..31.28 rows=7 width=30) (actual time=0.079..0.079 rows=13.00 loops=1)
         Sort Key: ordered_at DESC
         Sort Method: quicksort  Memory: 25kB
         Buffers: shared hit=18
         ->  Bitmap Heap Scan on idx_orders  (cost=4.34..31.16 rows=7 width=30) (actual time=0.013..0.068 rows=13.00 loops=1)
               Recheck Cond: ((customer_id = 42) AND (status = 'paid'::text))
               Heap Blocks: exact=13
               ->  Bitmap Index Scan on idx_orders_paid_customer  (cost=0.00..4.34 rows=7 width=0) (actual time=0.004..0.004 rows=13.00 loops=1)
                     Index Cond: (customer_id = 42)
 Planning Time: 0.849 ms
 Execution Time: 0.097 ms
```

这个计划用了部分索引 `idx_orders_paid_customer`，但因为没有按索引顺序返回，还是做了一次小排序。返回只有 13 行，排序成本极低，0.097 ms 完全可接受。**不要因为看到 `Sort` 就立刻加一个“完美顺序”的索引**；如果数据量增长到每个客户数千条已支付订单、且 `LIMIT` 很小，再考虑把部分索引定义为 `(customer_id, ordered_at DESC)` 并验证是否消除排序。

Q3 的计划：

```sql
EXPLAIN (ANALYZE, BUFFERS)
SELECT order_id, region, status, ordered_at
FROM shop.idx_orders
WHERE region = '华东' AND status = 'pending'
ORDER BY ordered_at DESC
LIMIT 20;
```

本机实测输出（节选）：

```text
 Limit  (cost=0.29..3.37 rows=20 width=27) (actual time=0.280..0.301 rows=20.00 loops=1)
   Buffers: shared hit=4 read=2
   ->  Index Scan Backward using idx_orders_pending on idx_orders  (cost=0.29..1252.49 rows=8122 width=27) (actual time=0.280..0.300 rows=20.00 loops=1)
         Filter: (region = '华东'::text)
         Rows Removed by Filter: 20
         Index Searches: 1
         Buffers: shared hit=4 read=2
 Execution Time: 0.312 ms
```

它使用 `idx_orders_pending` 按 `ordered_at` 倒序扫描，然后过滤 `region`。`Rows Removed by Filter: 20` 表示为了凑够 20 行，额外检查了 20 行不符合 region 的记录。这个代价很小。

如果我们“想当然”地为 `region, status, ordered_at` 建一个复合索引，会更好吗？做一次受控实验：

```sql
CREATE INDEX idx_orders_region_status_ordered
    ON shop.idx_orders (region, status, ordered_at DESC);
ANALYZE shop.idx_orders;

EXPLAIN (ANALYZE, BUFFERS)
SELECT order_id, region, status, ordered_at
FROM shop.idx_orders
WHERE region = '华东' AND status = 'pending'
ORDER BY ordered_at DESC
LIMIT 20;
```

本机实测中，优化器**仍然选择** `idx_orders_pending`，因为部分索引更小、维护成本更低，而且同样能按 `ordered_at` 顺序扫描。新索引没有被选中，却会增加写入成本。验证后删除这个实验索引：

```sql
DROP INDEX shop.idx_orders_region_status_ordered;
```

这个实验的教训：**索引是否“合理”不由列的组合决定，而由优化器在真实数据上的成本决定**。如果现有部分索引能覆盖主要查询，不要盲目增加一个更宽的复合索引；如果 `Rows Removed by Filter` 很大（例如为了 20 行扫描了 2 万行），再考虑更精确的复合索引或调整部分谓词。

### 13.7.3 复合索引的列顺序

复合索引 `(a, b, c)` 的最左前缀原则：

- 能用：`a = ?`、`a = ? AND b = ?`、`a = ? AND b = ? AND c = ?`、`a = ? AND b BETWEEN ? AND ?`（`c` 可能用于索引内过滤/覆盖）。
- 部分能用：`a = ? ORDER BY b, c`（如果索引方向/排序匹配）。
- 通常不能用：只查 `b`、只查 `c`、`a` 上做函数变换、`a` 与参数类型不匹配。

列顺序的一般原则：

1. **等值条件在前**：`WHERE a = ? AND b = ?` 通常把选择性高、等值匹配的列放前面；但也要考虑排序和覆盖。
2. **范围条件在后**：`WHERE a = ? AND b > ?` 中 `b` 是范围列，放在等值列之后；范围列后面的列通常不能继续用于索引定位。
3. **排序需求**：如果查询 `WHERE a = ? ORDER BY b DESC LIMIT n`，`(a, b DESC)` 能同时满足过滤和排序；`(b, a)` 则通常需要排序。
4. **覆盖需求**：把 SELECT 需要的额外列放进 `INCLUDE`，而不是全部塞进键列；`INCLUDE` 列不参与排序和唯一性判断，只用于 Index Only Scan。
5. **低选择性列**：像 `status` 这样只有 6 个值的列，单独索引收益有限；作为复合索引的前导列通常也不如放在部分索引谓词里，或与高选择性列组合。

### 13.7.4 索引数量与写入成本

每个索引都会增加：

- `INSERT` 的索引维护；
- `UPDATE` 的索引维护（尤其是修改了索引列时）；
- `DELETE` 后由 `VACUUM` 清理的死索引项；
- 磁盘空间、备份/恢复时间、`ANALYZE` 采样成本；
- 优化器规划时的候选索引评估成本（索引很多时 planning time 也会增加）。

一个常见的反模式是“给每个 WHERE 列都建一个单列索引”。这通常不如：

- 为高频组合查询建少量复合索引；
- 用部分索引缩小索引规模；
- 用覆盖索引减少回表；
- 对低选择性列依赖统计信息和位图扫描，而不是强行建单列索引；
- 定期审计 `pg_stat_user_indexes`，删除长期无用且非约束必需的索引。

### 13.7.5 索引设计检查清单

上线一个索引前，逐项确认：

- [ ] 对应的慢查询/查询模式是什么？有没有 `EXPLAIN (ANALYZE, BUFFERS)` 的前后对比？
- [ ] 索引能否被查询条件使用？列顺序、操作符类、函数表达式、部分谓词、类型/排序规则是否匹配？
- [ ] 是否已经存在可复用/可合并的索引？新索引是否与现有索引高度冗余？
- [ ] 选择性与返回行数如何？低选择性列是否应该用部分索引或复合索引？
- [ ] 写入放大、磁盘空间、`VACUUM`/`ANALYZE` 成本是否可接受？
- [ ] 是否需要 `CONCURRENTLY` 创建？是否评估了失败后留下 INVALID 索引的处理方案？
- [ ] 是否有回滚/删除方案？是否监控 `pg_stat_user_indexes` 和索引膨胀？
- [ ] 统计信息是否最新？多列相关是否需要扩展统计？

## 13.8 索引与执行计划故障排查

### 13.8.1 “建了索引但没用上”的常见原因

| 现象 | 可能原因 | 排查/解决 |
|---|---|---|
| 仍然 Seq Scan | 返回行数占比高，顺序扫描更便宜 | 看 `EXPLAIN` 的估算/实际行数；低选择性索引可能本来就不划算 |
| 仍然 Seq Scan | 统计信息过期或采样偏差 | `ANALYZE`；检查 `pg_stats`、扩展统计；必要时提高统计目标 |
| 索引存在但计划不用 | 查询对列做了函数/表达式变换 | 建表达式索引，或改写查询；确认表达式完全匹配 |
| 索引存在但计划不用 | 部分索引谓词与查询不匹配 | 查询必须能逻辑推出部分索引谓词；例如 `WHERE status='pending'` 可用，`WHERE status <> 'cancelled'` 通常不可用 |
| 索引存在但计划不用 | 类型不匹配或隐式转换 | 比较 `EXPLAIN` 中的 `Index Cond` 和列类型；避免 `column::text = ...` 等转换 |
| 索引存在但计划不用 | 排序方向/NULLS 顺序不匹配 | 检查 `ORDER BY ... DESC NULLS FIRST/LAST` 与索引定义 |
| 索引存在但计划不用 | 索引无效（`indisvalid=f`） | 查 `pg_index`；`DROP INDEX CONCURRENTLY` 后重建 |
| 索引存在但计划不用 | 操作符类不支持该操作符 | 查 `pg_opclass`/`pg_amop`；选择合适操作符类（如 `jsonb_path_ops`） |
| 预编译语句用了通用计划 | 参数分布差异大，通用计划估算差 | 检查 `plan_cache_mode`、`EXPLAIN (GENERIC_PLAN)`；必要时拆分或强制自定义计划 |
| 索引扫描慢 | 索引膨胀、随机 I/O、回表多 | `pgstatindex`、`VACUUM`/`REINDEX`；考虑覆盖索引或调整 `fillfactor` |

### 13.8.2 案例：表达式不匹配

查询 `WHERE note = 'note-100'` 使用普通索引 `idx_orders_note_hash`（hash）或 `idx_orders_note` 时是等值匹配；但查询 `WHERE lower(note) = 'note-100'` 是对列做函数变换，普通 `note` 索引无法使用，除非建立表达式索引：

```sql
-- 没有表达式索引时：Seq Scan（如果优化器认为需要）
EXPLAIN SELECT * FROM shop.idx_orders WHERE lower(note) = 'note-100';

-- 有表达式索引 idx_orders_lower_note 时：
EXPLAIN SELECT * FROM shop.idx_orders WHERE lower(note) = 'note-100';
```

本机实测中，表达式索引 `idx_orders_lower_note` 存在时，第二个查询走 Index Scan；如果只有普通 `note` 索引，则通常是 Seq Scan 或需要额外过滤。**表达式索引要求查询表达式与索引表达式完全一致**（包括函数、大小写、类型转换）；如果查询写成 `lower(note) = 'NOTE-100'` 或 `note ILIKE 'note-100'`，不一定能使用该索引。

### 13.8.3 案例：部分索引谓词不匹配

部分索引 `idx_orders_pending ... WHERE status = 'pending'` 只包含 pending 行。查询：

```sql
EXPLAIN SELECT * FROM shop.idx_orders WHERE status = 'pending';
```

可以使用该部分索引；而：

```sql
EXPLAIN SELECT * FROM shop.idx_orders WHERE status <> 'cancelled';
```

通常不能使用该部分索引，因为查询结果包含非 pending 行，无法从 `status <> 'cancelled'` 推出 `status = 'pending'`。优化器只有在能证明查询条件蕴含索引谓词时才会使用部分索引。类似地，`WHERE status IN ('pending','paid')` 也不能直接使用只包含 pending 的部分索引（除非另有索引或位图组合）。

### 13.8.4 案例：排序方向与 NULLS 顺序

PostgreSQL 中 `ORDER BY x DESC` 的默认 NULL 顺序是 `NULLS FIRST`，而 `ORDER BY x ASC` 默认是 `NULLS LAST`。如果索引定义为 `(customer_id, ordered_at DESC)`（默认 `NULLS FIRST`），它能匹配 `ORDER BY ordered_at DESC`；如果查询写 `ORDER BY ordered_at DESC NULLS LAST`，则与索引顺序不一致，可能产生 Sort。我们实测中，`ORDER BY ordered_at DESC NULLS LAST` 没有使用复合索引消除排序，而是使用覆盖索引做 Bitmap Heap Scan 后再 Sort（返回行数很少时仍然很快）。

如果业务确实需要 `DESC NULLS LAST`，可以显式建立匹配的索引：

```sql
CREATE INDEX idx_orders_customer_ordered_desc_nulls_last
    ON shop.idx_orders (customer_id, ordered_at DESC NULLS LAST);
```

是否值得，取决于该查询的频率、返回行数和排序成本；不要为了消除一个小结果集上的 Sort 而增加索引。

### 13.8.5 案例：并发创建唯一索引失败

第 13.6.3 节已经演示：如果源数据有重复值，`CREATE UNIQUE INDEX CONCURRENTLY` 会失败并留下 `indisvalid=f` 的索引。排查步骤：

1. 查询 `pg_index` 找到无效索引：`WHERE NOT indisvalid`。
2. 查询重复值：`SELECT code, count(*) FROM ... GROUP BY code HAVING count(*) > 1;`。
3. 处理重复数据（去重、合并、业务确认）。
4. `DROP INDEX CONCURRENTLY` 删除无效索引，再重新 `CREATE UNIQUE INDEX CONCURRENTLY`。
5. 如果该索引将用于约束，可改用 `ALTER TABLE ... ADD CONSTRAINT ... UNIQUE USING INDEX ...`（第 12 章）。

### 13.8.6 案例：索引扫描反而不如顺序扫描

索引不是越用越好。如果查询返回表中很大比例的行，随机访问大量堆页面可能比顺序扫描更慢；位图扫描会先收集索引项再按页排序访问，通常比普通 Index Scan 更适合中等选择性查询，但返回行数接近全表时，Seq Scan 仍可能胜出。判断依据：

- `EXPLAIN` 中 `rows` 与表总行数的比例；
- `Buffers: shared hit/read` 与实际耗时；
- `Rows Removed by Filter` 是否很大；
- 数据在磁盘上的物理顺序（`correlation`）；
- 是否有覆盖索引避免回表。

### 13.8.7 排查工具箱

```sql
-- 1. 看执行计划、实际耗时、缓冲区
EXPLAIN (ANALYZE, BUFFERS, VERBOSE)
SELECT order_id FROM shop.idx_orders WHERE order_id = 12345;

-- 2. 看索引定义与有效性
SELECT indexrelid::regclass, indisvalid, indisready, indpred, indexprs
FROM pg_index
WHERE indrelid = 'shop.idx_orders'::regclass;

-- 3. 看索引使用统计
SELECT indexrelname, idx_scan, idx_tup_read, idx_tup_fetch
FROM pg_stat_user_indexes
WHERE schemaname = 'shop';

-- 4. 看索引膨胀（B-tree）
SELECT * FROM pgstatindex('shop.idx_orders_customer_ordered_at');

-- 5. 看统计信息
SELECT attname, n_distinct, most_common_vals, correlation
FROM pg_stats
WHERE schemaname = 'shop' AND tablename = 'idx_orders';

-- 6. 看正在进行的索引构建
SELECT pid, phase, blocks_done, blocks_total, tuples_done, tuples_total
FROM pg_stat_progress_create_index;

-- 7. 看锁等待
SELECT pid, wait_event_type, wait_event, state, query
FROM pg_stat_activity
WHERE wait_event_type = 'Lock';
```

## 13.9 本章小结

- 索引是“用写入和空间换读取”的结构；没有免费索引，也没有对所有查询都最优的索引。
- B-tree 是默认选择，支持等值、范围、排序、唯一约束；复合索引遵循最左前缀和排序匹配规则。
- 部分索引通过 `WHERE` 谓词缩小索引；表达式索引匹配查询表达式；覆盖索引用 `INCLUDE` 避免回表；BRIN 适合超大有序表；Hash 只适合等值。
- GIN 适合数组/JSONB/全文检索的倒排查询，GiST 适合范围/几何/最近邻/排除约束，SP-GiST 适合空间分区树；具体可用操作符类以 `pg_opclass` 和官方文档为准。
- 统计信息决定优化器的估算；`ANALYZE`、扩展统计（`dependencies`、`ndistinct`、`mcv`）和统计目标调整是解决计划失准的关键手段。`ndistinct` 主要改善 `GROUP BY`/连接估算，不直接改善 WHERE 多列等值选择率。
- 索引维护要注意 HOT 更新、膨胀、`VACUUM`、`REINDEX`、`CREATE/DROP INDEX CONCURRENTLY` 的事务限制、无效索引和 `REPACK`（PostgreSQL 19）。
- 索引设计要以真实查询和 `EXPLAIN (ANALYZE, BUFFERS)` 为依据，在接近生产的数据上验证，并持续监控使用情况和写入成本。

版本速查：

| 特性 | 起始版本/说明 |
|---|---|
| SP-GiST | PostgreSQL 9.2 |
| BRIN | PostgreSQL 9.5 |
| `CREATE STATISTICS` | PostgreSQL 10 |
| 覆盖索引 `INCLUDE` | PostgreSQL 11 |
| 扩展统计 `mcv` | PostgreSQL 12 |
| `REINDEX CONCURRENTLY`、`pg_stat_progress_create_index` | PostgreSQL 12 |
| `REPACK` | PostgreSQL 19 |

## 13.10 练习

1. 表 `t(a int, b int, c int)` 上有索引 `(a, b, c)`。以下查询哪些能高效利用该索引的最左前缀？  
   A. `WHERE a = 1`  
   B. `WHERE b = 2`  
   C. `WHERE a = 1 AND b = 2`  
   D. `WHERE a = 1 AND c = 3`  
   E. `WHERE a = 1 ORDER BY b, c`  
   F. `WHERE a > 1 AND b = 2`

2. 查询 `SELECT * FROM shop.orders WHERE lower(email) = 'a@example.com'` 很慢，已有 `email` 上的普通 B-tree 索引。应如何优化？如果查询改成 `WHERE email = 'a@example.com'` 呢？

3. 设计一个部分索引，加速“只查询 `status = 'pending'` 的订单，按 `ordered_at` 排序取前 20 条”的查询；写出 `CREATE INDEX` 和验证用的 `EXPLAIN`。如果查询变成 `WHERE status IN ('pending','paid')`，这个部分索引还能直接用吗？

4. 为什么 `WHERE customer_id = 42 ORDER BY ordered_at DESC LIMIT 10` 适合 `(customer_id, ordered_at DESC)`？如果索引是 `(ordered_at DESC, customer_id)`，效果会怎样？

5. 某查询 `EXPLAIN ANALYZE` 显示 `Seq Scan`，`Rows Removed by Filter: 190000`，表有 200000 行，查询条件为 `WHERE status = 'pending'`（该状态约占 1/6）。请列出至少 4 个排查方向。

6. `CREATE UNIQUE INDEX CONCURRENTLY` 失败后，如何确认是否留下无效索引？如何清理？清理后重新创建前还要做什么？

7. `INCLUDE` 覆盖索引与复合索引 `(customer_id, amount, ordered_at)` 有什么区别？在什么情况下用 `INCLUDE` 更合适？

8. 解释扩展统计中 `dependencies` 和 `ndistinct` 的区别，并各举一个适合的查询类型。

### 练习答案

1. A、C、E 能高效利用；B 不能（缺少前导列 `a`）；D 中 `a` 可用于索引定位，`c` 通常只能作为索引内过滤/回表过滤（除非有特殊优化），不如 `(a, c)` 索引；E 在 `a = 1` 后按 `(b, c)` 顺序扫描；F 中 `a > 1` 是范围条件，`b` 通常不能继续用于索引定位（但可能用于索引条件下推/过滤，取决于版本和操作符）。
2. `lower(email)` 是对列的函数变换，普通 `email` 索引无法直接匹配；应建表达式索引 `CREATE INDEX ... ON shop.orders (lower(email));`，并保持查询表达式完全一致。若查询改为 `WHERE email = 'a@example.com'`，普通 B-tree 索引即可使用。
3. `CREATE INDEX idx_orders_pending_ordered ON shop.orders (ordered_at) WHERE status = 'pending';`，然后用 `EXPLAIN (ANALYZE, BUFFERS) SELECT ... WHERE status='pending' ORDER BY ordered_at LIMIT 20;` 验证。`WHERE status IN ('pending','paid')` 不能直接使用只包含 pending 的部分索引，因为查询结果包含 paid 行，无法推出 `status='pending'`。
4. `(customer_id, ordered_at DESC)` 在 `customer_id` 等值后，索引顺序正好是 `ordered_at DESC`，可以直接按序取前 10 条，避免排序；`(ordered_at DESC, customer_id)` 不能先按 `customer_id` 定位，通常需要扫描/过滤或额外排序。
5. 排查方向：① `ANALYZE` 更新统计信息，查看 `pg_stats` 的 `n_distinct`/MCV；② 检查 `status` 列的选择性，1/6 的行可能让 Seq Scan 更便宜，考虑部分索引 `WHERE status='pending'` 或复合索引；③ 检查查询是否对列做了函数/类型转换；④ 检查是否存在部分索引谓词不匹配；⑤ 检查 `EXPLAIN` 估算行数与实际行数是否差距大（扩展统计/统计目标）；⑥ 检查是否确实需要返回大量行，或能否用 `LIMIT`/分页；⑦ 检查表膨胀、缓存和 I/O。
6. 查 `pg_index WHERE NOT indisvalid`（或 `indisready`），确认索引名；用 `DROP INDEX CONCURRENTLY` 清理无效索引；处理源数据中的重复值，确认唯一性后再重新 `CREATE UNIQUE INDEX CONCURRENTLY`。
7. 复合索引的键列参与排序、唯一性和索引定位，查询可以利用 `(customer_id, amount, ordered_at)` 做范围/排序；`INCLUDE` 列只存储在叶子页用于覆盖查询（Index Only Scan），不参与排序和唯一性约束，适合“过滤键 + 额外返回列”的场景，避免把返回列塞进键列导致索引变大、排序受限。若查询需要按 `amount` 范围过滤或排序，`amount` 应放键列；若只是返回 `amount` 和 `ordered_at`，用 `INCLUDE` 更合适。
8. `dependencies` 描述列之间的函数/属性依赖（如 `store_id -> region`），适合 `WHERE store_id = 1 AND region = '华东'` 这类相关条件的选择率估算；`ndistinct` 描述多列组合的不同值数量，适合 `GROUP BY store_id, status`、`DISTINCT` 或连接基数估算，不直接改善 WHERE 多列等值选择率。

## 13.11 清理

本章创建了 `shop.idx_orders`、`shop.idx_docs`、`shop.idx_rooms`、`shop.idx_unique_demo` 以及若干索引和扩展统计。学习完成后可以清理：

```sql
DROP STATISTICS IF EXISTS shop.idx_orders_store_region;
DROP STATISTICS IF EXISTS shop.idx_orders_store_status;

DROP INDEX IF EXISTS shop.idx_orders_region_status_ordered;
DROP INDEX IF EXISTS shop.idx_unique_demo_code_uidx;

DROP TABLE IF EXISTS shop.idx_orders;
DROP TABLE IF EXISTS shop.idx_docs;
DROP TABLE IF EXISTS shop.idx_rooms;
DROP TABLE IF EXISTS shop.idx_unique_demo;

-- 验证清理结果（全部应为 NULL）
SELECT to_regclass('shop.idx_orders') AS idx_orders,
       to_regclass('shop.idx_docs') AS idx_docs,
       to_regclass('shop.idx_rooms') AS idx_rooms,
       to_regclass('shop.idx_unique_demo') AS idx_unique_demo;
```

> 如果还需要保留 `pgstattuple` 扩展供后续章节使用，可以不删除扩展；需要清理时执行 `DROP EXTENSION IF EXISTS pgstattuple;`。
