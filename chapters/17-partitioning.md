# 第 17 章 分区表

当一张表从几百万行增长到几亿行时，很多原本“正常”的操作会逐渐变得昂贵：

- 查询只关心最近一个月的数据，却要扫描整张历史表；
- 删除三年前的数据需要执行大批量 `DELETE`，产生大量 WAL 和死元组；
- 每次 `VACUUM` 都要遍历所有历史数据，维护窗口越来越长；
- 索引越来越大，缓存命中率下降，写入和查询都变慢；
- 备份、恢复和主从同步的时间越来越难以接受。

分区表（Partitioning）解决的不是“让单行查询更快”这个问题，而是把一张逻辑上的大表拆成多个物理上的小表，让查询、维护和生命周期管理能够按分区进行。PostgreSQL 的声明式分区（Declarative Partitioning）自 PostgreSQL 10 起提供，之后每个版本都在补齐约束、索引、触发器和运维能力。本章以 PostgreSQL 19 为准，覆盖 RANGE、LIST、HASH 三种分区方式、子分区、分区裁剪、分区维护、索引与约束限制，以及生产环境中的最佳实践。

> **本章约定**
>
> - 示例在 `shop` schema 下运行，使用本地 PostgreSQL 19 验证。
> - 声明式分区自 PostgreSQL 10 起支持；分区表上的主键、外键、索引和触发器自 PostgreSQL 11 起逐步完善；`DETACH PARTITION CONCURRENTLY` 自 PostgreSQL 14 起支持。
> - PostgreSQL 19 新增了 `COPY TO` 对分区表的支持，以及 `vacuumdb --analyze-only` / `--analyze-in-stages` 在未指定目标表时包含分区表的行为；使用旧版本时需要注意。
> - 分区表在 PostgreSQL 19 中仍没有内置的 `SPLIT PARTITION` / `MERGE PARTITION` 语法；分区拆分与合并需要自行建表、迁移数据并替换分区。
> - 文中的执行计划使用 `EXPLAIN (COSTS OFF)` 或 `EXPLAIN (ANALYZE, COSTS OFF)`；实际代价、时间和行数会随数据与环境变化。

---

## 17.0 本章准备

### 17.0.1 演示对象一览

本章使用一组相互关联的分区表演示订单、客户、会话、事件和运维操作：

| 表 | 分区方式 | 用途 |
|---|---|---|
| `shop.part_orders` | RANGE(`order_date`) | 按月分区订单，演示路由、裁剪、默认分区 |
| `shop.part_order_items` | RANGE(`order_date`) | 订单明细，用于分区连接和分区聚合 |
| `shop.part_customers` | LIST(`region`) | 按区域列表分区 |
| `shop.part_regions` | LIST(`region`) | 演示 `NULL` 分区 |
| `shop.part_sessions` | HASH(`user_id`) | 演示哈希分区 |
| `shop.part_events` | RANGE(`event_date`) + LIST(`region`) | 二级子分区 |
| `shop.part_maint` | RANGE(`created_at`) | 演示 DETACH / ATTACH / 自动建分区 |
| `shop.part_trunc` | RANGE(`created_at`) | 演示 TRUNCATE 行为 |
| `shop.part_attach_demo` | RANGE(`created_at`) | 演示 DEFAULT 分区冲突 |
| `shop.part_order_notes` | 普通表 | 演示外键引用分区表 |
| `shop.part_index_demo` | RANGE(`created_at`) | 演示分区索引的创建与 ATTACH |
| `shop.part_copy_demo` | RANGE(`created_at`) | 演示 `COPY` 进出分区表 |
| `shop.part_list_strict` | LIST(`region`) | 演示无匹配分区时的错误 |
| `shop.part_hash_gap` | HASH(`user_id`) | 演示哈希分区缺余数时的错误 |

### 17.0.2 准备脚本

在 `psql` 中执行下面的脚本。脚本会先删除并重建本章对象，可以重复执行。为了便于演示“预期错误”，本章没有开启 `ON_ERROR_STOP`；遇到错误后 `psql` 会继续执行后续语句。

```sql
DROP TABLE IF EXISTS
    shop.part_order_items,
    shop.part_orders,
    shop.part_customers,
    shop.part_regions,
    shop.part_sessions,
    shop.part_events,
    shop.part_maint,
    shop.part_trunc,
    shop.part_attach_demo,
    shop.part_order_notes,
    shop.part_index_demo,
    shop.part_copy_demo,
    shop.part_list_strict,
    shop.part_hash_gap
CASCADE;

-- 1. RANGE 分区：按月分区订单
CREATE TABLE shop.part_orders (
    order_id bigint NOT NULL,
    customer_id int NOT NULL,
    region text NOT NULL,
    status text NOT NULL DEFAULT 'pending',
    amount numeric(12,2) NOT NULL CHECK (amount >= 0),
    order_date date NOT NULL,
    created_at timestamptz NOT NULL DEFAULT now(),
    PRIMARY KEY (order_id, order_date)
) PARTITION BY RANGE (order_date);

CREATE TABLE shop.part_orders_2025_01 PARTITION OF shop.part_orders
    FOR VALUES FROM ('2025-01-01') TO ('2025-02-01');
CREATE TABLE shop.part_orders_2025_02 PARTITION OF shop.part_orders
    FOR VALUES FROM ('2025-02-01') TO ('2025-03-01');
CREATE TABLE shop.part_orders_2025_03 PARTITION OF shop.part_orders
    FOR VALUES FROM ('2025-03-01') TO ('2025-04-01');
CREATE TABLE shop.part_orders_2025_04 PARTITION OF shop.part_orders
    FOR VALUES FROM ('2025-04-01') TO ('2025-05-01');
CREATE TABLE shop.part_orders_default PARTITION OF shop.part_orders DEFAULT;

-- 2. 订单明细：与订单使用相同的范围分区键
CREATE TABLE shop.part_order_items (
    item_id bigint NOT NULL,
    order_id bigint NOT NULL,
    order_date date NOT NULL,
    product_id int NOT NULL,
    quantity int NOT NULL CHECK (quantity > 0),
    unit_price numeric(12,2) NOT NULL CHECK (unit_price >= 0),
    PRIMARY KEY (item_id, order_date)
) PARTITION BY RANGE (order_date);

CREATE TABLE shop.part_order_items_2025_01 PARTITION OF shop.part_order_items
    FOR VALUES FROM ('2025-01-01') TO ('2025-02-01');
CREATE TABLE shop.part_order_items_2025_02 PARTITION OF shop.part_order_items
    FOR VALUES FROM ('2025-02-01') TO ('2025-03-01');
CREATE TABLE shop.part_order_items_2025_03 PARTITION OF shop.part_order_items
    FOR VALUES FROM ('2025-03-01') TO ('2025-04-01');
CREATE TABLE shop.part_order_items_2025_04 PARTITION OF shop.part_order_items
    FOR VALUES FROM ('2025-04-01') TO ('2025-05-01');

-- 3. LIST 分区：按区域
CREATE TABLE shop.part_customers (
    customer_id int NOT NULL,
    region text NOT NULL,
    name text NOT NULL,
    PRIMARY KEY (customer_id, region)
) PARTITION BY LIST (region);

CREATE TABLE shop.part_customers_east_south PARTITION OF shop.part_customers
    FOR VALUES IN ('east', 'south');
CREATE TABLE shop.part_customers_west PARTITION OF shop.part_customers
    FOR VALUES IN ('west');
CREATE TABLE shop.part_customers_default PARTITION OF shop.part_customers DEFAULT;

-- 4. LIST 分区与 NULL 分区
CREATE TABLE shop.part_regions (
    region text,
    note text
) PARTITION BY LIST (region);

CREATE TABLE shop.part_regions_east_south PARTITION OF shop.part_regions
    FOR VALUES IN ('east', 'south');
CREATE TABLE shop.part_regions_west PARTITION OF shop.part_regions
    FOR VALUES IN ('west');
CREATE TABLE shop.part_regions_null PARTITION OF shop.part_regions
    FOR VALUES IN (NULL);
CREATE TABLE shop.part_regions_default PARTITION OF shop.part_regions DEFAULT;

-- 5. HASH 分区
CREATE TABLE shop.part_sessions (
    session_id bigint NOT NULL,
    user_id int NOT NULL,
    started_at timestamptz NOT NULL DEFAULT now(),
    PRIMARY KEY (session_id, user_id)
) PARTITION BY HASH (user_id);

CREATE TABLE shop.part_sessions_0 PARTITION OF shop.part_sessions
    FOR VALUES WITH (MODULUS 4, REMAINDER 0);
CREATE TABLE shop.part_sessions_1 PARTITION OF shop.part_sessions
    FOR VALUES WITH (MODULUS 4, REMAINDER 1);
CREATE TABLE shop.part_sessions_2 PARTITION OF shop.part_sessions
    FOR VALUES WITH (MODULUS 4, REMAINDER 2);
CREATE TABLE shop.part_sessions_3 PARTITION OF shop.part_sessions
    FOR VALUES WITH (MODULUS 4, REMAINDER 3);

-- 6. 二级分区：先按月 RANGE，再按区域 LIST
CREATE TABLE shop.part_events (
    event_id bigint NOT NULL,
    event_date date NOT NULL,
    region text NOT NULL,
    payload jsonb,
    PRIMARY KEY (event_id, event_date, region)
) PARTITION BY RANGE (event_date);

CREATE TABLE shop.part_events_2025_01 PARTITION OF shop.part_events
    FOR VALUES FROM ('2025-01-01') TO ('2025-02-01')
    PARTITION BY LIST (region);
CREATE TABLE shop.part_events_2025_01_east PARTITION OF shop.part_events_2025_01
    FOR VALUES IN ('east', 'south');
CREATE TABLE shop.part_events_2025_01_west PARTITION OF shop.part_events_2025_01
    FOR VALUES IN ('west');
CREATE TABLE shop.part_events_2025_01_default PARTITION OF shop.part_events_2025_01
    DEFAULT;

CREATE TABLE shop.part_events_2025_02 PARTITION OF shop.part_events
    FOR VALUES FROM ('2025-02-01') TO ('2025-03-01')
    PARTITION BY LIST (region);
CREATE TABLE shop.part_events_2025_02_east PARTITION OF shop.part_events_2025_02
    FOR VALUES IN ('east', 'south');
CREATE TABLE shop.part_events_2025_02_west PARTITION OF shop.part_events_2025_02
    FOR VALUES IN ('west');
CREATE TABLE shop.part_events_2025_02_default PARTITION OF shop.part_events_2025_02
    DEFAULT;

-- 7. 运维演示表
CREATE TABLE shop.part_maint (
    id int NOT NULL,
    created_at date NOT NULL,
    PRIMARY KEY (id, created_at)
) PARTITION BY RANGE (created_at);
CREATE TABLE shop.part_maint_2025_01 PARTITION OF shop.part_maint
    FOR VALUES FROM ('2025-01-01') TO ('2025-02-01');
CREATE TABLE shop.part_maint_2025_02 PARTITION OF shop.part_maint
    FOR VALUES FROM ('2025-02-01') TO ('2025-03-01');
CREATE TABLE shop.part_maint_2025_03 PARTITION OF shop.part_maint
    FOR VALUES FROM ('2025-03-01') TO ('2025-04-01');

CREATE TABLE shop.part_trunc (
    id int NOT NULL,
    created_at date NOT NULL
) PARTITION BY RANGE (created_at);
CREATE TABLE shop.part_trunc_2025_01 PARTITION OF shop.part_trunc
    FOR VALUES FROM ('2025-01-01') TO ('2025-02-01');
CREATE TABLE shop.part_trunc_2025_02 PARTITION OF shop.part_trunc
    FOR VALUES FROM ('2025-02-01') TO ('2025-03-01');

CREATE TABLE shop.part_attach_demo (
    id int NOT NULL,
    created_at date NOT NULL
) PARTITION BY RANGE (created_at);
CREATE TABLE shop.part_attach_demo_2025_01 PARTITION OF shop.part_attach_demo
    FOR VALUES FROM ('2025-01-01') TO ('2025-02-01');
CREATE TABLE shop.part_attach_demo_default PARTITION OF shop.part_attach_demo DEFAULT;

-- 8. 外键、索引、COPY 演示表
CREATE TABLE shop.part_order_notes (
    note_id int PRIMARY KEY,
    order_id bigint NOT NULL,
    order_date date NOT NULL,
    note text NOT NULL
);

CREATE TABLE shop.part_index_demo (
    id int NOT NULL,
    created_at date NOT NULL,
    status text NOT NULL,
    PRIMARY KEY (id, created_at)
) PARTITION BY RANGE (created_at);
CREATE TABLE shop.part_index_demo_2025_01 PARTITION OF shop.part_index_demo
    FOR VALUES FROM ('2025-01-01') TO ('2025-02-01');
CREATE TABLE shop.part_index_demo_2025_02 PARTITION OF shop.part_index_demo
    FOR VALUES FROM ('2025-02-01') TO ('2025-03-01');

CREATE TABLE shop.part_copy_demo (
    id int NOT NULL,
    created_at date NOT NULL,
    note text
) PARTITION BY RANGE (created_at);
CREATE TABLE shop.part_copy_demo_2025_01 PARTITION OF shop.part_copy_demo
    FOR VALUES FROM ('2025-01-01') TO ('2025-02-01');
CREATE TABLE shop.part_copy_demo_2025_02 PARTITION OF shop.part_copy_demo
    FOR VALUES FROM ('2025-02-01') TO ('2025-03-01');

-- 9. 故意缺少分区或余数不完整的演示表
CREATE TABLE shop.part_list_strict (
    region text NOT NULL,
    note text
) PARTITION BY LIST (region);
CREATE TABLE shop.part_list_strict_east PARTITION OF shop.part_list_strict
    FOR VALUES IN ('east');
CREATE TABLE shop.part_list_strict_west PARTITION OF shop.part_list_strict
    FOR VALUES IN ('west');

CREATE TABLE shop.part_hash_gap (
    id int NOT NULL,
    user_id int NOT NULL
) PARTITION BY HASH (user_id);
CREATE TABLE shop.part_hash_gap_0 PARTITION OF shop.part_hash_gap
    FOR VALUES WITH (MODULUS 4, REMAINDER 0);
CREATE TABLE shop.part_hash_gap_1 PARTITION OF shop.part_hash_gap
    FOR VALUES WITH (MODULUS 4, REMAINDER 1);
```

准备脚本会输出一串 `DROP TABLE` 和 `CREATE TABLE`；只要没有错误，表结构就已经就绪。

---

## 17.1 分区表的概念与选型

### 17.1.1 分区表解决什么问题

分区表把一张逻辑表拆成多个物理分区，每个分区本身是一张普通表，但通过父表统一访问：

```mermaid
flowchart TD
    Q[应用查询: WHERE order_date >= '2025-02-01' AND order_date < '2025-03-01'] --> P[父表 shop.part_orders]
    P -->|分区裁剪| P2[part_orders_2025_02]
    P -.->|不扫描| P1[part_orders_2025_01]
    P -.->|不扫描| P3[part_orders_2025_03]
    P -.->|不扫描| P4[part_orders_2025_04]
    P -.->|不扫描| PD[part_orders_default]
```

分区带来的主要收益：

1. **分区裁剪（Partition Pruning）**：当查询条件包含分区键时，优化器可以跳过不可能包含数据的分区，只扫描少数分区。
2. **更小的索引和更少的页面**：每个分区独立建索引，查询和 `VACUUM` 面对的是一棵更小的 B-tree。
3. **低成本的数据生命周期管理**：删除旧数据可以通过 `DETACH` + `DROP` 或 `TRUNCATE` 完成，避免大批量 `DELETE` 带来的 WAL、锁和膨胀。
4. **分区级并行与维护**：可以针对单个分区重建索引、`ANALYZE`、备份或迁移；分区足够独立时还能做分区级连接和聚合。
5. **冷热数据分层**：近期分区放在高速存储，历史分区放在低成本存储，甚至可以把历史分区迁移到归档库。

但分区不是免费的：

- 分区越多，查询规划时间越长，元数据、锁和内存开销越大；
- 跨分区查询仍然要扫描所有相关分区，分区裁剪依赖查询条件；
- 唯一约束和主键必须包含分区键，跨分区的全局唯一性需要应用层或其他表保证；
- 外键、触发器、索引和分区维护都有额外限制；
- 需要自动化创建未来分区和清理历史分区，否则默认分区会变成性能瓶颈或写入失败。

### 17.1.2 什么时候适合分区

下面的决策图可以作为初步判断：

```mermaid
flowchart TD
    A[表很大且增长快] --> B{查询是否经常按某个维度过滤?}
    B -- 否 --> Z[先考虑索引/归档/查询改造]
    B -- 是 --> C{是否按时间或枚举值删除/归档?}
    C -- 是 --> D[优先 RANGE/LIST 分区]
    C -- 否 --> E{是否需要把写入均匀打散?}
    E -- 是 --> F[考虑 HASH 分区]
    E -- 否 --> G[评估分区裁剪和运维收益后再决定]
    D --> H{分区键是否常出现在 JOIN/聚合条件中?}
    H -- 是 --> I[可同时评估 partitionwise join/aggregate]
    H -- 否 --> J[分区仍有裁剪/维护收益]
```

经验法则：

- **时间序列数据**（订单、日志、账单、监控、消息）通常按月或按周做 RANGE 分区；
- **离散分类数据**（区域、租户、状态、业务线）适合 LIST 分区；
- **需要均匀打散且按某个 ID 查询**的场景适合 HASH 分区；
- 如果表只有几十万行，或者查询模式与分区键无关，分区可能带来更多规划开销而没有收益，应先考虑索引、归档和查询优化；
- 分区键应尽量出现在核心查询的 `WHERE`、`JOIN` 和 `GROUP BY` 条件中；否则查询会扫描所有分区。

### 17.1.3 声明式分区与继承表

PostgreSQL 支持两种分区实现方式：

| 方式 | 特点 | 适用场景 |
|---|---|---|
| 声明式分区（`PARTITION BY`） | 由 PostgreSQL 自动路由、裁剪、管理分区边界和约束；语法和工具支持完善 | 绝大多数新项目 |
| 传统继承（`INHERITS`）+ 触发器/规则 | 手工管理子表、路由和约束；灵活但容易出错 | 兼容旧系统或特殊需求 |

本章只讨论声明式分区。声明式分区自 PostgreSQL 10 起支持；PostgreSQL 11 增加了分区表上的主键、外键、索引和触发器支持；PostgreSQL 14 增加了 `DETACH PARTITION CONCURRENTLY`。使用更早版本时，很多本章示例不可用。

---

## 17.2 RANGE 分区：时间序列的默认选择

### 17.2.1 创建范围分区表

RANGE 分区按分区键的连续区间划分。分区键可以是一列或多列，也可以是表达式（但主键/唯一约束必须包含全部分区键列，且不能是表达式）。每个分区的边界用 `FOR VALUES FROM (下界) TO (上界)` 指定：

- 下界是包含的（inclusive）；
- 上界是不包含的（exclusive）；
- `MINVALUE` 和 `MAXVALUE` 可以表示无穷下界/上界，但通常不建议依赖它们；
- 分区边界必须互不重叠，且同一父表下不能有重叠区间。

本章的 `part_orders` 已经按 `order_date` 按月建好了 2025 年 1 月到 4 月的分区，以及一个 `DEFAULT` 分区。父表本身不存数据，数据实际存放在各个分区中。

### 17.2.2 数据路由与更新分区键

向父表插入数据时，PostgreSQL 根据分区键值自动路由到对应分区。下面的语句插入 6 行，其中两行不在任何显式月份分区中，会进入默认分区：

```sql
INSERT INTO shop.part_orders (order_id, customer_id, region, status, amount, order_date)
VALUES
    (1, 101, 'east', 'paid', 120.00, '2025-01-15'),
    (2, 102, 'south', 'pending', 80.50, '2025-02-01'),
    (3, 103, 'west', 'paid', 200.00, '2025-03-15'),
    (4, 104, 'east', 'cancelled', 45.00, '2025-04-30'),
    (5, 105, 'west', 'pending', 60.00, '2024-12-31'),
    (6, 106, 'south', 'paid', 99.99, '2025-05-01');

SELECT order_id, order_date, tableoid::regclass AS partition
FROM shop.part_orders
ORDER BY order_id;
```

```text
 order_id | order_date |      partition      
----------+------------+---------------------
        1 | 2025-01-15 | part_orders_2025_01
        2 | 2025-02-01 | part_orders_2025_02
        3 | 2025-03-15 | part_orders_2025_03
        4 | 2025-04-30 | part_orders_2025_04
        5 | 2024-12-31 | part_orders_default
        6 | 2025-05-01 | part_orders_default
(6 rows)
```

`tableoid` 是系统列，表示该行实际来自哪个物理表；把它转换成 `regclass` 可以直观看到分区名。按分区统计行数：

```sql
SELECT tableoid::regclass AS partition, count(*) AS rows
FROM shop.part_orders
GROUP BY 1
ORDER BY 1;
```

```text
      partition      | rows 
---------------------+------
 part_orders_2025_01 |    1
 part_orders_2025_02 |    1
 part_orders_2025_03 |    1
 part_orders_2025_04 |    1
 part_orders_default |    2
(5 rows)
```

更新分区键会把行从旧分区移动到新分区。PostgreSQL 通过删除旧行、插入新行实现这一点；如果更新涉及多行或并发事务，需要注意锁和触发器行为：

```sql
UPDATE shop.part_orders
SET order_date = '2025-02-15'
WHERE order_id = 1;

SELECT order_id, order_date, tableoid::regclass AS partition
FROM shop.part_orders
WHERE order_id = 1;
```

```text
UPDATE 1
 order_id | order_date |      partition      
----------+------------+---------------------
        1 | 2025-02-15 | part_orders_2025_02
(1 row)
```

父表本身不存储数据，因此 `SELECT * FROM ONLY shop.part_orders` 返回 0 行；`ONLY` 只访问父表，不递归到分区：

```sql
SELECT * FROM ONLY shop.part_orders;
```

```text
 order_id | customer_id | region | status | amount | order_date | created_at 
----------+-------------+--------+--------+--------+------------+------------
(0 rows)
```

> **注意**：`ONLY` 在分区表上很容易让人误以为“查询整张表”，实际上它只查父表本身。应用查询通常不要加 `ONLY`，除非明确知道自己在做什么。

### 17.2.3 分区裁剪与执行计划

分区裁剪（Partition Pruning）是分区表最核心的优化。优化器在计划阶段或执行阶段根据分区边界和查询条件排除不需要扫描的分区。

对 `order_date` 做范围比较时，只扫描命中的月份：

```sql
EXPLAIN (COSTS OFF)
SELECT * FROM shop.part_orders
WHERE order_date >= '2025-02-01' AND order_date < '2025-03-01';
```

```text
                                           QUERY PLAN                                           
------------------------------------------------------------------------------------------------
 Bitmap Heap Scan on part_orders_2025_02 part_orders
   Recheck Cond: ((order_date >= '2025-02-01'::date) AND (order_date < '2025-03-01'::date))
   ->  Bitmap Index Scan on part_orders_2025_02_pkey
         Index Cond: ((order_date >= '2025-02-01'::date) AND (order_date < '2025-03-01'::date))
(4 rows)
```

等值条件同样可以精确裁剪；PostgreSQL 19 的计划里还可能看到对分区主键的跳过扫描（skip scan）优化：

```sql
EXPLAIN (COSTS OFF)
SELECT * FROM shop.part_orders
WHERE order_date = '2025-02-01';
```

```text
                      QUERY PLAN                       
-------------------------------------------------------
 Bitmap Heap Scan on part_orders_2025_02 part_orders
   Recheck Cond: (order_date = '2025-02-01'::date)
   ->  Bitmap Index Scan on part_orders_2025_02_pkey
         Index Cond: (order_date = '2025-02-01'::date)
(4 rows)
```

`OR` 条件可以裁剪到多个分区，计划里用 `Append` 合并多个子计划：

```sql
EXPLAIN (COSTS OFF)
SELECT * FROM shop.part_orders
WHERE order_date = '2025-02-01' OR order_date = '2025-03-15';
```

```text
                                           QUERY PLAN                                           
------------------------------------------------------------------------------------------------
 Append
   ->  Bitmap Heap Scan on part_orders_2025_02 part_orders_1
         Recheck Cond: ((order_date = '2025-02-01'::date) OR (order_date = '2025-03-15'::date))
         ->  Bitmap Index Scan on part_orders_2025_02_pkey
               Index Cond: (order_date = ANY ('{2025-02-01,2025-03-15}'::date[]))
   ->  Bitmap Heap Scan on part_orders_2025_03 part_orders_2
         Recheck Cond: ((order_date = '2025-02-01'::date) OR (order_date = '2025-03-15'::date))
         ->  Bitmap Index Scan on part_orders_2025_03_pkey
               Index Cond: (order_date = ANY ('{2025-02-01,2025-03-15}'::date[]))
(9 rows)
```

`IN` 列表也会被转换成每个分区的过滤条件；当列表较小时，优化器可能选择顺序扫描而不是索引扫描：

```sql
EXPLAIN (COSTS OFF)
SELECT * FROM shop.part_orders
WHERE order_date IN ('2025-01-01', '2025-04-30');
```

```text
                               QUERY PLAN                               
------------------------------------------------------------------------
 Append
   ->  Seq Scan on part_orders_2025_01 part_orders_1
         Filter: (order_date = ANY ('{2025-01-01,2025-04-30}'::date[]))
   ->  Seq Scan on part_orders_2025_04 part_orders_2
         Filter: (order_date = ANY ('{2025-01-01,2025-04-30}'::date[]))
(5 rows)
```

如果对分区键套了函数，优化器往往无法把条件映射到分区边界，于是扫描所有分区：

```sql
EXPLAIN (COSTS OFF)
SELECT * FROM shop.part_orders
WHERE date_trunc('month', order_date) = DATE '2025-02-01';
```

```text
                                                QUERY PLAN                                                
----------------------------------------------------------------------------------------------------------
 Append
   ->  Seq Scan on part_orders_2025_01 part_orders_1
         Filter: (date_trunc('month'::text, (order_date)::timestamp with time zone) = '2025-02-01'::date)
   ->  Seq Scan on part_orders_2025_02 part_orders_2
         Filter: (date_trunc('month'::text, (order_date)::timestamp with time zone) = '2025-02-01'::date)
   ->  Seq Scan on part_orders_2025_03 part_orders_3
         Filter: (date_trunc('month'::text, (order_date)::timestamp with time zone) = '2025-02-01'::date)
   ->  Seq Scan on part_orders_2025_04 part_orders_4
         Filter: (date_trunc('month'::text, (order_date)::timestamp with time zone) = '2025-02-01'::date)
   ->  Seq Scan on part_orders_default part_orders_5
         Filter: (date_trunc('month'::text, (order_date)::timestamp with time zone) = '2025-02-01'::date)
(11 rows)
```

写查询时应尽量把条件写成对分区键本身的范围比较，例如：

```text
WHERE order_date >= DATE '2025-02-01' AND order_date < DATE '2025-03-01'
```

而不是：

```text
WHERE date_trunc('month', order_date) = DATE '2025-02-01'
```

当条件命中默认分区时，计划只会扫描默认分区：

```sql
EXPLAIN (COSTS OFF)
SELECT * FROM shop.part_orders
WHERE order_date >= DATE '2025-05-01';
```

```text
                  QUERY PLAN                  
----------------------------------------------
 Seq Scan on part_orders_default part_orders
   Filter: (order_date >= '2025-05-01'::date)
(2 rows)
```

`enable_partition_pruning` 控制是否启用分区裁剪，默认开启。关闭后，即使条件精确命中也只能扫描所有分区：

```sql
SET enable_partition_pruning = off;
EXPLAIN (COSTS OFF)
SELECT * FROM shop.part_orders
WHERE order_date = '2025-02-01';
RESET enable_partition_pruning;
```

```text
                         QUERY PLAN                          
-------------------------------------------------------------
 Append
   ->  Bitmap Heap Scan on part_orders_2025_01 part_orders_1
         Recheck Cond: (order_date = '2025-02-01'::date)
         ->  Bitmap Index Scan on part_orders_2025_01_pkey
               Index Cond: (order_date = '2025-02-01'::date)
   ->  Bitmap Heap Scan on part_orders_2025_02 part_orders_2
         Recheck Cond: (order_date = '2025-02-01'::date)
         ->  Bitmap Index Scan on part_orders_2025_02_pkey
               Index Cond: (order_date = '2025-02-01'::date)
   ->  Bitmap Heap Scan on part_orders_2025_03 part_orders_3
         Recheck Cond: (order_date = '2025-02-01'::date)
         ->  Bitmap Index Scan on part_orders_2025_03_pkey
               Index Cond: (order_date = '2025-02-01'::date)
   ->  Bitmap Heap Scan on part_orders_2025_04 part_orders_4
         Recheck Cond: (order_date = '2025-02-01'::date)
         ->  Bitmap Index Scan on part_orders_2025_04_pkey
               Index Cond: (order_date = '2025-02-01'::date)
   ->  Bitmap Heap Scan on part_orders_default part_orders_5
         Recheck Cond: (order_date = '2025-02-01'::date)
         ->  Bitmap Index Scan on part_orders_default_pkey
               Index Cond: (order_date = '2025-02-01'::date)
(21 rows)
```

除了计划阶段裁剪，PostgreSQL 还支持执行阶段裁剪（runtime pruning）。例如参数化查询在计划时不知道参数值，只能在执行时决定扫描哪些分区；`EXPLAIN ANALYZE` 中的 `Subplans Removed` 表示被裁掉的子计划数量：

```sql
SET plan_cache_mode = force_generic_plan;
PREPARE part_orders_by_month(date, date) AS
SELECT order_id, order_date
FROM shop.part_orders
WHERE order_date >= $1 AND order_date < $2;
EXPLAIN (ANALYZE, COSTS OFF)
EXECUTE part_orders_by_month('2025-02-01', '2025-03-01');
DEALLOCATE part_orders_by_month;
RESET plan_cache_mode;
```

```text
                                                QUERY PLAN                                                
----------------------------------------------------------------------------------------------------------
 Append (actual time=0.010..0.010 rows=2.00 loops=1)
   Buffers: shared hit=8
   Subplans Removed: 4
   ->  Bitmap Heap Scan on part_orders_2025_02 part_orders_1 (actual time=0.010..0.010 rows=2.00 loops=1)
         Recheck Cond: ((order_date >= $1) AND (order_date < $2))
         Heap Blocks: exact=1
         Buffers: shared hit=8
         ->  Bitmap Index Scan on part_orders_2025_02_pkey (actual time=0.008..0.008 rows=2.00 loops=1)
               Index Cond: ((order_date >= $1) AND (order_date < $2))
               Index Searches: 1
               Buffers: shared hit=7
 Planning Time: 0.055 ms
 Execution Time: 0.017 ms
(13 rows)
```

> **提示**：执行计划中的具体时间、缓冲区块数会随环境变化，但 `Subplans Removed` 和扫描的分区名能说明裁剪是否生效。`constraint_exclusion` 是另一个与约束排除相关的参数（默认 `partition`），它主要利用 `CHECK` 约束做计划阶段排除，不能替代分区裁剪。

### 17.2.4 默认分区的代价

`DEFAULT` 分区可以兜住所有不在显式边界内的数据，避免写入直接失败，但它也会带来一些隐患：

- 默认分区可能积累大量“本应属于未来月份”的数据，导致这个分区越来越大；
- 创建新分区时，PostgreSQL 必须扫描默认分区，确认没有行会落入新分区；如果默认分区很大，`CREATE TABLE ... PARTITION OF` 或 `ATTACH PARTITION` 会变慢；
- 默认分区存在时，不能对父表使用 `DETACH PARTITION ... CONCURRENTLY`（PostgreSQL 会报错）；
- 默认分区会参与查询计划，如果条件不能裁剪到具体月份，它也会被扫描。

因此，生产系统通常建议：**要么严格自动化地提前创建未来分区，要么明确接受默认分区作为兜底，但监控其行数并定期把数据迁移到正确分区**。

---

## 17.3 LIST 分区：离散枚举值

### 17.3.1 按区域列表分区

LIST 分区适合离散的枚举值，例如区域、租户、业务线、状态。每个分区用 `FOR VALUES IN (...)` 指定一组值；同一个值不能出现在多个分区中。

`part_customers` 按 `region` 分为 `east`/`south`、`west` 和默认分区：

```sql
INSERT INTO shop.part_customers (customer_id, region, name)
VALUES (1, 'east', 'Alice'), (2, 'west', 'Bob'), (3, 'north', 'Carol');

SELECT tableoid::regclass AS partition, customer_id, region, name
FROM shop.part_customers
ORDER BY customer_id;
```

```text
         partition         | customer_id | region | name  
---------------------------+-------------+--------+-------
 part_customers_east_south |           1 | east   | Alice
 part_customers_west       |           2 | west   | Bob
 part_customers_default    |           3 | north  | Carol
(3 rows)
```

`east` 和 `south` 在同一个分区中；`north` 没有显式分区，进入了默认分区。

### 17.3.2 NULL 与 LIST 分区

LIST 分区可以显式接受 `NULL`。下面的 `part_regions` 为 `NULL` 单独建了分区：

```sql
INSERT INTO shop.part_regions (region, note)
VALUES ('east', 'east note'), ('west', 'west note'), (NULL, 'null note');

SELECT tableoid::regclass AS partition, region, note
FROM shop.part_regions
ORDER BY region NULLS FIRST;
```

```text
        partition        | region |   note    
-------------------------+--------+-----------
 part_regions_null       |        | null note
 part_regions_east_south | east   | east note
 part_regions_west       | west   | west note
(3 rows)
```

`NULL` 不会自动匹配任何普通值分区；如果没有 `FOR VALUES IN (NULL)` 且没有默认分区，插入 `NULL` 会失败。设计 LIST 分区时，要明确 `NULL` 应该进入哪个分区。

### 17.3.3 没有匹配分区时的错误

如果表没有默认分区，插入一个未覆盖的值会直接报错。`part_list_strict` 只定义了 `east` 和 `west`：

```sql
INSERT INTO shop.part_list_strict VALUES ('north', 'no partition');
```

```text
ERROR:  no partition of relation "part_list_strict" found for row
DETAIL:  Partition key of the failing row contains (region) = (north).
```

这类错误通常说明分区创建落后于业务数据，或者业务出现了新的枚举值。生产环境应监控此类错误，并决定是新增分区、使用默认分区，还是在应用层校验。

---

## 17.4 HASH 分区：均匀打散

### 17.4.1 创建哈希分区

HASH 分区按分区键的哈希值取模分布。每个分区用 `MODULUS`（模数）和 `REMAINDER`（余数）定义：

```text
FOR VALUES WITH (MODULUS 4, REMAINDER 0)
```

表示 `hash(分区键) % 4 = 0` 的行进入该分区。同一父表下所有分区的模数必须相同，余数必须覆盖 `0 .. MODULUS - 1` 且不能重复；HASH 分区不允许 `DEFAULT` 分区。

本章的 `part_sessions` 按 `user_id` 分成 4 个哈希分区。插入 24 行后，各分区的行数取决于哈希分布：

```sql
INSERT INTO shop.part_sessions (session_id, user_id)
SELECT g, (g % 12) + 1
FROM generate_series(1, 24) AS g;

SELECT tableoid::regclass AS partition, count(*) AS rows
FROM shop.part_sessions
GROUP BY 1
ORDER BY 1;
```

```text
    partition    | rows 
-----------------+------
 part_sessions_0 |    4
 part_sessions_1 |   10
 part_sessions_2 |    2
 part_sessions_3 |    8
(4 rows)
```

HASH 分区不保证“绝对均匀”；样本较小或哈希函数分布特性不同，各分区行数可能有差异。选择哈希分区键时，应选择高基数、查询中经常等值过滤的列。

### 17.4.2 哈希分区的裁剪

等值查询 `user_id = 7` 可以直接定位到某一个哈希分区：

```sql
EXPLAIN (COSTS OFF)
SELECT session_id, user_id
FROM shop.part_sessions
WHERE user_id = 7;
```

```text
                    QUERY PLAN                     
---------------------------------------------------
 Bitmap Heap Scan on part_sessions_3 part_sessions
   Recheck Cond: (user_id = 7)
   ->  Bitmap Index Scan on part_sessions_3_pkey
         Index Cond: (user_id = 7)
(4 rows)
```

注意：如果查询条件不是分区键上的等值条件，例如 `WHERE session_id = 1`，优化器无法确定行位于哪个哈希分区，只能扫描所有分区。因此 HASH 分区最适合“按分区键等值查询”和“按分区键均匀打散写入”的场景。

### 17.4.3 哈希分区缺余数与 DEFAULT 限制

如果哈希分区没有覆盖所有余数，插入落到缺失余数的行会报错。`part_hash_gap` 的模数是 4，但只定义了余数 0 和 1；插入 `user_id = 2`（余数为 2）时：

```sql
INSERT INTO shop.part_hash_gap VALUES (1, 2);
```

```text
ERROR:  no partition of relation "part_hash_gap" found for row
DETAIL:  Partition key of the failing row contains (user_id) = (2).
```

HASH 分区也不能使用 `DEFAULT`：

```sql
CREATE TABLE shop.part_hash_gap_default PARTITION OF shop.part_hash_gap DEFAULT;
```

```text
ERROR:  a hash-partitioned table may not have a default partition
```

在 PostgreSQL 19 中，哈希分区的拆分仍然需要手工完成：创建更多余数的新表、迁移数据、切换分区。规划 HASH 分区时，应预留足够的余数空间，或者接受“需要停机/在线迁移来调整分区数”的成本。

---

## 17.5 子分区与分区目录

### 17.5.1 二级分区

分区本身还可以继续分区，这就是子分区（Subpartitioning）。`part_events` 先按 `event_date` 做 RANGE 分区，再在每个月份分区内按 `region` 做 LIST 分区：

```mermaid
flowchart TD
    E[part_events<br/>RANGE event_date] --> E1[part_events_2025_01]
    E --> E2[part_events_2025_02]
    E1 --> E1E[2025_01_east<br/>east, south]
    E1 --> E1W[2025_01_west<br/>west]
    E1 --> E1D[2025_01_default]
    E2 --> E2E[2025_02_east<br/>east, south]
    E2 --> E2W[2025_02_west<br/>west]
    E2 --> E2D[2025_02_default]
```

插入 4 条事件，观察它们落入哪个叶子分区：

```sql
INSERT INTO shop.part_events (event_id, event_date, region, payload)
VALUES
    (1, '2025-01-10', 'east', '{"kind":"login"}'),
    (2, '2025-01-20', 'west', '{"kind":"logout"}'),
    (3, '2025-02-05', 'south', '{"kind":"login"}'),
    (4, '2025-02-15', 'north', '{"kind":"other"}');

SELECT event_id, event_date, region, tableoid::regclass AS partition
FROM shop.part_events
ORDER BY event_id;
```

```text
 event_id | event_date | region |          partition          
----------+------------+--------+-----------------------------
        1 | 2025-01-10 | east   | part_events_2025_01_east
        2 | 2025-01-20 | west   | part_events_2025_01_west
        3 | 2025-02-05 | south  | part_events_2025_02_east
        4 | 2025-02-15 | north  | part_events_2025_02_default
(4 rows)
```

同时按日期和区域过滤时，优化器可以同时裁剪到月份和叶子分区：

```sql
EXPLAIN (COSTS OFF)
SELECT *
FROM shop.part_events
WHERE event_date = '2025-01-15' AND region = 'east';
```

```text
                                       QUERY PLAN                                       
----------------------------------------------------------------------------------------
 Index Scan using part_events_2025_01_east_pkey on part_events_2025_01_east part_events
   Index Cond: ((event_date = '2025-01-15'::date) AND (region = 'east'::text))
(2 rows)
```

### 17.5.2 查看分区树和祖先关系

`pg_partition_tree()` 返回分区树的每个节点及其父节点、是否叶子节点和层级：

```sql
SELECT relid::regclass AS relation, parentrelid::regclass AS parent, isleaf, level
FROM pg_partition_tree('shop.part_events')
ORDER BY level, relation;
```

```text
          relation           |       parent        | isleaf | level 
-----------------------------+---------------------+--------+-------
 part_events                 |                     | f      |     0
 part_events_2025_01         | part_events         | f      |     1
 part_events_2025_02         | part_events         | f      |     1
 part_events_2025_01_east    | part_events_2025_01 | t      |     2
 part_events_2025_01_west    | part_events_2025_01 | t      |     2
 part_events_2025_01_default | part_events_2025_01 | t      |     2
 part_events_2025_02_east    | part_events_2025_02 | t      |     2
 part_events_2025_02_west    | part_events_2025_02 | t      |     2
 part_events_2025_02_default | part_events_2025_02 | t      |     2
(9 rows)
```

另外两个常用函数：

```sql
SELECT pg_partition_root('shop.part_events_2025_01_east') AS root;
SELECT relid::regclass AS ancestor
FROM pg_partition_ancestors('shop.part_events_2025_01_east');
```

```text
    root     
-------------
 part_events
(1 row)

         ancestor         
--------------------------
 part_events_2025_01_east
 part_events_2025_01
 part_events
(3 rows)
```

`pg_partition_root(regclass)` 返回分区树的根表；`pg_partition_ancestors(regclass)` 返回从当前分区到根表的所有祖先（包含自己）。

### 17.5.3 查看分区边界和分区策略

系统目录 `pg_class` 的 `relispartition` 表示是否是分区，`relpartbound` 保存分区边界表达式，`pg_get_expr()` 可以把它转换成可读文本：

```sql
SELECT c.relname, c.relkind, c.relispartition,
       pg_get_expr(c.relpartbound, c.oid) AS bound
FROM pg_class c
JOIN pg_namespace n ON n.oid = c.relnamespace
WHERE n.nspname = 'shop'
  AND c.relname LIKE 'part_events_2025_01%'
  AND c.relkind IN ('p', 'r')
ORDER BY c.relname;
```

```text
             relname              | relkind | relispartition |                      bound                       
----------------------------------+---------+----------------+--------------------------------------------------
 part_events_2025_01              | p       | t              | FOR VALUES FROM ('2025-01-01') TO ('2025-02-01')
 part_events_2025_01_default      | r       | t              | DEFAULT
 part_events_2025_01_east         | r       | t              | FOR VALUES IN ('east', 'south')
 part_events_2025_01_west         | r       | t              | FOR VALUES IN ('west')
(4 rows)
```

`pg_partitioned_table` 保存分区表的策略、分区键数量和分区键列；`pg_get_partkeydef()` 返回可读的分区键定义：

```sql
SELECT partstrat, partnatts, partattrs, partdefid::regclass AS default_partition
FROM pg_partitioned_table
WHERE partrelid = 'shop.part_events'::regclass;

SELECT pg_get_partkeydef('shop.part_events'::regclass) AS partkeydef;
```

```text
 partstrat | partnatts | partattrs | default_partition 
-----------+-----------+-----------+-------------------
 r         |         1 |         2 | -
(1 row)

     partkeydef     
--------------------
 RANGE (event_date)
(1 row)
```

`partstrat` 的取值：`r` = RANGE，`l` = LIST，`h` = HASH；`partattrs` 是分区键列在父表中的属性编号数组，`0` 表示该分区键位置是表达式而不是简单列。`partdefid` 是默认分区的 OID；没有默认分区时显示 `-`。

对于 `part_orders`，分区键是 `order_date`，并且存在默认分区：

```sql
SELECT partstrat, partnatts, partattrs, partdefid::regclass AS default_partition
FROM pg_partitioned_table
WHERE partrelid = 'shop.part_orders'::regclass;
```

```text
 partstrat | partnatts | partattrs |  default_partition  
-----------+-----------+-----------+---------------------
 r         |         1 |         6 | part_orders_default
(1 row)
```

---

## 17.6 分区裁剪与 partitionwise 执行

### 17.6.1 计划阶段裁剪与执行阶段裁剪

前面已经看到，分区裁剪可以发生在两个阶段：

| 阶段 | 触发时机 | 典型场景 | 计划中的线索 |
|---|---|---|---|
| 计划阶段裁剪 | 生成执行计划时 | 查询条件是常量或可在计划时求值的表达式 | 计划中直接只出现命中的分区 |
| 执行阶段裁剪 | 执行时 | 参数化查询、子查询、嵌套循环中的参数、`PREPARE` | `Subplans Removed`、`(never executed)` |

计划阶段裁剪依赖优化器能够从 `WHERE` 条件推导出分区边界。执行阶段裁剪则允许优化器先保留多个分区子计划，在真正执行时再根据参数值裁掉不需要的子计划。对于使用 `PREPARE` 的通用计划，参数值在计划阶段未知，执行阶段裁剪尤其重要。

可以使用 `EXPLAIN (ANALYZE, COSTS OFF)` 观察 `Subplans Removed`；也可以查看 `EXPLAIN (VERBOSE, COSTS OFF)` 中的 `Filter` 和分区条件。关闭 `enable_partition_pruning` 会让计划阶段裁剪失效，但不会改变 SQL 语义，只是让执行计划扫描更多分区。

### 17.6.2 partitionwise join

当两个分区表的连接条件包含它们的分区键，并且分区边界能够一一对应时，PostgreSQL 可以把“先 Append 再 Join”改写成“每个分区内部先 Join 再 Append”，这就是 partitionwise join。它通常能减少中间结果和重复扫描，但也会增加计划搜索空间，因此默认关闭。

`part_orders` 和 `part_order_items` 都按 `order_date` 做相同的月度 RANGE 分区。先插入与订单对应的明细：

```sql
INSERT INTO shop.part_order_items
    (item_id, order_id, order_date, product_id, quantity, unit_price)
VALUES
    (1, 1, '2025-02-15', 10, 2, 10.00),
    (2, 2, '2025-02-01', 11, 1, 80.50),
    (3, 3, '2025-03-15', 10, 3, 20.00),
    (4, 4, '2025-04-30', 12, 1, 45.00);
```

关闭 partitionwise join 时，计划先分别 Append 两张表，再做 Hash Join：

```sql
SET enable_partitionwise_join = off;
EXPLAIN (COSTS OFF)
SELECT o.order_id, o.order_date, i.product_id, i.quantity
FROM shop.part_orders o
JOIN shop.part_order_items i
  ON i.order_id = o.order_id AND i.order_date = o.order_date
WHERE o.order_date >= '2025-02-01' AND o.order_date < '2025-04-01';
```

```text
                                                    QUERY PLAN                                                    
------------------------------------------------------------------------------------------------------------------
 Hash Join
   Hash Cond: ((i.order_id = o.order_id) AND (i.order_date = o.order_date))
   ->  Append
         ->  Seq Scan on part_order_items_2025_01 i_1
         ->  Seq Scan on part_order_items_2025_02 i_2
         ->  Seq Scan on part_order_items_2025_03 i_3
         ->  Seq Scan on part_order_items_2025_04 i_4
   ->  Hash
         ->  Append
               ->  Bitmap Heap Scan on part_orders_2025_02 o_1
                     Recheck Cond: ((order_date >= '2025-02-01'::date) AND (order_date < '2025-04-01'::date))
                     ->  Bitmap Index Scan on part_orders_2025_02_pkey
                           Index Cond: ((order_date >= '2025-02-01'::date) AND (order_date < '2025-04-01'::date))
               ->  Bitmap Heap Scan on part_orders_2025_03 o_2
                     Recheck Cond: ((order_date >= '2025-02-01'::date) AND (order_date < '2025-04-01'::date))
                     ->  Bitmap Index Scan on part_orders_2025_03_pkey
                           Index Cond: ((order_date >= '2025-02-01'::date) AND (order_date < '2025-04-01'::date))
(17 rows)
```

打开 partitionwise join 后，计划变成 Append 下每个分区各自做 Hash Join：

```sql
SET enable_partitionwise_join = on;
EXPLAIN (COSTS OFF)
SELECT o.order_id, o.order_date, i.product_id, i.quantity
FROM shop.part_orders o
JOIN shop.part_order_items i
  ON i.order_id = o.order_id AND i.order_date = o.order_date
WHERE o.order_date >= '2025-02-01' AND o.order_date < '2025-04-01';
RESET enable_partitionwise_join;
```

```text
                                                    QUERY PLAN                                                    
------------------------------------------------------------------------------------------------------------------
 Append
   ->  Hash Join
         Hash Cond: ((i_1.order_id = o_1.order_id) AND (i_1.order_date = o_1.order_date))
         ->  Seq Scan on part_order_items_2025_02 i_1
         ->  Hash
               ->  Bitmap Heap Scan on part_orders_2025_02 o_1
                     Recheck Cond: ((order_date >= '2025-02-01'::date) AND (order_date < '2025-04-01'::date))
                     ->  Bitmap Index Scan on part_orders_2025_02_pkey
                           Index Cond: ((order_date >= '2025-02-01'::date) AND (order_date < '2025-04-01'::date))
   ->  Hash Join
         Hash Cond: ((i_2.order_id = o_2.order_id) AND (i_2.order_date = o_2.order_date))
         ->  Seq Scan on part_order_items_2025_03 i_2
         ->  Hash
               ->  Bitmap Heap Scan on part_orders_2025_03 o_2
                     Recheck Cond: ((order_date >= '2025-02-01'::date) AND (order_date < '2025-04-01'::date))
                     ->  Bitmap Index Scan on part_orders_2025_03_pkey
                           Index Cond: ((order_date >= '2025-02-01'::date) AND (order_date < '2025-04-01'::date))
(17 rows)
```

partitionwise join 生效需要满足几个条件：

1. 连接条件包含两个表的分区键，且分区键之间是等值连接；
2. 两个表的分区策略、分区键和边界能够对应；
3. 分区数量较多时，计划时间和内存开销会增加；PostgreSQL 因此默认关闭，需要根据实际工作负载评估是否开启。

### 17.6.3 partitionwise aggregate

如果 `GROUP BY` 的列包含分区键，PostgreSQL 可以在每个分区内部先做聚合，再把结果 Append 起来，这就是 partitionwise aggregate。默认关闭：

```sql
SET enable_partitionwise_aggregate = off;
EXPLAIN (COSTS OFF)
SELECT order_date, count(*)
FROM shop.part_orders
WHERE order_date >= '2025-02-01' AND order_date < '2025-04-01'
GROUP BY order_date;
RESET enable_partitionwise_aggregate;
```

```text
                                                    QUERY PLAN                                                    
------------------------------------------------------------------------------------------------------------------
 GroupAggregate
   Group Key: part_orders.order_date
   ->  Sort
         Sort Key: part_orders.order_date
         ->  Append
               ->  Bitmap Heap Scan on part_orders_2025_02 part_orders_1
                     Recheck Cond: ((order_date >= '2025-02-01'::date) AND (order_date < '2025-04-01'::date))
                     ->  Bitmap Index Scan on part_orders_2025_02_pkey
                           Index Cond: ((order_date >= '2025-02-01'::date) AND (order_date < '2025-04-01'::date))
               ->  Bitmap Heap Scan on part_orders_2025_03 part_orders_2
                     Recheck Cond: ((order_date >= '2025-02-01'::date) AND (order_date < '2025-04-01'::date))
                     ->  Bitmap Index Scan on part_orders_2025_03_pkey
                           Index Cond: ((order_date >= '2025-02-01'::date) AND (order_date < '2025-04-01'::date))
(13 rows)
```

打开 `enable_partitionwise_aggregate` 后，计划会变成 `Append` 下每个分区各自先做聚合（可能是 `GroupAggregate` 或 `HashAggregate`，取决于统计信息和数据分布），再由上层合并结果。这样可能减少全局排序或大哈希表，但是否更快取决于分区数量和查询形态。可以用下面的语句自行对比：

```sql
SET enable_partitionwise_aggregate = on;
EXPLAIN (COSTS OFF)
SELECT order_date, count(*)
FROM shop.part_orders
WHERE order_date >= '2025-02-01' AND order_date < '2025-04-01'
GROUP BY order_date;
RESET enable_partitionwise_aggregate;
```

> **注意**：分区级聚合、分区级连接并不总是更快。分区数量很多时，计划变复杂、每个分区的启动开销和 Append 的开销可能抵消收益；应使用真实数据量和真实查询做 A/B 测试。`enable_partitionwise_aggregate` 和 `enable_partitionwise_join` 都是会话级 GUC，可以在单条查询前临时设置。

---

## 17.7 分区维护：ATTACH、DETACH、TRUNCATE、COPY 与自动化

### 17.7.1 DETACH PARTITION CONCURRENTLY 与重新 ATTACH

`ALTER TABLE ... DETACH PARTITION` 把分区从父表上摘下来，分区变成一张独立普通表。普通 `DETACH` 会获取较强的锁；PostgreSQL 14 起支持 `CONCURRENTLY`，以较弱锁完成大部分工作，但有两个事务阶段，且有一些限制：

- 不能在事务块中执行；
- 父表存在 `DEFAULT` 分区时不能使用 `CONCURRENTLY`；
- 如果其他表有外键引用该分区表，`DETACH` 会获取额外锁；
- 需要后续 `FINALIZE` 完成清理，或者在再次操作时自动完成。

先向 `part_maint` 插入 3 行，然后演示事务内执行 `DETACH ... CONCURRENTLY` 的限制：

```sql
INSERT INTO shop.part_maint VALUES (1, '2025-01-10'), (2, '2025-02-10'), (3, '2025-03-10');

SELECT tableoid::regclass AS partition, count(*)
FROM shop.part_maint
GROUP BY 1
ORDER BY 1;

BEGIN;
ALTER TABLE shop.part_maint DETACH PARTITION shop.part_maint_2025_02 CONCURRENTLY;
ROLLBACK;
```

```text
INSERT 0 3
     partition      | count 
--------------------+-------
 part_maint_2025_01 |     1
 part_maint_2025_02 |     1
 part_maint_2025_03 |     1
(3 rows)

BEGIN
ERROR:  ALTER TABLE ... DETACH CONCURRENTLY cannot run inside a transaction block
ROLLBACK
```

在事务外执行 `DETACH ... CONCURRENTLY`，然后查看分区状态和独立表中的行数：

```sql
ALTER TABLE shop.part_maint DETACH PARTITION shop.part_maint_2025_02 CONCURRENTLY;

SELECT c.relname, c.relispartition
FROM pg_class c
JOIN pg_namespace n ON n.oid = c.relnamespace
WHERE n.nspname = 'shop' AND c.relname = 'part_maint_2025_02';

SELECT count(*) AS rows_in_detached FROM shop.part_maint_2025_02;
```

```text
ALTER TABLE
      relname       | relispartition 
--------------------+----------------
 part_maint_2025_02 | f
(1 row)

 rows_in_detached 
------------------
                1
(1 row)
```

重新把独立表挂回父表：

```sql
ALTER TABLE shop.part_maint ATTACH PARTITION shop.part_maint_2025_02
    FOR VALUES FROM ('2025-02-01') TO ('2025-03-01');

SELECT tableoid::regclass AS partition, count(*)
FROM shop.part_maint
GROUP BY 1
ORDER BY 1;
```

```text
ALTER TABLE
     partition      | count 
--------------------+-------
 part_maint_2025_01 |     1
 part_maint_2025_02 |     1
 part_maint_2025_03 |     1
(3 rows)
```

> **提示**：`DETACH ... CONCURRENTLY` 的典型用途是在线归档和替换分区。执行期间应避免同时对该分区做 DDL；如果需要彻底清理，可在成功分离后执行 `DROP TABLE`。PostgreSQL 19 仍然没有 `SPLIT`/`MERGE` 分区命令，调整分区边界通常需要新建分区、迁移数据、`ATTACH` 后再删除旧分区。

### 17.7.2 默认分区冲突与 ATTACH 已有表

先向 `part_attach_demo` 插入两条数据：一条在 2025 年 1 月分区，一条落入默认分区。此时如果直接为 2025 年 2 月创建分区，PostgreSQL 需要确认默认分区中没有行会落入新分区；发现有 2025-02-15 这一行后，创建失败：

```sql
INSERT INTO shop.part_attach_demo VALUES (1, '2025-01-10'), (2, '2025-02-15');

CREATE TABLE shop.part_attach_demo_2025_02 PARTITION OF shop.part_attach_demo
    FOR VALUES FROM ('2025-02-01') TO ('2025-03-01');
```

```text
INSERT 0 2
ERROR:  updated partition constraint for default partition "part_attach_demo_default" would be violated by some row
```

处理方法是先把默认分区中属于新分区的行迁走，再创建分区。下面的语句删除默认分区中的 2025 年 2 月行，创建分区后重新插入：

```sql
DELETE FROM shop.part_attach_demo
WHERE created_at >= DATE '2025-02-01' AND created_at < DATE '2025-03-01';

CREATE TABLE shop.part_attach_demo_2025_02 PARTITION OF shop.part_attach_demo
    FOR VALUES FROM ('2025-02-01') TO ('2025-03-01');

INSERT INTO shop.part_attach_demo VALUES (2, '2025-02-15');

SELECT tableoid::regclass AS partition, id, created_at
FROM shop.part_attach_demo
ORDER BY id;
```

```text
DELETE 1
CREATE TABLE
INSERT 0 1
        partition         | id | created_at 
--------------------------+----+------------
 part_attach_demo_2025_01 |  1 | 2025-01-10
 part_attach_demo_2025_02 |  2 | 2025-02-15
(2 rows)
```

如果新分区的范围与已有分区重叠，PostgreSQL 会拒绝创建：

```sql
CREATE TABLE shop.part_orders_2025_02_overlap PARTITION OF shop.part_orders
    FOR VALUES FROM ('2025-02-15') TO ('2025-03-15');
```

```text
ERROR:  partition "part_orders_2025_02_overlap" would overlap partition "part_orders_2025_02"
LINE 2:     FOR VALUES FROM ('2025-02-15') TO ('2025-03-15');
                             ^
```

`ATTACH PARTITION` 可以把已经存在的普通表挂成分区，适合“先建表、导数、再挂载”的离线流程。挂载时，PostgreSQL 会扫描被挂载表来验证分区约束；如果表上已有等价的 `CHECK` 约束，可以避免全表扫描。下面的例子创建 `part_maint_2025_04`，加上范围 `CHECK` 后挂载：

```sql
CREATE TABLE shop.part_maint_2025_04 (LIKE shop.part_maint INCLUDING DEFAULTS INCLUDING CONSTRAINTS);
ALTER TABLE shop.part_maint_2025_04 ADD CONSTRAINT part_maint_2025_04_check
    CHECK (created_at >= DATE '2025-04-01' AND created_at < DATE '2025-05-01');
INSERT INTO shop.part_maint_2025_04 VALUES (4, '2025-04-10');
ALTER TABLE shop.part_maint ATTACH PARTITION shop.part_maint_2025_04
    FOR VALUES FROM ('2025-04-01') TO ('2025-05-01');
ALTER TABLE shop.part_maint_2025_04 DROP CONSTRAINT part_maint_2025_04_check;

SELECT tableoid::regclass AS partition, count(*)
FROM shop.part_maint
GROUP BY 1
ORDER BY 1;
```

```text
CREATE TABLE
ALTER TABLE
INSERT 0 1
ALTER TABLE
ALTER TABLE
     partition      | count 
--------------------+-------
 part_maint_2025_01 |     1
 part_maint_2025_02 |     1
 part_maint_2025_03 |     1
 part_maint_2025_04 |     1
(4 rows)
```

> **注意**：`ATTACH PARTITION` 会获取父表的 `SHARE UPDATE EXCLUSIVE` 锁和被挂载表的 `ACCESS EXCLUSIVE` 锁；如果被挂载表是默认分区，还会验证没有行与现有分区冲突。生产环境应在低峰执行，或使用 `CHECK` 约束 + 验证的方式减少扫描时间。

### 17.7.3 用 DO 块自动创建下一个月分区

手工每月建分区容易遗漏。可以使用 PL/pgSQL 的 `DO` 块动态生成 DDL，配合 `format()` 的 `%I`（标识符）和 `%L`（字面量）安全地拼接表名和边界：

```sql
DO $$
DECLARE
    start_date date := DATE '2025-05-01';
    end_date date := start_date + INTERVAL '1 month';
    part_name text := format('part_maint_%s', to_char(start_date, 'YYYY_MM'));
BEGIN
    EXECUTE format(
        'CREATE TABLE shop.%I PARTITION OF shop.part_maint FOR VALUES FROM (%L) TO (%L)',
        part_name, start_date, end_date
    );
END $$;

SELECT relid::regclass AS partition
FROM pg_partition_tree('shop.part_maint')
WHERE level = 1
ORDER BY 1;
```

```text
DO
     partition      
--------------------
 part_maint_2025_01
 part_maint_2025_02
 part_maint_2025_03
 part_maint_2025_04
 part_maint_2025_05
(5 rows)
```

生产环境中的自动化脚本还应该：

- 在创建前用 `to_regclass('shop.' || part_name)` 判断分区是否已存在，避免重复执行报错；
- 一次预创建未来 2～3 个月的分区，防止默认分区积累数据；
- 把创建分区、检查默认分区、清理旧分区放在同一个运维任务中；
- 使用事务或幂等逻辑，记录执行日志和失败告警。

### 17.7.4 TRUNCATE 分区表

`TRUNCATE` 可以快速清空整张分区表或单个分区。`TRUNCATE` 只作用于指定的表本身，不自动递归到分区，因此不能对分区表使用 `TRUNCATE ONLY`；对父表直接执行 `TRUNCATE` 会清空所有分区。先插入两行：

```sql
INSERT INTO shop.part_trunc VALUES (1, '2025-01-10'), (2, '2025-02-10');

TRUNCATE ONLY shop.part_trunc;
```

```text
INSERT 0 2
ERROR:  cannot truncate only a partitioned table
HINT:  Do not specify the ONLY keyword, or use TRUNCATE ONLY on the partitions directly.
```

查看当前行数，然后只清空 2025 年 1 月分区：

```sql
SELECT tableoid::regclass AS partition, count(*)
FROM shop.part_trunc
GROUP BY 1
ORDER BY 1;

TRUNCATE shop.part_trunc_2025_01;

SELECT tableoid::regclass AS partition, count(*)
FROM shop.part_trunc
GROUP BY 1
ORDER BY 1;
```

```text
     partition      | count 
--------------------+-------
 part_trunc_2025_01 |     1
 part_trunc_2025_02 |     1
(2 rows)

TRUNCATE TABLE
     partition      | count 
--------------------+-------
 part_trunc_2025_02 |     1
(1 row)
```

清空父表会清空所有分区：

```sql
TRUNCATE shop.part_trunc;

SELECT tableoid::regclass AS partition, count(*)
FROM shop.part_trunc
GROUP BY 1
ORDER BY 1;
```

```text
TRUNCATE TABLE
 partition | count 
-----------+-------
(0 rows)
```

> **注意**：`TRUNCATE` 需要 `ACCESS EXCLUSIVE` 锁，会阻塞对表的并发读写；对大表执行前要评估锁等待和事务影响。只清空单个分区时，直接 `TRUNCATE` 该分区表名，不要使用 `TRUNCATE ONLY 父表`。

### 17.7.5 COPY 进出分区表

`COPY` 可以直接向分区表导入数据，PostgreSQL 会按分区键路由到对应分区；`COPY FROM` 同样会触发分区表的约束和触发器。PostgreSQL 19 起，`COPY TO` 也支持分区表；在旧版本中，对分区表执行 `COPY ... TO` 会报错，需要改用查询或逐分区导出。

```sql
COPY shop.part_copy_demo (id, created_at, note) FROM STDIN WITH (FORMAT csv);
1,2025-01-10,first
2,2025-02-10,second
\.

SELECT tableoid::regclass AS partition, id, created_at, note
FROM shop.part_copy_demo
ORDER BY id;
```

```text
COPY 2
       partition        | id | created_at |  note  
------------------------+----+------------+--------
 part_copy_demo_2025_01 |  1 | 2025-01-10 | first
 part_copy_demo_2025_02 |  2 | 2025-02-10 | second
(2 rows)
```

`COPY TO` 把整张分区表导出到一个文件：

```sql
COPY shop.part_copy_demo TO '/tmp/part_copy_out.csv' WITH (FORMAT csv);

SELECT count(*) FROM shop.part_copy_demo;
```

```text
COPY 2
 count 
-------
     2
(1 row)
```

> **提示**：`COPY ... TO '/路径'` 和 `COPY ... FROM '/路径'` 是服务器端文件操作，需要超级用户或 `pg_read_server_files` / `pg_write_server_files` 角色权限；普通客户端应使用 `psql` 的 `\copy` 元命令，它在客户端读写文件，不要求服务器文件权限。PostgreSQL 19 的 `COPY TO` 支持分区表，这是旧版本没有的能力。

---

## 17.8 索引、约束、触发器与限制

### 17.8.1 分区表上的索引

在分区表上执行 `CREATE INDEX`，PostgreSQL 会递归在每个分区上创建对应的子索引，并把它们挂到父索引下。下面的语句在 `part_orders` 上创建 `customer_id` 索引，然后查看父子索引关系：

```sql
CREATE INDEX part_orders_customer_idx ON shop.part_orders (customer_id);

SELECT parent.relname AS parent_index, child.relname AS child_index
FROM pg_inherits i
JOIN pg_class parent ON parent.oid = i.inhparent
JOIN pg_class child ON child.oid = i.inhrelid
WHERE parent.relname = 'part_orders_customer_idx'
ORDER BY child.relname;
```

```text
       parent_index       |             child_index             
--------------------------+-------------------------------------
 part_orders_customer_idx | part_orders_2025_01_customer_id_idx
 part_orders_customer_idx | part_orders_2025_02_customer_id_idx
 part_orders_customer_idx | part_orders_2025_03_customer_id_idx
 part_orders_customer_idx | part_orders_2025_04_customer_id_idx
 part_orders_customer_idx | part_orders_default_customer_id_idx
(5 rows)
```

分区表上的 `CREATE INDEX` 不支持 `CONCURRENTLY`，因为需要在父表和所有分区上协调创建：

```sql
CREATE INDEX CONCURRENTLY part_orders_status_idx ON shop.part_orders (status);
```

```text
ERROR:  cannot create index on partitioned table "part_orders" concurrently
```

如果要在不阻塞写入的情况下为分区表建索引，可以分步进行：

1. 在父表上使用 `CREATE INDEX ... ON ONLY` 创建“无效”的父索引；
2. 在每个分区上分别执行 `CREATE INDEX CONCURRENTLY`；
3. 使用 `ALTER INDEX ... ATTACH PARTITION` 把子索引挂到父索引上，父索引变为有效。

下面的例子在 `part_index_demo` 上演示这个流程：

```sql
CREATE INDEX part_index_demo_status_idx ON ONLY shop.part_index_demo (status);

SELECT c.relname, i.indisvalid
FROM pg_index i JOIN pg_class c ON c.oid = i.indexrelid
WHERE c.relname = 'part_index_demo_status_idx';

CREATE INDEX CONCURRENTLY part_index_demo_2025_01_status_idx
    ON shop.part_index_demo_2025_01 (status);
CREATE INDEX CONCURRENTLY part_index_demo_2025_02_status_idx
    ON shop.part_index_demo_2025_02 (status);

ALTER INDEX shop.part_index_demo_status_idx
    ATTACH PARTITION shop.part_index_demo_2025_01_status_idx;
ALTER INDEX shop.part_index_demo_status_idx
    ATTACH PARTITION shop.part_index_demo_2025_02_status_idx;

SELECT c.relname, i.indisvalid
FROM pg_index i JOIN pg_class c ON c.oid = i.indexrelid
WHERE c.relname = 'part_index_demo_status_idx';
```

```text
CREATE INDEX
          relname           | indisvalid 
----------------------------+------------
 part_index_demo_status_idx | f
(1 row)

CREATE INDEX
CREATE INDEX
ALTER INDEX
ALTER INDEX
          relname           | indisvalid 
----------------------------+------------
 part_index_demo_status_idx | t
(1 row)
```

分区索引本身也有分区树，可以用 `pg_partition_tree()` 查看父子索引：

```sql
SELECT relid::regclass AS index_partition, parentrelid::regclass AS parent, level
FROM pg_partition_tree('shop.part_orders_customer_idx')
ORDER BY level, index_partition;
```

```text
           index_partition           |          parent          | level 
-------------------------------------+--------------------------+-------
 part_orders_customer_idx            |                          |     0
 part_orders_2025_01_customer_id_idx | part_orders_customer_idx |     1
 part_orders_2025_02_customer_id_idx | part_orders_customer_idx |     1
 part_orders_2025_03_customer_id_idx | part_orders_customer_idx |     1
 part_orders_2025_04_customer_id_idx | part_orders_customer_idx |     1
 part_orders_default_customer_id_idx | part_orders_customer_idx |     1
(6 rows)
```

重建分区表索引可以使用 `REINDEX TABLE`，它会递归重建所有分区索引：

```sql
REINDEX TABLE shop.part_index_demo;
```

```text
REINDEX
```

### 17.8.2 唯一约束、主键与 ON CONFLICT

分区表上的唯一约束和主键必须包含**全部分区键列**，而且分区键不能是表达式；原因是 PostgreSQL 无法在全局范围内高效地维护跨分区的唯一索引。下面的语句尝试在只按 `created_at` 分区的表上把 `id` 单独作为主键，会失败：

```sql
CREATE TABLE shop.part_bad_unique (
    id int PRIMARY KEY,
    created_at date
) PARTITION BY RANGE (created_at);
```

```text
ERROR:  PRIMARY KEY constraint on partitioned table must include all partitioning columns
DETAIL:  PRIMARY KEY constraint on table "part_bad_unique" lacks column "created_at" which is part of the partition key.
```

同样，不能只在父表上创建不包含分区键的唯一索引：

```sql
CREATE UNIQUE INDEX part_orders_order_id_uidx ON shop.part_orders (order_id);
```

```text
ERROR:  UNIQUE constraint on partitioned table must include all partitioning columns
DETAIL:  UNIQUE constraint on table "part_orders" lacks column "order_date" which is part of the partition key.
```

因为主键包含 `(order_id, order_date)`，`ON CONFLICT` 的冲突目标也必须包含这两列。下面的语句先尝试插入已存在的 `(2, '2025-02-01')`，使用 `DO NOTHING` 时返回 0 行：

```sql
INSERT INTO shop.part_orders (order_id, customer_id, region, status, amount, order_date)
VALUES (2, 102, 'south', 'pending', 80.50, '2025-02-01')
ON CONFLICT (order_id, order_date) DO NOTHING
RETURNING order_id;
```

```text
 order_id 
----------
(0 rows)

INSERT 0 0
```

改为 `DO UPDATE`，更新已有行的状态和金额：

```sql
INSERT INTO shop.part_orders (order_id, customer_id, region, status, amount, order_date)
VALUES (2, 102, 'south', 'paid', 81.50, '2025-02-01')
ON CONFLICT (order_id, order_date) DO UPDATE
SET status = EXCLUDED.status, amount = EXCLUDED.amount
RETURNING order_id, status, amount;
```

```text
 order_id | status | amount 
----------+--------+--------
        2 | paid   |  81.50
(1 row)

INSERT 0 1
```

如果需要跨分区的全局唯一性（例如“订单号全局唯一”），常见做法是：

- 用一个独立的小表（非分区表）保存唯一键，通过外键或事务保证唯一；
- 使用全局序列/ID 生成器保证 ID 不重复，分区表只保存业务数据；
- 在应用层做幂等校验，或者按唯一键哈希到固定分区（但查询会受限）。

### 17.8.3 外键引用分区表

PostgreSQL 11 起支持分区表上的外键。外键可以引用分区表的父表（包含其主键/唯一约束），不能单独引用某个分区。下面给普通表 `part_order_notes` 添加外键，引用 `part_orders(order_id, order_date)`：

```sql
ALTER TABLE shop.part_order_notes
    ADD CONSTRAINT part_order_notes_order_fk
    FOREIGN KEY (order_id, order_date)
    REFERENCES shop.part_orders (order_id, order_date);

INSERT INTO shop.part_order_notes VALUES (1, 2, '2025-02-01', 'ok');
```

合法的订单可以插入；引用不存在的订单会报错：

```sql
INSERT INTO shop.part_order_notes VALUES (2, 999, '2025-02-01', 'bad');
```

```text
ERROR:  insert or update on table "part_order_notes" violates foreign key constraint "part_order_notes_order_fk"
DETAIL:  Key (order_id, order_date)=(999, 2025-02-01) is not present in table "part_orders".
```

查看当前备注数据：

```sql
SELECT * FROM shop.part_order_notes;
```

```text
 note_id | order_id | order_date | note 
---------+----------+------------+------
       1 |        2 | 2025-02-01 | ok
(1 row)
```

> **提示**：外键引用分区表时，被引用列必须构成主键或唯一约束，因此也必须包含分区键。删除分区表的主键/唯一约束或删除被引用分区时，要特别小心外键依赖；`DETACH PARTITION` 在有外键引用时也会获取额外锁。

### 17.8.4 列、约束继承与 CHECK

对父表执行 `ALTER TABLE ... ADD COLUMN` 会自动把新列加到所有分区上：

```sql
ALTER TABLE shop.part_orders ADD COLUMN note text;

SELECT c.relname, a.attname
FROM pg_attribute a
JOIN pg_class c ON c.oid = a.attrelid
JOIN pg_namespace n ON n.oid = c.relnamespace
WHERE n.nspname = 'shop'
  AND c.relname LIKE 'part_orders_%'
  AND a.attname = 'note'
ORDER BY c.relname;
```

```text
       relname       | attname 
---------------------+---------
 part_orders_2025_01 | note
 part_orders_2025_02 | note
 part_orders_2025_03 | note
 part_orders_2025_04 | note
 part_orders_default | note
(5 rows)
```

`CHECK` 约束和 `NOT NULL` 约束也会从父表继承到分区。给 `part_orders` 增加状态检查约束后，插入非法状态会在对应分区上报错：

```sql
ALTER TABLE shop.part_orders
    ADD CONSTRAINT part_orders_status_check
    CHECK (status IN ('pending', 'paid', 'cancelled'));

INSERT INTO shop.part_orders (order_id, customer_id, region, status, amount, order_date)
VALUES (7, 107, 'east', 'unknown', 10.00, '2025-03-01');
```

```text
ERROR:  new row for relation "part_orders_2025_03" violates check constraint "part_orders_status_check"
DETAIL:  Failing row contains (7, 107, east, unknown, 10.00, 2025-03-01, 2026-12-18 10:58:39.772364+08, null).
```

> **注意**：`DETAIL` 中的 `created_at` 是 `DEFAULT now()` 生成的时间，随执行时间变化；这里展示的是测试时的值。约束名和分区名是稳定的，说明父表的 `CHECK` 约束被复制到了具体分区。

如果已有数据可能违反约束，可以先用 `ADD CONSTRAINT ... NOT VALID` 添加约束（只约束新行），清理历史数据后再执行 `VALIDATE CONSTRAINT`。在分区表上，`NOT VALID` 约束会递归到分区；`VALIDATE CONSTRAINT` 会扫描相关分区。生产环境大表上应分批验证，避免长时间锁表。

### 17.8.5 BEFORE ROW 触发器不能改变目标分区

PostgreSQL 在路由一行数据时，先根据分区键决定目标分区，再执行 `BEFORE ROW` 触发器。如果 `BEFORE ROW` 触发器修改了分区键，使行应该落到另一个分区，PostgreSQL 无法在触发器执行后重新路由，因此会报错：

```sql
CREATE OR REPLACE FUNCTION shop.part_orders_redirect_fn() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
    NEW.order_date := DATE '2025-03-01';
    RETURN NEW;
END $$;

CREATE TRIGGER part_orders_redirect
BEFORE INSERT ON shop.part_orders
FOR EACH ROW EXECUTE FUNCTION shop.part_orders_redirect_fn();

INSERT INTO shop.part_orders (order_id, customer_id, region, status, amount, order_date)
VALUES (8, 108, 'east', 'paid', 10.00, '2025-02-01');
```

```text
CREATE FUNCTION
CREATE TRIGGER
ERROR:  moving row to another partition during a BEFORE FOR EACH ROW trigger is not supported
DETAIL:  Before executing trigger "part_orders_redirect", the row was to be in partition "shop.part_orders_2025_02".
```

清理这个演示触发器：

```sql
DROP TRIGGER part_orders_redirect ON shop.part_orders;
DROP FUNCTION shop.part_orders_redirect_fn();
```

```text
DROP TRIGGER
DROP FUNCTION
```

如果需要根据数据内容动态决定分区，应该：

- 在应用层或 `INSERT` 语句中先计算正确的分区键；
- 使用 `BEFORE INSERT` 触发器修改**非分区键**字段；
- 如果必须根据其他字段重定向，考虑在父表上使用 `BEFORE ROW` 触发器修改分区键之前，先确认 PostgreSQL 是否支持（当前版本不支持在 BEFORE ROW 中改变目标分区），或者改用应用层路由 / `MERGE` 更新分区键（`UPDATE` 分区键会移动行）。

### 17.8.6 分区表上的操作与限制速查

| 操作 / 特性 | PostgreSQL 19 行为 | 说明 |
|---|---|---|
| 主键 / 唯一约束 | 必须包含全部分区键列，且分区键不能是表达式 | 不能做跨分区全局唯一 |
| 外键 | 可以引用分区表父表；分区表也可以有外键 | 被引用列必须是 PK/UNIQUE |
| `CREATE INDEX` | 递归在所有分区创建子索引 | 不支持 `CONCURRENTLY`；可用 `ON ONLY` + 分区并发 + `ATTACH` |
| `REINDEX TABLE` | 递归重建分区索引 | 可用 `REINDEX TABLE` / `REINDEX INDEX` |
| `TRUNCATE` | 父表清空所有分区；`TRUNCATE ONLY 父表` 报错 | 需要 `ACCESS EXCLUSIVE` 锁 |
| `DETACH PARTITION CONCURRENTLY` | PostgreSQL 14+；不能在事务块；有 DEFAULT 分区时不可用 | 适合在线归档 |
| `ATTACH PARTITION` | 支持已有表、带 CHECK 跳过验证 | 有 DEFAULT 分区时需验证无冲突行 |
| `COPY FROM` | 支持分区表，自动路由 | 触发约束和触发器 |
| `COPY TO` | PostgreSQL 19+ 支持分区表 | 旧版本需改用查询/逐分区导出 |
| `ON CONFLICT` | 支持，但冲突目标必须包含分区键（匹配唯一索引） | 不能跨分区冲突检测 |
| `MERGE` | 支持分区表 | 更新分区键会移动行；注意并发和触发器 |
| `BEFORE ROW` 触发器 | 不能把行移动到另一个分区 | 会报错；应避免修改分区键 |
| `BEFORE STATEMENT` / `AFTER` 触发器 | 支持 | 可在分区或父表上定义；注意触发次数 |
| 临时表 / 永久表混用 | 分区必须是同一持久性 | 临时分区表不能挂永久表 |
| 分区表继承 | 分区不能继承其他表，也不能被其他表继承 | 分区表只通过 `PARTITION OF` 关联 |
| `SPLIT` / `MERGE` 分区 | PostgreSQL 19 仍无内置命令 | 需新建分区、迁移、ATTACH、删除旧分区 |

---

## 17.9 运维与最佳实践

### 17.9.1 分区数量与粒度

分区不是越多越好。每个分区都会带来：

- 查询规划时要遍历更多分区元数据；
- 表锁、索引锁和文件描述符开销；
- 每个分区自己的统计信息、autovacuum 任务和索引；
- `Append` 计划节点和子计划管理成本。

经验建议：

- 按天分区适合超大规模日志/事件（单分区可控），但一年 365 个分区加上子分区会显著增加规划开销；
- 按月分区适合大多数订单、账单、审计数据；
- 按季度或年分区适合历史数据多、查询跨度大的分析表；
- 对分区数量做压力测试，重点看**简单查询的规划时间**和**分区裁剪后的执行时间**，不要只看单条查询的执行时间。

### 17.9.2 自动化创建与清理

生产环境应至少具备：

1. **预创建未来分区**：提前创建未来 2～3 个月/周的分区，避免默认分区膨胀；
2. **监控默认分区**：对 `DEFAULT` 分区行数和增长速率设置告警；
3. **保留策略**：按业务合规要求，定期 `DETACH` 旧分区，归档后 `DROP`；
4. **幂等脚本**：创建分区前检查 `to_regclass()`，避免重复执行；
5. **分区维护窗口**：`ATTACH`、`DETACH`、`REINDEX`、`VACUUM FULL` 等需要锁的操作安排在低峰期；
6. **备份策略**：分区可以单独备份/恢复，但不要忘记父表定义、约束、索引和权限。

下面的查询可以列出 `part_orders` 的分区树及各分区大小（大小会随数据变化）：

```sql
SELECT relid::regclass AS partition,
       pg_size_pretty(pg_relation_size(relid)) AS size,
       pg_size_pretty(pg_total_relation_size(relid)) AS total_size
FROM pg_partition_tree('shop.part_orders')
WHERE level > 0
ORDER BY relid;
```

> 该查询只用于运维巡检，不展示固定输出；实际大小取决于当前数据量、索引和填充因子。

### 17.9.3 统计信息与 VACUUM

分区表本身不存数据，统计信息分布在各个分区上。对父表执行 `ANALYZE` 会递归分析分区；如果只分析某个分区，可以单独指定分区表名。PostgreSQL 19 的 `vacuumdb --analyze-only` / `--analyze-in-stages` 在未指定表目标时会包含分区表（旧版本需要分别处理父表和分区）。

```sql
ANALYZE shop.part_orders;
```

```text
ANALYZE
```

生产环境可以按分区监控 `pg_stat_user_tables` 的 `n_live_tup`、`n_dead_tup`、`last_autovacuum`、`last_analyze`，对热点分区单独调整 autovacuum 参数。注意：`pg_stat_user_tables` 的计数是估计值，可能在 `ANALYZE`/`VACUUM` 之前不准确；判断真实死元组和膨胀应结合 `VACUUM (VERBOSE)`、`pgstattuple` 等工具。

### 17.9.4 分区键与查询写法

- **查询条件直接使用分区键**：优先 `order_date >= ... AND order_date < ...`，避免 `date_trunc(order_date)`、`CAST(order_date AS text)` 等包裹；
- **JOIN 条件包含分区键**：如果两个分区表都按同一键分区，在 JOIN 中同时写出 `order_id` 和 `order_date`，便于 partitionwise join 和裁剪；
- **避免隐式类型转换**：分区键是 `date` 时，不要拿 `timestamp` 或字符串隐式比较导致表达式变形；
- **让 `EXPLAIN` 验证裁剪**：上线前用真实参数检查计划，确认只扫描需要的分区；
- **控制 `DEFAULT` 分区**：默认分区只作为兜底，不要让它成为主要数据存放地。

### 17.9.5 锁、备份与在线变更

- `DROP TABLE` 一个分区需要父表的 `ACCESS EXCLUSIVE` 锁；`DETACH PARTITION` 普通模式需要 `ACCESS EXCLUSIVE`，`CONCURRENTLY` 使用较弱锁但有两个事务阶段；
- `ATTACH PARTITION` 需要父表 `SHARE UPDATE EXCLUSIVE` 锁和被挂载表 `ACCESS EXCLUSIVE` 锁；
- `CREATE INDEX` 在分区表上递归创建子索引，可能长时间持有锁；大表应使用 `CREATE INDEX ON ONLY` + 分区级 `CONCURRENTLY` + `ATTACH INDEX`；
- `VACUUM FULL`、`CLUSTER`、`REPACK`（PostgreSQL 19 提供）等重写表的操作会获取强锁，分区表上应逐分区评估；
- 备份恢复时，确保父表、所有分区、索引、约束、触发器和权限都完整恢复；`pg_dump` 会导出分区结构，但恢复大分区可能需要较长时间。

### 17.9.6 分区表与 PostgreSQL 19 的新能力

- **`COPY TO` 分区表**：PostgreSQL 19 起可以直接导出分区表，简化数据迁移和备份脚本；
- **`vacuumdb --analyze-only` / `--analyze-in-stages`**：PostgreSQL 19 起未指定表目标时包含分区表，便于统一维护；
- **`REPACK`**：PostgreSQL 19 新增的在线表重写工具，可用于分区表/分区整理空间（具体限制和并发行为以官方 `REPACK` 文档为准）；
- **没有 `SPLIT` / `MERGE` 分区**：PostgreSQL 19 仍未提供内置分区拆分/合并命令，分区边界调整需要自行迁移。


---

## 17.10 综合实战：月度对账、默认分区巡检与维护流程

### 17.10.1 场景与数据

本章的 `part_orders` 和 `part_order_items` 都按 `order_date` 做月度 RANGE 分区，分区键与查询条件高度重合。现在做一个典型的月度对账：

1. 按月份汇总订单金额和明细金额；
2. 按分区统计行数和金额；
3. 检查 `DEFAULT` 分区中是否混入了“本应落在具体月份分区”的数据；
4. 验证按月份查询时只扫描目标分区。

### 17.10.2 月度订单与明细对账

先按订单和明细各自的粒度聚合，再按月份连接，避免订单表和明细表直接 JOIN 造成金额重复计算：

```sql
WITH order_totals AS (
    SELECT order_id, order_date, amount
    FROM shop.part_orders
    WHERE order_date >= DATE '2025-01-01' AND order_date < DATE '2025-05-01'
),
item_totals AS (
    SELECT order_id, order_date, sum(quantity * unit_price) AS item_amount
    FROM shop.part_order_items
    WHERE order_date >= DATE '2025-01-01' AND order_date < DATE '2025-05-01'
    GROUP BY order_id, order_date
)
SELECT date_trunc('month', o.order_date)::date AS month,
       count(*) AS orders,
       sum(o.amount) AS order_amount,
       coalesce(sum(i.item_amount), 0) AS item_amount
FROM order_totals o
LEFT JOIN item_totals i USING (order_id, order_date)
GROUP BY 1
ORDER BY 1;
```

```text
   month    | orders | order_amount | item_amount 
------------+--------+--------------+-------------
 2025-02-01 |      2 |       201.50 |      100.50
 2025-03-01 |      1 |       200.00 |       60.00
 2025-04-01 |      1 |        45.00 |       45.00
(3 rows)
```

查询只涉及 2025 年 1～4 月，分区裁剪只访问 `2025_02`、`2025_03`、`2025_04` 三个分区；`2025_01` 为空分区，不会被访问。明细金额来自 `quantity * unit_price`，这里没有考虑折扣、退款等业务规则，实际系统应在明细表中记录折后金额或使用统一的计价函数。

### 17.10.3 分区行数与金额巡检

```sql
SELECT tableoid::regclass AS partition, count(*) AS rows, sum(amount) AS amount
FROM shop.part_orders
GROUP BY tableoid
ORDER BY partition;
```

```text
      partition      | rows | amount 
---------------------+------+--------
 part_orders_2025_02 |    2 | 201.50
 part_orders_2025_03 |    1 | 200.00
 part_orders_2025_04 |    1 |  45.00
 part_orders_default |    2 | 159.99
(4 rows)
```

`part_orders_default` 中有两行：一行是 2024-12-31（早于所有已建分区），另一行是 2025-05-01（尚未创建 2025 年 5 月分区）。这两行本身是合法数据，但如果业务要求所有数据都必须落在明确月份分区，就需要在创建新分区前先迁移默认分区中的数据。

### 17.10.4 默认分区巡检

查看默认分区中的具体行：

```sql
SELECT order_id, order_date, amount
FROM shop.part_orders
WHERE tableoid = 'shop.part_orders_default'::regclass
ORDER BY order_date;
```

```text
 order_id | order_date | amount 
----------+------------+--------
        5 | 2024-12-31 |  60.00
        6 | 2025-05-01 |  99.99
(2 rows)
```

检查 2025 年 1～4 月是否还有数据误留在默认分区：

```sql
SELECT count(*) AS unexpected_rows
FROM shop.part_orders
WHERE order_date >= DATE '2025-01-01' AND order_date < DATE '2025-05-01'
  AND tableoid = 'shop.part_orders_default'::regclass;
```

```text
 unexpected_rows 
-----------------
               0
(1 row)
```

再检查 2025 年 5 月的数据是否落在默认分区：

```sql
SELECT order_id, order_date, amount
FROM shop.part_orders
WHERE order_date >= DATE '2025-05-01' AND order_date < DATE '2025-06-01'
  AND tableoid = 'shop.part_orders_default'::regclass;
```

```text
 order_id | order_date | amount 
----------+------------+--------
        6 | 2025-05-01 |  99.99
(1 row)
```

这条结果提示：如果要创建 `part_orders_2025_05`，必须先处理默认分区中的这行 2025-05-01 数据，否则创建分区会失败（与 17.7.2 节的默认分区冲突是同一机制）。

### 17.10.5 验证分区裁剪

```sql
EXPLAIN (COSTS OFF)
SELECT order_id, amount
FROM shop.part_orders
WHERE order_date >= DATE '2025-02-01' AND order_date < DATE '2025-03-01';
```

```text
                                      QUERY PLAN                                      
--------------------------------------------------------------------------------------
 Seq Scan on part_orders_2025_02 part_orders
   Filter: ((order_date >= '2025-02-01'::date) AND (order_date < '2025-03-01'::date))
(2 rows)
```

计划中只出现 `part_orders_2025_02`，说明分区裁剪生效。注意这里因为分区内数据量很小，优化器选择了 `Seq Scan`；数据量变大后会根据统计信息选择索引扫描。

### 17.10.6 月度维护流程清单

一个可落地的月度分区维护流程：

1. **提前创建下月分区**：在月底前运行创建分区的脚本；如果使用 `DEFAULT` 分区，先检查是否有下月数据误入默认分区；
2. **检查默认分区**：查询 `DEFAULT` 分区中不属于“历史兜底范围”的行；
3. **更新统计信息**：对父表或新分区执行 `ANALYZE`，确认新分区有统计信息；
4. **验证裁剪计划**：用下月查询参数执行 `EXPLAIN`，确认计划只访问新分区；
5. **归档旧分区**：对超过保留期的分区执行 `DETACH PARTITION CONCURRENTLY`，导出/备份后再 `DROP TABLE`；
6. **监控与告警**：监控默认分区行数、分区数量、父表锁等待、autovacuum 延迟和磁盘空间；
7. **备份验证**：定期做恢复演练，确认分区结构、索引、约束和触发器都能恢复。

---

## 17.11 小结

- **分区表是逻辑表**：父表本身不存数据，数据按分区键路由到具体分区；查询时优化器通过分区裁剪减少扫描。
- **三种分区策略**：`RANGE` 适合时间/数值区间，`LIST` 适合枚举值（包括 `NULL`），`HASH` 适合均匀打散且查询总带哈希键的场景；子分区可以组合多种策略。
- **裁剪依赖分区键**：查询条件应直接作用于分区键，避免用 `date_trunc()`、类型转换等包裹分区键；`PREPARE` 等参数化查询可利用执行阶段裁剪。
- **约束和索引的分区限制**：主键/唯一约束必须包含全部分区键列；分区表上的 `CREATE INDEX` 不能 `CONCURRENTLY`，可以用 `ON ONLY` + 分区级并发创建 + `ATTACH INDEX`。
- **维护操作**：`ATTACH`/`DETACH`、`TRUNCATE`、`COPY`、`REINDEX`、`ANALYZE` 都有各自的锁和行为；`DETACH CONCURRENTLY` 自 PostgreSQL 14 起支持，但事务限制和 `DEFAULT` 分区限制要注意。
- **PostgreSQL 19 的变化**：`COPY TO` 支持分区表，`vacuumdb --analyze-only` / `--analyze-in-stages` 未指定目标时包含分区表；仍然没有内置 `SPLIT`/`MERGE` 分区命令。
- **设计优先级**：先明确查询模式、数据保留周期和维护窗口，再决定是否分区、按什么键分区、分区粒度多细；不要为了“看起来高级”而过度分区。

---

## 17.12 练习

### 练习 1：唯一约束与分区键

为什么分区表的主键/唯一约束必须包含全部分区键列？如果业务需要 `order_no` 全局唯一，但分区键是 `order_date`，有哪些可行方案？

**参考答案**：PostgreSQL 的唯一索引只能在单个分区内保证唯一；如果唯一约束不包含分区键，同一个 `order_no` 可能出现在两个不同分区中，数据库无法用本地唯一索引阻止跨分区重复。可行方案包括：

- 使用独立的非分区“唯一键表”保存 `order_no`，通过事务/外键保证唯一；
- 使用全局序列或分布式 ID 生成器生成唯一 `order_no`，在应用层保证幂等；
- 如果查询总是带 `order_date`，可以把 `order_no` 设计为包含日期的复合编号，并把 `(order_no, order_date)` 作为主键；
- 在应用层做唯一性校验，并配合定期对账，但无法完全替代数据库约束。

### 练习 2：验证分区裁剪

写出查询 2025 年 2 月和 3 月订单的 SQL，并用 `EXPLAIN (COSTS OFF)` 验证只扫描两个分区；再改写成 `date_trunc('month', order_date) IN (...)`，观察裁剪是否仍然生效。

```sql
EXPLAIN (COSTS OFF)
SELECT order_id, amount
FROM shop.part_orders
WHERE order_date >= DATE '2025-02-01' AND order_date < DATE '2025-04-01';

EXPLAIN (COSTS OFF)
SELECT order_id, amount
FROM shop.part_orders
WHERE date_trunc('month', order_date) IN (DATE '2025-02-01', DATE '2025-03-01');
```

**参考答案**：第一种写法直接比较分区键，计划只出现 `part_orders_2025_02` 和 `part_orders_2025_03`；第二种写法对分区键使用 `date_trunc()`，分区边界无法在计划阶段匹配，通常会变成 `Append` 扫描所有分区（除非优化器能进行特殊的表达式推导）。应始终让 `WHERE` 条件直接作用于分区键。

### 练习 3：自动创建未来三个月分区

为 `part_maint` 编写一个 `DO` 块，从 `2025-05-01` 开始创建未来 3 个月的分区；如果分区已存在则跳过。要求使用 `format()` 的 `%I` 和 `%L`。

```sql
DO $$
DECLARE
    base_date date := DATE '2025-05-01';
    i int;
    start_date date;
    end_date date;
    part_name text;
BEGIN
    FOR i IN 0..2 LOOP
        start_date := (base_date + make_interval(months => i))::date;
        end_date := (start_date + INTERVAL '1 month')::date;
        part_name := format('part_maint_%s', to_char(start_date, 'YYYY_MM'));
        IF to_regclass(format('shop.%I', part_name)) IS NULL THEN
            EXECUTE format(
                'CREATE TABLE shop.%I PARTITION OF shop.part_maint FOR VALUES FROM (%L) TO (%L)',
                part_name, start_date, end_date
            );
        END IF;
    END LOOP;
END $$;
```

**参考答案**：`to_regclass()` 返回 `NULL` 表示表不存在，可以避免重复创建；`format()` 的 `%I` 用于表名，`%L` 用于日期字面量，避免 SQL 注入和引号问题。执行后 `pg_partition_tree('shop.part_maint')` 会增加对应月份分区；本章测试中 2025_05 已存在，因此只新增 2025_06 和 2025_07。

### 练习 4：在线归档流程

设计一个把 `part_orders` 的 2025 年 1 月分区在线归档的流程。写出关键 SQL 步骤，并说明每一步的锁和风险。

**参考答案（运维脚本模板，本章不自动执行）**：

```text
-- 1. 在低峰期分离分区；注意不能放在事务块中，且父表不能有 DEFAULT 分区
ALTER TABLE shop.part_orders DETACH PARTITION shop.part_orders_2025_01 CONCURRENTLY;

-- 2. 导出独立分区（服务器端文件或 psql \copy）
COPY shop.part_orders_2025_01 TO '/archive/part_orders_2025_01.csv' WITH (FORMAT csv, HEADER true);

-- 3. 校验归档文件和行数后删除独立分区
SELECT count(*) FROM shop.part_orders_2025_01;
DROP TABLE shop.part_orders_2025_01;

-- 4. 清理归档文件前做备份校验
```

`DETACH CONCURRENTLY` 需要两个事务阶段，不能在事务块内执行；父表有 `DEFAULT` 分区时不能使用并发分离。`DROP TABLE` 独立分区会获取该表的 `ACCESS EXCLUSIVE` 锁，不再影响父表查询，但仍需确认没有外键、视图或应用依赖。归档前应验证文件完整性、权限和保留周期。

### 练习 5：子分区裁剪

`part_events` 按 `event_date` 做 RANGE 分区，再按 `region` 做 LIST 子分区。写出一个只访问 `part_events_2025_02_east` 的查询，并说明为什么能裁剪到该子分区。

```sql
EXPLAIN (COSTS OFF)
SELECT event_id, payload
FROM shop.part_events
WHERE event_date = DATE '2025-02-10' AND region = 'east';
```

**参考答案**：查询同时给出了 `event_date` 和 `region`，优化器先按 `event_date` 裁剪到 `part_events_2025_02`，再按 `region = 'east'` 裁剪到 `part_events_2025_02_east`，计划中应只出现该子分区（可能显示为 `Index Scan` 或 `Seq Scan`，取决于数据量和统计信息）。如果只给 `region` 而不给 `event_date`，所有月份分区都可能被扫描。

### 练习 6：默认分区风险

`DEFAULT` 分区有哪些风险？生产环境应如何监控和治理？

**参考答案**：

- 风险：默认分区可能悄悄积累大量“本应进入具体分区”的数据，导致后续创建新分区失败、查询裁剪失效、归档和统计复杂化；
- 监控：定期统计默认分区行数、按时间范围检查是否有数据落在“已建分区覆盖范围”内、对新分区创建失败设置告警；
- 治理：提前创建未来分区、在创建新分区前迁移默认分区数据、对默认分区行数设置阈值告警、避免把默认分区作为主要数据存放区。

### 练习 7：分区键选择

一张订单表每天新增约 50 万行，查询通常按最近 7 天范围过滤，偶尔按 `customer_id` 查询；保留 180 天数据。你会如何选择分区策略和分区粒度？

**参考答案**：优先按 `order_date` 做 RANGE 分区，粒度为天或周。按天分区便于按天删除/归档，180 天约 180 个分区；如果查询和运维更偏向周级，也可以按周分区（约 26 个分区）以降低分区数量。`customer_id` 不适合作为唯一分区键，因为大多数查询按时间范围；如果按 `customer_id` 查询频繁且需要避免全分区扫描，可以考虑按 `customer_id` HASH 子分区，或为每个时间分区建立 `customer_id` 索引，但子分区会增加规划开销。应结合真实查询做 A/B 测试后再决定。

---

## 17.13 清理

删除本章创建的所有分区表、普通表和函数。父表使用 `CASCADE` 会自动删除其分区和索引；`part_list_strict`、`part_hash_gap` 是独立的分区表示例，需要单独列出。先删除依赖 `part_orders` 的 `part_order_notes`，再删除父表，避免外键依赖干扰：

```sql
DROP TABLE IF EXISTS
    shop.part_order_notes,
    shop.part_order_items,
    shop.part_events,
    shop.part_orders,
    shop.part_customers,
    shop.part_regions,
    shop.part_sessions,
    shop.part_list_strict,
    shop.part_hash_gap,
    shop.part_maint,
    shop.part_trunc,
    shop.part_attach_demo,
    shop.part_index_demo,
    shop.part_copy_demo
CASCADE;

DROP FUNCTION IF EXISTS shop.part_orders_redirect_fn() CASCADE;
```

验证清理结果：

```sql
SELECT c.relname
FROM pg_class c
JOIN pg_namespace n ON n.oid = c.relnamespace
WHERE n.nspname = 'shop'
  AND c.relname LIKE 'part\_%' ESCAPE '\'
ORDER BY c.relname;
```

```text
 relname 
---------
(0 rows)
```

清理服务器端导出的临时文件：

```bash
rm -f /tmp/part_copy_out.csv
```

> **提示**：如果本章的练习 4 归档脚本被实际执行，请同时检查归档文件路径和独立分区表；本章的清理脚本只删除本章演示对象，不会删除你另行创建的归档表或归档文件。
