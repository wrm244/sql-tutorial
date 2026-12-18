# 第 24 章 综合实战：书店系统设计与优化

> **版本说明**：本章以 PostgreSQL 19 为目标版本。表设计大量使用通用 SQL 能力；`GENERATED ... STORED` 生成列自 PG 12 起支持，虚拟生成列自 PG 18 起支持，声明式分区自 PG 10 起支持，行级安全（RLS）自 PG 9.5 起支持。`pg_stat_autovacuum_scores` 是 PG 19 新增视图，`REPACK` 是 PG 19 新命令。示例在 PG 19.0 上完整执行。

前面二十三章分别讲了查询、类型、事务、索引、分区、安全、扩展和 PG 19 新特性。这一章不再引入孤立的知识点，而是把它们放进一个完整的“书店订单与库存子系统”里：从需求分析、领域建模、表结构设计，到数据装载、索引优化、分区维护、权限隔离、幂等下单、故障排查和上线检查。

本章的示例库是第 2 章的 `shop`（图书、顾客、门店、订单等主数据），实战子系统放在独立的 `capstone` schema 中。这样做有两个好处：

- `shop` 继续作为只读的“主数据维度”，不会被综合实战的压测数据污染；
- `capstone` 可以完整演示 schema 边界、分区表、RLS、存储函数与清理，所有对象都能一键删除。

---

## 24.1 从需求到方案

### 24.1.1 业务背景与非功能目标

假设我们要为连锁书店上线一个新的“订单中心”，负责：

1. 顾客在任一门店/线上渠道下单购书；
2. 下单时实时检查并扣减对应门店的库存；
3. 重复提交同一个订单号时保持幂等，不重复扣库存；
4. 记录订单事件，支持按时间范围查询和月度归档；
5. 客服只能查看自己负责顾客的备注，不能看到其他顾客的备注；
6. 运维可以观察慢查询、索引使用率、表膨胀和自动清理优先级。

非功能目标如下：

| 维度 | 目标 | 对设计的影响 |
|---|---|---|
| 写入正确性 | 不超卖、不重复下单 | 库存条件更新、订单号唯一约束、幂等键、事务 |
| 读取性能 | 顾客最近订单、热销榜、月度事件查询在毫秒级 | 复合索引、覆盖索引、部分索引、分区裁剪 |
| 数据生命周期 | 订单事件按月分区，可独立归档 | RANGE 分区、分区索引、按分区 VACUUM |
| 安全 | 客服只能访问自己的顾客数据 | RLS + 独立角色 + `WITH CHECK` |
| 可维护性 | 数据量增长后仍能定位问题 | 监控视图、`EXPLAIN (ANALYZE, BUFFERS)`、检查清单 |
| 可恢复性 | 误操作/故障后能恢复 | 备份与 PITR 流程见第 20 章，本章不重复搭建备库 |

### 24.1.2 容量估算

假设上线首年有 500 万订单、平均每单 2.5 条明细、每条订单产生 3～5 条事件：

- 订单表：500 万行，每行约 200 字节（含文本订单号、金额、时间），约 1 GB；
- 订单明细：约 1250 万行，约 1.5 GB；
- 订单事件：约 2000 万行，按月份分区，单月约 160 万行；
- 库存表：门店数 × 图书数，通常几万到几十万行，适合常驻内存。

本章实验数据缩小到 2 万订单、4 万明细、3.2 万事件，足以观察执行计划、分区裁剪和索引差异，又不会让实验环境过重。

### 24.1.3 查询模式与索引预算

先列出最频繁的查询，再决定索引，而不是“每个列都建索引”：

| 查询 | 过滤/排序列 | 预期索引 |
|---|---|---|
| 顾客最近已付款订单 | `customer_id = ? AND status = 'paid' ORDER BY created_at DESC LIMIT 10` | `(customer_id, created_at DESC)`，部分索引或覆盖索引 |
| 某月热销图书 | 订单时间范围 + 按图书汇总销量 | 订单时间索引 + 明细 `(book_id, order_id)` 索引 |
| 某月订单事件 | `created_at` 月份范围 | 分区裁剪 + 分区内 `(order_id, created_at)` 索引 |
| 按订单号幂等写入 | `order_no` 唯一等值 | 唯一约束索引 |
| 门店库存扣减 | `(store_id, book_id)` 等值并检查库存 | 复合主键索引 |
| 客服查看顾客备注 | `customer_id` 由会话参数决定 | RLS 过滤 + `customer_id` 索引（数据量小时可先不建） |

> **原则**：索引服务于查询模式和约束，不是越多越好。每个额外索引都会增加写入成本、占用磁盘，并可能让优化器在统计信息不准时做出更差的选择。

### 24.1.4 整体架构

```mermaid
flowchart TB
    App[应用/连接池] -->|参数化 SQL / 事务| PG[(PostgreSQL 19)]
    PG --> Shop[shop schema 主数据<br/>books/customers/stores]
    PG --> Cap[capstone schema 订单与库存<br/>orders/order_items/inventory]
    Cap --> Part[order_events 分区表<br/>按 created_at RANGE]
    Cap --> Func[create_order 存储函数<br/>幂等 + 原子扣库存]
    Cap --> RLS[customer_notes + RLS<br/>capstone_support 角色]
    PG --> Mon[系统视图<br/>pg_stat_user_tables / pg_stat_autovacuum_scores]
    PG -.-> Bak[备份与 PITR<br/>见第 20 章]
```

应用层只通过参数化 SQL 或存储函数访问数据库，不把库存计算、订单号拼接放在应用内存里。数据库负责唯一约束、行锁、事务和 RLS 这些“最后一道防线”。

---

## 24.2 领域建模与表结构

### 24.2.1 Schema 边界与对象命名

`capstone` 是一个独立 schema，里面有：

- `inventory`：门店 × 图书的库存；
- `orders`：订单头；
- `order_items`：订单明细；
- `order_events`：订单事件（按 `created_at` 月分区）；
- `customer_notes`：客服备注（启用 RLS）；
- `create_order(...)`：幂等下单函数。

为什么不直接复用 `shop.orders`？因为本章要演示“新系统如何接入已有主数据”，同时避免把 2 万行压测订单混入第 2 章的示例数据。真实项目中，`shop` 类似主数据域，`capstone` 类似交易域；跨 schema 外键可以强制引用完整性，但也会把两个域的发布节奏耦合在一起，迁移前需要评估。

### 24.2.2 ER 关系

```mermaid
erDiagram
    shop_customers ||--o{ capstone_orders : "customer_id"
    shop_stores ||--o{ capstone_orders : "store_id"
    shop_stores ||--o{ capstone_inventory : "store_id"
    shop_books ||--o{ capstone_inventory : "book_id"
    capstone_orders ||--|{ capstone_order_items : "order_id"
    shop_books ||--o{ capstone_order_items : "book_id"
    capstone_orders ||--o{ capstone_order_events : "order_id"
    shop_customers ||--o{ capstone_customer_notes : "customer_id"

    capstone_orders {
        bigint order_id PK
        text order_no UK
        int customer_id FK
        int store_id FK
        text status
        numeric total_amount
        text idempotency_key UK
        timestamptz created_at
        int version
    }
    capstone_order_items {
        bigint order_id PK,FK
        int book_id PK,FK
        int quantity
        numeric unit_price
        numeric line_total "STORED generated"
    }
    capstone_inventory {
        int store_id PK,FK
        int book_id PK,FK
        int stock
        int reserved
    }
    capstone_order_events {
        bigint event_id PK
        bigint order_id FK
        text event_type
        jsonb payload
        timestamptz created_at PK
    }
    capstone_customer_notes {
        int note_id PK
        int customer_id FK
        text note
    }
```

### 24.2.3 表结构设计要点

1. **主键与业务键分离**：`order_id` 是代理主键（identity），`order_no` 是业务唯一键；对外接口用 `order_no`，内部关联用 `order_id`。
2. **金额使用 `numeric(12,2)`**：避免浮点误差；总额与明细金额都由应用或函数维护，并可通过触发器/校验补充一致性。
3. **明细行金额生成列**：`line_total` 用 `GENERATED ALWAYS AS (quantity * unit_price) STORED`，从结构上避免“数量×单价≠行金额”的不一致；PG 12+ 支持存储生成列。
4. **库存双字段**：`stock` 是可用库存，`reserved` 是已占用库存，`CHECK (reserved <= stock)` 防止数据库中出现明显超卖状态。
5. **事件分区键进入主键**：分区表的主键必须包含分区键，因此 `order_events` 的主键是 `(event_id, created_at)`，而不是单独的 `event_id`。
6. **幂等键**：`idempotency_key` 唯一，应用重试时可以用它做幂等去重；订单号本身也唯一。
7. **乐观锁版本**：`orders.version` 用于并发编辑订单的乐观锁；库存扣减则用条件 `UPDATE` 做悲观/原子控制，两者适用场景不同。
8. **RLS 备注表独立**：不是所有字段都适合放进主订单表；客服备注单独建表，便于 RLS 和授权边界控制。

### 24.2.4 创建 schema、主表与分区表

下面的 setup 会先删除旧的 `capstone` schema 和角色，然后创建本子的全部结构。`DROP SCHEMA ... CASCADE` 只影响本章对象；`shop` 主数据不会被删除。

```sql
DROP SCHEMA IF EXISTS capstone CASCADE;
DROP ROLE IF EXISTS capstone_support;

CREATE SCHEMA capstone;

CREATE TABLE capstone.inventory (
    store_id    integer NOT NULL REFERENCES shop.stores(store_id),
    book_id     integer NOT NULL REFERENCES shop.books(book_id),
    stock       integer NOT NULL DEFAULT 0 CHECK (stock >= 0),
    reserved    integer NOT NULL DEFAULT 0 CHECK (reserved >= 0),
    updated_at  timestamptz NOT NULL DEFAULT now(),
    PRIMARY KEY (store_id, book_id),
    CHECK (reserved <= stock)
);

CREATE TABLE capstone.orders (
    order_id        bigint GENERATED BY DEFAULT AS IDENTITY PRIMARY KEY,
    order_no        text NOT NULL UNIQUE,
    customer_id     integer NOT NULL REFERENCES shop.customers(customer_id),
    store_id        integer NOT NULL REFERENCES shop.stores(store_id),
    status          text NOT NULL CHECK (status IN ('created', 'paid', 'shipped', 'completed', 'cancelled')),
    total_amount    numeric(12,2) NOT NULL DEFAULT 0 CHECK (total_amount >= 0),
    idempotency_key text UNIQUE,
    created_at      timestamptz NOT NULL DEFAULT now(),
    version         integer NOT NULL DEFAULT 1
);

CREATE TABLE capstone.order_items (
    order_id    bigint NOT NULL REFERENCES capstone.orders(order_id) ON DELETE CASCADE,
    book_id     integer NOT NULL REFERENCES shop.books(book_id),
    quantity    integer NOT NULL CHECK (quantity > 0),
    unit_price  numeric(10,2) NOT NULL CHECK (unit_price >= 0),
    line_total  numeric(12,2) GENERATED ALWAYS AS (quantity * unit_price) STORED,
    PRIMARY KEY (order_id, book_id)
);

CREATE TABLE capstone.order_events (
    event_id    bigint GENERATED BY DEFAULT AS IDENTITY,
    order_id    bigint NOT NULL REFERENCES capstone.orders(order_id) ON DELETE CASCADE,
    event_type  text NOT NULL CHECK (event_type IN ('created', 'paid', 'shipped', 'completed', 'cancelled')),
    payload     jsonb NOT NULL DEFAULT '{}'::jsonb,
    created_at  timestamptz NOT NULL,
    PRIMARY KEY (event_id, created_at)
) PARTITION BY RANGE (created_at);

CREATE TABLE capstone.order_events_2025_12 PARTITION OF capstone.order_events
    FOR VALUES FROM ('2025-12-01 00:00:00+00') TO ('2026-01-01 00:00:00+00');
CREATE TABLE capstone.order_events_2026_01 PARTITION OF capstone.order_events
    FOR VALUES FROM ('2026-01-01 00:00:00+00') TO ('2026-02-01 00:00:00+00');
CREATE TABLE capstone.order_events_2026_02 PARTITION OF capstone.order_events
    FOR VALUES FROM ('2026-02-01 00:00:00+00') TO ('2026-03-01 00:00:00+00');
CREATE TABLE capstone.order_events_default PARTITION OF capstone.order_events DEFAULT;

CREATE TABLE capstone.customer_notes (
    note_id     integer GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    customer_id integer NOT NULL REFERENCES shop.customers(customer_id),
    note        text NOT NULL,
    created_at  timestamptz NOT NULL DEFAULT now()
);

ALTER TABLE capstone.customer_notes ENABLE ROW LEVEL SECURITY;

CREATE POLICY customer_notes_isolation ON capstone.customer_notes
    USING (customer_id = nullif(current_setting('capstone.customer_id', true), '')::int)
    WITH CHECK (customer_id = nullif(current_setting('capstone.customer_id', true), '')::int);
```

> **时区提醒**：分区边界显式写了 `+00`，避免服务器时区与数据时区不一致时，月初/月末的数据落入错误分区。生产环境应统一约定：业务时间用 `timestamptz`，分区边界显式指定时区，应用层也明确时区。

### 24.2.5 创建幂等下单函数

`create_order` 把“订单头 + 库存扣减 + 明细 + 事件”放进同一个数据库事务中。它使用：

- `INSERT ... ON CONFLICT (order_no) DO NOTHING RETURNING ...` 与 `GET DIAGNOSTICS ROW_COUNT` 判断本次是否真正插入新订单；
- 已存在订单号时直接返回已有订单，`created=false`，不再扣库存；
- `UPDATE ... WHERE stock >= p_quantity RETURNING stock` 原子扣减，避免“先查再改”的竞态；
- 任意步骤抛错都会让整个函数所在的 SQL 语句回滚，不会留下半张订单。

> **为什么不用 `ON CONFLICT DO SELECT`？** PG 19 的 `ON CONFLICT DO SELECT` 非常适合“只读已有行”的 get-or-create，但它返回行时无法区分“刚插入”还是“冲突返回”。本函数在插入成功后还要扣库存、写明细与事件，必须知道是否为新插入，因此用 `DO NOTHING` + `ROW_COUNT`。如果业务只需要返回已存在订单，不产生副作用，`DO SELECT` 会更简洁（见第 23 章）。

```sql
CREATE OR REPLACE FUNCTION capstone.create_order(
    p_order_no text,
    p_customer_id integer,
    p_store_id integer,
    p_book_id integer,
    p_quantity integer,
    p_idempotency_key text
) RETURNS TABLE (order_id bigint, order_no text, status text, created boolean)
LANGUAGE plpgsql AS $$
#variable_conflict use_column
DECLARE
    v_order_id bigint;
    v_order_no text;
    v_status text;
    v_price numeric(10,2);
    v_stock integer;
    v_rows integer;
BEGIN
    IF p_quantity <= 0 THEN
        RAISE EXCEPTION 'quantity must be positive';
    END IF;

    INSERT INTO capstone.orders (order_no, customer_id, store_id, status, total_amount, idempotency_key)
    VALUES (p_order_no, p_customer_id, p_store_id, 'created', 0, p_idempotency_key)
    ON CONFLICT (order_no) DO NOTHING
    RETURNING capstone.orders.order_id, capstone.orders.order_no, capstone.orders.status
      INTO v_order_id, v_order_no, v_status;

    GET DIAGNOSTICS v_rows = ROW_COUNT;
    IF v_rows = 0 THEN
        SELECT o.order_id, o.order_no, o.status
        INTO v_order_id, v_order_no, v_status
        FROM capstone.orders o
        WHERE o.order_no = p_order_no;

        RETURN QUERY SELECT v_order_id, v_order_no, v_status, false;
        RETURN;
    END IF;

    SELECT b.price INTO v_price
    FROM shop.books b
    WHERE b.book_id = p_book_id;

    IF v_price IS NULL THEN
        RAISE EXCEPTION 'unknown book %', p_book_id;
    END IF;

    UPDATE capstone.inventory i
       SET stock = i.stock - p_quantity, updated_at = now()
     WHERE i.store_id = p_store_id AND i.book_id = p_book_id AND i.stock >= p_quantity
    RETURNING i.stock INTO v_stock;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'insufficient stock for book % at store %', p_book_id, p_store_id;
    END IF;

    INSERT INTO capstone.order_items (order_id, book_id, quantity, unit_price)
    VALUES (v_order_id, p_book_id, p_quantity, v_price);

    UPDATE capstone.orders o
       SET total_amount = o.total_amount + (v_price * p_quantity)
     WHERE o.order_id = v_order_id;

    INSERT INTO capstone.order_events (order_id, event_type, payload, created_at)
    VALUES (v_order_id, 'created',
            jsonb_build_object('book_id', p_book_id, 'quantity', p_quantity),
            now());

    RETURN QUERY SELECT v_order_id, v_order_no, v_status, true;
END;
$$;
```

`#variable_conflict use_column` 是 PL/pgSQL 编译指令。因为函数的 `RETURNS TABLE` 输出列里也有 `order_no`，而 SQL 的 `ON CONFLICT (order_no)` 需要明确指向表列；不加这个指令可能报 `column reference "order_no" is ambiguous`。生产里更常见的做法是给输出列起前缀（如 `out_order_id`），避免变量与列名冲突。

### 24.2.6 装载模拟数据并分析

```sql
INSERT INTO capstone.inventory (store_id, book_id, stock)
SELECT s.store_id, b.book_id, (s.store_id * 11 + b.book_id * 7) % 60 + 5
FROM shop.stores s CROSS JOIN shop.books b;

INSERT INTO capstone.orders (order_id, order_no, customer_id, store_id, status, total_amount, created_at)
SELECT g,
       'CAP-' || lpad(g::text, 8, '0'),
       ((g - 1) % 24) + 1,
       ((g - 1) % 4) + 1,
       (ARRAY['created','paid','shipped','completed','cancelled'])[1 + (g % 5)],
       round((20 + (g % 180) + ((g % 7) * 0.5))::numeric, 2),
       timestamptz '2025-12-01 00:00:00+00'
         + ((g * 37) % 90) * interval '1 day'
         + ((g * 13) % 24) * interval '1 hour'
FROM generate_series(1, 20000) AS g;

SELECT setval(
    pg_get_serial_sequence('capstone.orders', 'order_id'),
    (SELECT max(order_id) FROM capstone.orders)
);

WITH src AS (
    SELECT o.order_id,
           ((o.order_id * 7 + k) % 32) + 1 AS book_id,
           1 + ((o.order_id + k) % 2) AS quantity
    FROM capstone.orders o
    CROSS JOIN generate_series(1, 2) AS k
)
INSERT INTO capstone.order_items (order_id, book_id, quantity, unit_price)
SELECT src.order_id, src.book_id, src.quantity, b.price
FROM src
JOIN shop.books b ON b.book_id = src.book_id;

INSERT INTO capstone.order_events (order_id, event_type, payload, created_at)
SELECT order_id, 'created', jsonb_build_object('order_no', order_no), created_at
FROM capstone.orders;

INSERT INTO capstone.order_events (order_id, event_type, payload, created_at)
SELECT order_id, 'paid', jsonb_build_object('amount', total_amount), created_at + interval '1 hour'
FROM capstone.orders
WHERE status IN ('paid', 'shipped', 'completed');

INSERT INTO capstone.customer_notes (customer_id, note)
SELECT customer_id, '客户偏好与联系记录：' || full_name
FROM shop.customers;

CREATE ROLE capstone_support;
GRANT USAGE ON SCHEMA capstone TO capstone_support;
GRANT SELECT, INSERT, UPDATE ON capstone.customer_notes TO capstone_support;
GRANT USAGE, SELECT ON SEQUENCE capstone.customer_notes_note_id_seq TO capstone_support;

ANALYZE capstone.inventory;
ANALYZE capstone.orders;
ANALYZE capstone.order_items;
ANALYZE capstone.order_events;
ANALYZE capstone.customer_notes;
```

装载完成后先核对数据量与分区分布。注意 `order_events` 父表本身不存行，`count(*)` 会汇总所有分区：

```sql
SELECT 'orders' AS object, count(*) FROM capstone.orders
UNION ALL
SELECT 'order_items', count(*) FROM capstone.order_items
UNION ALL
SELECT 'order_events', count(*) FROM capstone.order_events
UNION ALL
SELECT 'inventory', count(*) FROM capstone.inventory
UNION ALL
SELECT 'customer_notes', count(*) FROM capstone.customer_notes;

SELECT relname, n_live_tup
FROM pg_stat_user_tables
WHERE schemaname = 'capstone'
  AND relname LIKE 'order_events%'
ORDER BY relname;
```

示例输出：

```text
  object   | count 
-----------+-------
 orders    | 20000
 order_items | 40000
 order_events | 32000
 inventory |   128
 customer_notes | 24
(5 rows)

          relname          | n_live_tup 
---------------------------+------------
 order_events              |          0
 order_events_2025_12      |      10886
 order_events_2026_01      |      11113
 order_events_2026_02      |       9945
 order_events_default      |         56
(5 rows)
```

`n_live_tup` 是统计信息估算值，受 ANALYZE 时机影响；判断精确行数应直接对表或分区执行 `count(*)`。父表为 0 是正常现象，数据实际放在叶子分区。

### 24.2.7 分区裁剪初探

按 `created_at` 查询某个月的事件时，优化器应只扫描对应分区：

```sql
EXPLAIN (COSTS OFF)
SELECT count(*)
FROM capstone.order_events
WHERE created_at >= '2026-01-01 00:00:00+00'
  AND created_at <  '2026-02-01 00:00:00+00';

EXPLAIN (COSTS OFF)
SELECT count(*)
FROM capstone.order_events
WHERE created_at >= '2025-12-01 00:00:00+00'
  AND created_at <  '2026-03-01 00:00:00+00';
```

示例输出：

```text
                         QUERY PLAN                         
------------------------------------------------------------
 Aggregate
   ->  Seq Scan on order_events_2026_01 order_events
         Filter: ((created_at >= '2026-01-01 08:00:00+08'::timestamp with time zone)
              AND (created_at < '2026-02-01 08:00:00+08'::timestamp with time zone))
(3 rows)

                         QUERY PLAN                         
------------------------------------------------------------
 Aggregate
   ->  Append
         ->  Seq Scan on order_events_2025_12 order_events_1
         ->  Seq Scan on order_events_2026_01 order_events_2
         ->  Seq Scan on order_events_2026_02 order_events_3
(8 rows)
```

第一条查询只扫描 `order_events_2026_01`，默认分区被裁剪掉；第二条跨 3 个月，扫描 3 个分区。这里显示的时间是会话时区（Asia/Shanghai）的等价表示，比较的仍是同一个 `timestamptz` 瞬间。

**要让分区裁剪生效**：WHERE 条件必须直接引用分区键，并尽量使用常量或可下推的表达式；如果写成 `WHERE date_trunc('month', created_at) = '2026-01-01'`，优化器通常无法裁剪，因为分区键被函数包住了。需要月份过滤时，优先写半开区间 `>= 月初 AND < 下月初`，这样既能裁剪，也能正确使用索引。

分区裁剪是“减少扫描量”的第一层优化；分区内如果还要按订单号查事件，则需要分区内索引（后面会创建）。
---

## 24.3 查询与索引优化

### 24.3.1 先看基线：没有索引时优化器怎么做

“优化”不能只看最终耗时，要先记录基线执行计划和缓冲区访问，再决定加什么索引。下面查询顾客 5 最近 10 笔已付款订单：

```sql
SELECT order_no, status, total_amount, created_at
FROM capstone.orders
WHERE customer_id = 5
  AND status = 'paid'
ORDER BY created_at DESC
LIMIT 10;
```

在创建业务索引前，用 `EXPLAIN (ANALYZE, BUFFERS)` 观察：

```sql
EXPLAIN (ANALYZE, BUFFERS)
SELECT order_no, status, total_amount, created_at
FROM capstone.orders
WHERE customer_id = 5
  AND status = 'paid'
ORDER BY created_at DESC
LIMIT 10;
```

示例输出（成本数值可能随统计信息略有变化）：

```text
Limit  (cost=553.61..553.63 rows=10 width=34) (actual time=0.457..0.457 rows=10.00 loops=1)
  Buffers: shared hit=250
  ->  Sort  (cost=553.61..554.03 rows=167 width=34) (actual time=0.457..0.457 rows=10.00 loops=1)
        Sort Key: created_at DESC
        Sort Method: top-N heapsort  Memory: 26kB
        Buffers: shared hit=250
        ->  Seq Scan on orders  (cost=0.00..550.00 rows=167 width=34) (actual time=0.004..0.442 rows=166.00 loops=1)
              Filter: ((customer_id = 5) AND (status = 'paid'::text))
              Rows Removed by Filter: 19834
              Buffers: shared hit=250
Planning Time: 0.009 ms
Execution Time: 0.460 ms
```

这里有两个信号：

1. `Seq Scan` 扫描了 20000 行，只留下 166 行，过滤掉 19834 行；
2. `Sort Method: top-N heapsort` 说明 `LIMIT 10` 已经让排序只维护前 10 行，没有排序全部数据；但扫描仍是全表。

在 2 万行时 0.46 ms 看起来可以接受；当订单涨到 500 万行，顺序扫描会线性变慢，且每次都要读大量无关页面。索引的目标是把它变成“直接定位相关行”。

### 24.3.2 根据查询模式创建索引

我们一次性创建 5 个索引，分别服务不同工作负载：

```sql
CREATE INDEX orders_customer_created_idx
    ON capstone.orders (customer_id, created_at DESC)
    INCLUDE (order_no, status, total_amount);

CREATE INDEX orders_created_idx
    ON capstone.orders (created_at);

CREATE INDEX orders_open_idx
    ON capstone.orders (customer_id, created_at DESC)
    INCLUDE (order_no, status, total_amount)
    WHERE status IN ('created', 'paid');

CREATE INDEX order_items_book_idx
    ON capstone.order_items (book_id, order_id)
    INCLUDE (quantity, unit_price);

CREATE INDEX order_events_order_idx
    ON capstone.order_events (order_id, created_at DESC);

VACUUM (ANALYZE) capstone.orders;
VACUUM (ANALYZE) capstone.order_items;
VACUUM (ANALYZE) capstone.inventory;
```

逐个解释设计理由：

- **`orders_customer_created_idx`**：等值 `customer_id` + 按时间排序；`INCLUDE` 覆盖查询中的 `order_no/status/total_amount`，使许多查询可以走 Index Only Scan；`status` 放在 INCLUDE 而不是索引键，是因为它不参与定位/排序，只用于过滤和返回。
- **`orders_created_idx`**：服务“某月/某时间段的订单”范围查询和月度报表；分区裁剪后，物化视图/报表经常按时间过滤。
- **`orders_open_idx`**：只包含 `created`/`paid` 的未完结订单。未完结订单在业务上通常只占一小部分，部分索引体积小、维护成本低，且查询条件匹配 `status IN ('created','paid')` 时更容易被优化器选中。本例最终优化器选了它而不是全量的 `orders_customer_created_idx`，因为过滤条件正好落在部分索引谓词内。
- **`order_items_book_idx`**：从 `book_id` 查明细再按 `order_id` 关联订单，用于热销榜和“某本书的销售明细”；`INCLUDE` 覆盖数量和单价，避免回表。
- **`order_events_order_idx`**：分区表上的索引会为每个分区创建对应的本地索引；它服务“查某订单的事件时间线”，也是分区裁剪之后分区内的第二层过滤。

### 24.3.3 再看优化后的执行计划

```sql
EXPLAIN (ANALYZE, BUFFERS)
SELECT order_no, status, total_amount, created_at
FROM capstone.orders
WHERE customer_id = 5
  AND status = 'paid'
ORDER BY created_at DESC
LIMIT 10;

SELECT order_no, status, total_amount, created_at
FROM capstone.orders
WHERE customer_id = 5
  AND status = 'paid'
ORDER BY created_at DESC
LIMIT 10;
```

示例输出：

```text
Limit  (cost=0.28..1.40 rows=10 width=34) (actual time=0.011..0.013 rows=10.00 loops=1)
  Buffers: shared hit=1 read=2
  ->  Index Only Scan using orders_open_idx on orders  (cost=0.28..18.96 rows=167 width=34) (actual time=0.011..0.011 rows=10.00 loops=1)
        Index Cond: (customer_id = 5)
        Filter: (status = 'paid'::text)
        Heap Fetches: 0
        Index Searches: 1
        Buffers: shared hit=1 read=2
Planning:
  Buffers: shared hit=27
Planning Time: 0.054 ms
Execution Time: 0.018 ms
```

```text
   order_no   | status | total_amount |       created_at       
--------------+--------+--------------+------------------------
 CAP-00000221 | paid   |        63.00 | 2026-02-17 01:00:00+08
 CAP-00000581 | paid   |        61.00 | 2026-02-17 01:00:00+08
 CAP-00000941 | paid   |        62.50 | 2026-02-17 01:00:00+08
 CAP-00001301 | paid   |        64.00 | 2026-02-17 01:00:00+08
 CAP-00001661 | paid   |        62.00 | 2026-02-17 01:00:00+08
 CAP-00002021 | paid   |        63.50 | 2026-02-17 01:00:00+08
 CAP-00002381 | paid   |        61.50 | 2026-02-17 01:00:00+08
 CAP-00002741 | paid   |        63.00 | 2026-02-17 01:00:00+08
 CAP-00003101 | paid   |        61.00 | 2026-02-17 01:00:00+08
 CAP-00003461 | paid   |        62.50 | 2026-02-17 01:00:00+08
(10 rows)
```

结果返回 10 行，全部落在同一时间（实验数据中顾客 5 的已付款订单恰好共享一个生成时间），但按 `created_at DESC` 排序的查询仍然验证了索引可用。优化后执行时间从约 0.46 ms 降到约 0.018 ms，缓冲区访问从 250 个页面降到 3 个页面，且使用了 Index Only Scan（`Heap Fetches: 0`）；数据量越大差距越明显。

### 24.3.4 热销榜查询

月度热销榜需要连接明细、图书，并按时间范围过滤订单：

```sql
SELECT b.title, sum(oi.quantity) AS units_sold
FROM capstone.order_items oi
JOIN capstone.orders o ON o.order_id = oi.order_id
JOIN shop.books b ON b.book_id = oi.book_id
WHERE o.created_at >= '2026-01-01 00:00:00+00'
  AND o.created_at <  '2026-02-01 00:00:00+00'
  AND o.status IN ('paid', 'shipped', 'completed')
GROUP BY b.title
ORDER BY units_sold DESC, b.title
LIMIT 10;
```

示例输出：

```text
      title       | units_sold 
------------------+------------
 数字时代的消费   |        530
 长江与黄河       |        530
 云原生架构       |        528
 亲子阅读指南     |        528
 从零构建推荐系统 |        528
 小团队管理手册   |        528
 星星为什么会发光 |        528
 月落长安         |        528
 活着的光         |        528
 海洋与帝国       |        528
(10 rows)
```

> 上面的示例行按 `units_sold DESC, title` 排序；实际输出顺序由 `title` 决定并列时的先后，中文标题按数据库排序规则排序。可以用 `EXPLAIN (ANALYZE, BUFFERS)` 查看该查询：优化器会使用 `orders_created_idx` 过滤 1 月订单、`order_items_book_idx` 做明细连接，再按图书汇总。对小结果集来说，执行计划是否使用索引取决于统计信息与选择率，不能用“一定走索引”作为验收标准。

### 24.3.5 查看索引使用情况

索引建出来后并不是“永远有效”。有些索引可能从未被使用，有些查询会因为统计信息过期而走错计划。可以用 `pg_stat_user_indexes` 和 `pg_statio_user_indexes` 观察：

SELECT relname, indexrelname, idx_scan, idx_tup_read, idx_tup_fetch
FROM pg_stat_user_indexes
WHERE schemaname = 'capstone' AND relname = 'orders'
ORDER BY indexrelname;

示例输出（`idx_scan` 会随此后执行章节中的查询而变化）：

```text
   relname |        indexrelname         | idx_scan | idx_tup_read | idx_tup_fetch 
-----------+-----------------------------+----------+--------------+---------------
 orders    | orders_created_idx          |        0 |            0 |             0
 orders    | orders_customer_created_idx |        0 |            0 |             0
 orders    | orders_idempotency_key_key  |        0 |            0 |             0
 orders    | orders_open_idx             |        0 |            0 |             0
 orders    | orders_order_no_key         |        0 |            0 |             0
 orders    | orders_pkey                 |        0 |            0 |             0
(6 rows)
```

（不同分区/索引行数会因版本和访问顺序不同；上表只展示关键列，实际查询会返回所有匹配索引。）

如果某个索引连续很长时间 `idx_scan = 0`，先别急着删除：它可能是为低概率查询/约束/唯一性保留的，也可能只是还没被访问到。删索引前应同时确认：没有唯一约束依赖、没有外键引用、没有 `EXCLUDE` 约束依赖，并用 `pg_stat_statements` 或查询日志证明该访问模式确实不存在。`pg_stat_user_indexes` 的统计在实例重启或统计重置后会清零。

---

## 24.4 分区维护、VACUUM 与监控

### 24.4.1 查看分区树与分区大小

```sql
SELECT relid::regclass AS relname, level, isleaf
FROM pg_partition_tree('capstone.order_events')
ORDER BY relid::regclass::text;
```

示例输出：

```text
          relname           | level | isleaf 
----------------------------+-------+--------
 capstone.order_events      |     0 | f
 capstone.order_events_2025_12 | 1 | t
 capstone.order_events_2026_01 | 1 | t
 capstone.order_events_2026_02 | 1 | t
 capstone.order_events_default | 1 | t
(5 rows)
```

还可以按分区查看精确行数与磁盘大小：

```sql
SELECT relname,
       pg_size_pretty(pg_total_relation_size(oid)) AS total_size
FROM pg_class
WHERE oid IN (
    SELECT relid FROM pg_partition_tree('capstone.order_events')
)
ORDER BY total_size DESC;
```

生产环境的典型分区维护操作：

- **提前建下个月分区**：不要等月初才发现默认分区变大。默认分区适合兜底，不适合长期承载大量数据，否则后续 `DETACH`/归档成本很高。
- **归档/卸载旧分区**：确认不再需要在线访问后，使用 `ALTER TABLE ... DETACH PARTITION`（若要求不阻塞读写可用 `CONCURRENTLY`，PG 14+），再备份或导出旧表，最后 `DROP TABLE`。
- **给分区建约束/索引**：在父表上建索引会自动为已有和未来分区创建索引（未来分区在建分区时继承）；单独某个分区上的索引要评估是否只在特定月份需要。
- **默认分区的坑**：如果某个月的数据错误地进入默认分区，之后想把它 `ATTACH` 到具体月份分区，需要先确认该分区中只有目标月份的数据。

### 24.4.2 清理与统计信息

`VACUUM` 负责回收死元组占用的空间并更新可见性映射/统计信息；`ANALYZE` 更新优化器需要的列统计。这里对事件表做一次带 ANALYZE 的 VACUUM：

```sql
VACUUM (ANALYZE) capstone.order_events;
```

查看表级统计：

```sql
SELECT relname, n_live_tup, n_dead_tup, last_vacuum, last_autovacuum,
       last_analyze, last_autoanalyze
FROM pg_stat_user_tables
WHERE schemaname = 'capstone'
  AND relname IN ('orders', 'order_items', 'inventory', 'customer_notes')
ORDER BY relname;
```

示例输出：

```text
    relname    | n_live_tup | n_dead_tup |         last_vacuum         | last_autovacuum |         last_analyze         | last_autoanalyze 
---------------+------------+------------+-----------------------------+-----------------+-------------------------------+------------------
 customer_notes |         24 |          0 |                             |                 | 2026-12-18 12:31:06.771154+08 | 
 inventory      |        128 |          0 | 2026-12-18 12:31:06.855632+08 |                 | 2026-12-18 12:31:06.855725+08 | 
 order_items    |      40000 |          0 | 2026-12-18 12:31:06.833359+08 |                 | 2026-12-18 12:31:06.85491+08  | 
 orders         |      20000 |          0 | 2026-12-18 12:31:06.809494+08 |                 | 2026-12-18 12:31:06.830456+08 | 
(4 rows)
```

这里的 `n_live_tup` 是统计信息累计的估算值，可能因 INSERT/UPDATE 的统计延迟而与真实行数略有差异；判断精确行数用 `count(*)`，判断膨胀用 `n_dead_tup`、`pg_stat_all_tables` 和 `VACUUM (VERBOSE)`。上表中的时间戳来自一次全新装载后的验证运行，实际值会随运行时间变化。监控自动清理优先级可用 PG 19 的 `pg_stat_autovacuum_scores`：

SELECT relname, round(score::numeric, 2) AS score, do_vacuum, do_analyze
FROM pg_stat_autovacuum_scores
WHERE schemaname = 'capstone'
  AND relname IN ('orders', 'order_items', 'inventory', 'customer_notes')
ORDER BY relname;

示例输出（score 与触发表操作后会变化）：

```text
    relname    | score | do_vacuum | do_analyze 
---------------+-------+-----------+------------
 customer_notes |  0.00 | f         | f
 inventory      |  0.00 | f         | f
 order_items    |  0.00 | f         | f
 orders         |  0.00 | f         | f
(4 rows)
```

刚完成批量装载时 `score` 可能非常小或显示为 0.00，说明还没接近自动清理触发阈值；随着死元组和修改积累，分数会上升并可能让 `do_vacuum`/`do_analyze` 变为 `t`。实际排查时应看哪些表分数持续升高，以及自动清理是否被长事务阻塞。若 `orders` 的死元组持续增长但 `do_vacuum=f`，应检查是否有长事务阻止清理（`pg_stat_activity` 的 `xact_start`）或表级 `autovacuum_enabled` 被关掉。不要手改系统目录来“修”统计；`ANALYZE`/`VACUUM`/等待 autovacuum 才是正常路径。

> **REPACK 提示**：PG 19 的 `REPACK` 可以在线整理表/索引并更新统计信息；普通 `REPACK (ANALYZE) capstone.orders;` 不能在事务块中执行，`REPACK (CONCURRENTLY)` 要求表有主键/identity 索引且不能用于分区表、临时表等。本章演示数据量较小，`VACUUM (ANALYZE)` 已经足够；生产中的大表整理应先在测试环境验证锁与额外 WAL 空间（参考第 23 章）。

### 24.4.3 观察正在运行的 SQL 与锁等待

```sql
SELECT pid, usename, state, wait_event_type, wait_event,
       now() - xact_start AS xact_age,
       left(query, 80) AS query
FROM pg_stat_activity
WHERE datname = current_database()
  AND pid <> pg_backend_pid()
ORDER BY xact_start NULLS LAST;
```

示例输出（取决于当前是否有其他会话；若没有其他会话，则除过滤掉的本连接外返回 0 行。下面是一个正在执行 `pg_sleep` 的会话示意）：

```text
 pid  | usename | state  | wait_event_type | wait_event | xact_age |          query           
------+---------+--------+-----------------+------------+----------+-------------------------
 8612 | root    | active | Timeout         | PgSleep    | 00:00:02 | SELECT pg_sleep(2)
(1 row)
```

在排查“查询慢”时，先区分是 CPU/IO 慢、等锁、还是等客户端：

- `wait_event_type = 'Lock'`：等行锁/表锁，需查看 `pg_locks` 和阻塞会话（第 11 章）；
- `wait_event_type = 'IO'`：等磁盘/缓冲区读写；
- `wait_event_type = 'Client'`：在等客户端发送数据或提交；
- `state = 'idle in transaction'`：事务开着但应用没继续执行，可能是连接池/应用 bug，会阻止 VACUUM；
- `xact_age` 很大：即使当前没有活动查询，也可能持有旧快照；`application_name` 和 `backend_start` 有助于定位来源。

完整慢 SQL 分析应结合 `pg_stat_statements`（第 21 章）或 `auto_explain`，不要只凭 `EXPLAIN` 的理论成本下结论。

---

## 24.5 安全：RLS 与最小权限

### 24.5.1 客服角色的权限边界

`capstone_support` 只获得：

- `USAGE ON SCHEMA capstone`（能进入 schema，不代表能看所有表）；
- `SELECT, INSERT, UPDATE ON customer_notes`（能读写备注表）；
- 备注表 identity 序列的 `USAGE, SELECT`，用于 INSERT。

它没有 `capstone.orders`、`inventory` 等表的权限，也没有 `BYPASSRLS` 属性，因此查询 `customer_notes` 时只能看到 `current_setting('capstone.customer_id', true)` 对应的顾客数据。注意：**表的所有者默认不受 RLS 约束**，而超级用户和拥有 `BYPASSRLS` 的角色也会绕过 RLS；生产里不要给客服角色 `BYPASSRLS`。

### 24.5.2 验证 RLS 隔离

```sql
SET ROLE capstone_support;
SET capstone.customer_id = '1';

SELECT count(*) AS visible_notes FROM capstone.customer_notes;

SELECT note_id, customer_id, note
FROM capstone.customer_notes
LIMIT 1;

UPDATE capstone.customer_notes
SET note = '客户偏好与联系记录：陈雨（2026-01 已核对）'
WHERE note_id = 1;

SET capstone.customer_id = '2';

UPDATE capstone.customer_notes
SET note = '越权修改测试'
WHERE note_id = 1;

RESET capstone.customer_id;

SELECT count(*) AS no_context_notes FROM capstone.customer_notes;

RESET ROLE;

SELECT count(*) AS all_notes FROM capstone.customer_notes;
```

示例输出：

```text
 visible_notes 
---------------
             1
(1 row)

 note_id | customer_id |            note             
---------+-------------+-----------------------------
       1 |           1 | 客户偏好与联系记录：陈雨
(1 row)

UPDATE 1

UPDATE 0

 no_context_notes 
------------------
                0
(1 row)

 all_notes 
-----------
        24
(1 row)
```

> **RLS 与函数**：如果在 `SECURITY DEFINER` 函数里查询 `customer_notes`，默认以函数所有者身份运行，可能绕过 RLS；需要 `SECURITY INVOKER` 或显式设计权限边界。本章的 RLS 示例是直接执行 SQL，不涉及 definer 绕过问题。测试后注意 `RESET ROLE`，否则后续 `DROP SCHEMA` 可能因权限不足失败。

### 24.5.3 `FORCE ROW LEVEL SECURITY`

如果表的所有者（例如 `capstone` 的运维角色）也需要被 RLS 约束，可以：

```sql
ALTER TABLE capstone.customer_notes FORCE ROW LEVEL SECURITY;
```

但当前示例的建表和清理都由当前超级用户/对象所有者执行，启用 FORCE 后，所有者自己执行的 `SELECT` 也会被策略过滤，必须显式设置 `capstone.customer_id` 或 `RESET ROLE`/超级用户绕过。生产中使用 FORCE 前要确认所有后台任务、函数、运维脚本都能带上正确的会话参数，否则可能“突然看不到数据”。

### 24.5.4 视图与列级权限

如果客服只需要看备注，而不该看到某些内部字段，可以再建一个视图，或使用列级 `GRANT SELECT (column)`。第 19 章讲过：普通视图默认以视图所有者权限执行，可能绕过基表 RLS；PG 15+ 可以用 `CREATE VIEW ... WITH (security_invoker = true)` 让视图按调用者权限检查。本章不额外建视图，避免让示例对象数量膨胀；实际系统中建议把“只读脱敏视图”和“可写基表”分开授权。

---

## 24.6 幂等事务与并发控制

### 24.6.1 重复下单与库存原子扣减

先记录下单前的库存：

```sql
SELECT store_id, book_id, stock
FROM capstone.inventory
WHERE store_id = 1 AND book_id = 1;
```

执行第一次下单：

```sql
SELECT * FROM capstone.create_order(
    'CAP-2026-0001', 1, 1, 1, 2, 'idem-2026-0001'
);
```

再次提交完全相同的请求（同一订单号）：

```sql
SELECT * FROM capstone.create_order(
    'CAP-2026-0001', 1, 1, 1, 2, 'idem-2026-0001'
);
```

检查订单、明细和库存：

```sql
SELECT o.order_no, o.status, o.total_amount,
       oi.book_id, oi.quantity, oi.unit_price, oi.line_total,
       i.stock AS stock_after
FROM capstone.orders o
JOIN capstone.order_items oi ON oi.order_id = o.order_id
JOIN capstone.inventory i ON i.store_id = o.store_id AND i.book_id = oi.book_id
WHERE o.order_no = 'CAP-2026-0001';
```

示例输出：

```text
         order_no         | status  | total_amount | book_id | quantity | unit_price | line_total | stock_after 
--------------------------+---------+--------------+---------+----------+------------+------------+-------------
 CAP-2026-0001            | created |       178.00 |       1 |        2 |      89.00 |     178.00 |          21
(1 row)
```

第一次调用返回 `created = true`，第二次返回 `created = false`；库存只扣了一次（原始 23，仓库扣 2 后为 21），订单也只有一条。这就是幂等：重复请求不会产生重复副作用。

### 24.6.2 库存不足时整体回滚

用一个超出库存的数量触发异常，并用 `DO` 块捕获后继续：

```sql
SELECT stock FROM capstone.inventory
WHERE store_id = 1 AND book_id = 1;

DO $$
BEGIN
    PERFORM * FROM capstone.create_order(
        'CAP-2026-FAIL', 1, 1, 1, 1000, 'idem-fail'
    );
EXCEPTION WHEN raise_exception THEN
    RAISE NOTICE 'caught: %', SQLERRM;
END;
$$;

SELECT count(*) AS failed_order_rows
FROM capstone.orders
WHERE order_no = 'CAP-2026-FAIL';

SELECT stock FROM capstone.inventory
WHERE store_id = 1 AND book_id = 1;
```

示例输出：

```text
 stock 
-------
    21
(1 row)

NOTICE:  caught: insufficient stock for book 1 at store 1
DO

 failed_order_rows 
-------------------
                 0
(1 row)

 stock 
-------
    21
(1 row)
```

`create_order` 内部先插入 `orders`，再扣库存；库存扣减失败抛出 `insufficient stock`，整个 SQL 语句回滚，所以订单头不会残留。注意 `DO` 块里的 `EXCEPTION` 形成一个子事务，异常被捕获后该子事务回滚；如果不捕获，错误会直接返回给客户端并终止当前事务。

> **序列不参与回滚**：订单 `order_id` 使用 identity，每次尝试插入（即使后面失败或被回滚）都可能消耗序列值，所以后续订单号出现“跳号”是正常现象。不要用 identity 值是否连续来判断是否丢单；业务幂等要用 `order_no`/`idempotency_key` 唯一约束，而不是依赖序列连续性。

### 24.6.3 并发编辑：乐观锁版本

订单的 `version` 字段用于“用户编辑订单”等并发场景：读取时带版本，更新时用版本号作为条件。

```sql
UPDATE capstone.orders
SET status = 'paid',
    version = version + 1
WHERE order_no = 'CAP-2026-0001'
  AND version = 1
RETURNING order_no, status, version;
```
示例输出：

```text
    order_no     | status | version 
-----------------+--------+---------
 CAP-2026-0001   | paid   |       2
(1 row)
```

说明：如果两个会话同时读取到 `version=1`，只有一个会话的 `UPDATE ... WHERE version=1` 会成功（返回 1 行），另一个返回 0 行；应用需要重新读取最新版本再合并修改。对于库存字段，使用 `stock >= p_quantity` 的条件更新比“乐观锁版本”更直接，因为库存扣减本身就是原子条件操作；两种模式不要混用。

### 24.6.4 死锁、锁超时与重试

下单事务涉及多行更新时，若不同事务以不同顺序扣减同一组库存，就可能形成死锁。PostgreSQL 检测到死锁时会中止其中一个事务，并抛出类似：

```text
ERROR:  deadlock detected
DETAIL:  Process 12345 waits for ShareLock on transaction 67890; blocked by process 67890.
HINT:  See server log for query details.
```

处理原则：

1. **统一加锁顺序**：如果订单包含多本书，应用层按 `(store_id, book_id)` 排序后再扣库存，避免交叉等待；
2. **设置 `lock_timeout` / `statement_timeout`**：防止一个请求无限等待；
3. **对死锁/序列化失败做有限重试**：只对可重试错误（SQLSTATE `40P01` 死锁、`40001` 序列化失败）重试，并使用指数退避；
4. **重试必须保证幂等**：重试前使用同一 `order_no`/`idempotency_key`，否则会重复下单；
5. **不要在事务里等远程调用/用户输入**：事务越长，锁持有越久，冲突概率越高。

生产应用的推荐流程是“校验参数 → 事务内调用函数/执行原子 SQL → 提交”，不要在事务中调用 HTTP 接口或等待人工操作。连接池的事务超时、`idle_in_transaction_session_timeout` 也是防止长事务拖垮数据库的必要配置。

---

## 24.7 故障排查与上线清单

### 24.7.1 从现象到根因的排查路径

生产中的“慢”通常不是一个原因造成的。先按下面的顺序把问题分层，避免一上来就调参数或加索引：

```mermaid
flowchart TD
    A[告警/用户反馈：慢或超时] --> B{是否有会话在等锁或长事务?}
    B -->|是| C[查 pg_stat_activity / pg_locks<br/>确认阻塞链与 idle in transaction]
    B -->|否| D[用 EXPLAIN ANALYZE BUFFERS<br/>复现目标查询]
    D --> E[检查：统计信息、索引选择、分区裁剪、排序/临时文件]
    E --> F[修改 SQL / 索引 / 分区 / work_mem]
    F --> G[对比计划与耗时，做回归验证]
    G --> H[上线并持续观察<br/>pg_stat_statements、autovacuum scores、日志]
    C --> I[处理长事务/锁超时/重试幂等]
    I --> G
```

几个实践中容易忽略的点：

- **先确认是不是数据库慢**：应用线程池耗尽、网络、DNS、连接池等待，都表现为“SQL 慢”。结合 `pg_stat_activity` 的 `state`、`wait_event` 和 `xact_start` 判断。
- **不要只调 `work_mem`**：排序落盘只是结果，根因可能是缺少索引、排序键选择差、返回大量行或 `OFFSET` 过深；先改查询和索引，再考虑内存。
- **索引不是越多越好**：每个索引都会增加写入成本、缓存占用和 VACUUM 负担；上线前评估查询收益与写放大。
- **统计信息会过期**：大批量导入后要 `ANALYZE`；分区表注意父表和分区的统计信息，必要时检查扩展统计。
- **验证清理与回滚**：任何“优化”都要验证回滚路径、幂等性和并发行为，而不只是单会话执行时间。
- **记录基线**：保留上线前的关键查询计划、耗时、缓冲区访问和业务指标；没有基线就无法判断优化是否有效。

### 24.7.2 上线前检查清单

- [ ] 表结构与约束：主键、唯一约束、外键、`CHECK` 是否覆盖核心不变量；分区边界是否预留足够未来月份。
- [ ] 索引清单：每个索引都有对应查询或约束理由；用 `EXPLAIN` 验证关键路径；准备回滚/删除语句。
- [ ] 统计信息：批量装载后执行 `ANALYZE`；检查 `pg_stats` 与必要时的扩展统计。
- [ ] 慢查询与锁：配置 `statement_timeout`、`lock_timeout`、`idle_in_transaction_session_timeout`；应用对死锁/序列化失败有有限重试。
- [ ] 备份恢复：验证 `pg_dump`/`pg_basebackup` 与 PITR 恢复演练，而不是只确认备份任务成功。
- [ ] 监控：接入连接数、事务回滚、缓冲区命中、临时文件、autovacuum 分数和锁等待；设置合理告警阈值。
- [ ] 安全：最小权限、RLS 策略、`SECURITY DEFINER` 的 `search_path` 固定、敏感列权限和 SSL 配置。
- [ ] 迁移与发布：DDL 迁移可重复执行、失败可回滚；大表 DDL 评估锁时间，必要时使用 `CONCURRENTLY` 或分批迁移。
- [ ] 应用连接：使用参数化查询；连接池事务模式与 `DISCARD ALL` 行为已确认；避免在事务中等待外部调用。
- [ ] 容灾与容量：磁盘、WAL、连接数、分区数量和表膨胀趋势有容量评估。

---

## 24.8 练习

1. **分区裁剪验证**：查询 2026 年 2 月的订单事件数，并用 `EXPLAIN (COSTS OFF)` 确认只扫描了对应月份分区。

```sql
EXPLAIN (COSTS OFF)
SELECT count(*)
FROM capstone.order_events
WHERE created_at >= '2026-02-01+00'
  AND created_at < '2026-03-01+00';
```

示例输出（时区显示可能随会话时区不同）：

```text
Aggregate
  ->  Seq Scan on order_events_2026_02 order_events
        Filter: ((created_at >= '2026-02-01 08:00:00+08'::timestamp with time zone) AND (created_at < '2026-03-01 08:00:00+08'::timestamp with time zone))
(3 rows)
```

2. **幂等性排查**：调用 `create_order` 两次相同请求后，第二次返回 `created = false`，但库存被扣了两次。列出至少两个可能原因和验证方法（提示：唯一约束、事务边界、库存扣减是否在冲突判断之前执行、异常是否被吞掉）。

3. **RLS 权限解释**：为什么超级用户/表所有者查询 `customer_notes` 能看到 24 行，而 `capstone_support` 设置 `capstone.customer_id='1'` 后只能看到 1 行？如果希望表所有者也被 RLS 约束，应该使用什么语句？

4. **索引维护**：`pg_stat_user_indexes.idx_scan` 为 0 时，为什么不能立刻删除索引？请说出至少三个需要先确认的事项。

**参考要点**：

1. 查询应只出现 `order_events_2026_02`，而不是父表或所有分区；如果没有裁剪，检查分区键条件是否使用常量、是否对分区键使用了不可裁剪的函数。
2. 常见原因包括：`idempotency_key` 唯一约束缺失或未正确捕获冲突；冲突判断与库存扣减不在同一事务/条件路径；异常被捕获但事务未回滚；外部重试导致重复执行。验证时查订单表重复行、库存前后值、`pg_stat_activity` 和函数日志。
3. 超级用户和表所有者默认绕过 RLS；`capstone_support` 不是表所有者且没有 `BYPASSRLS`，因此受策略过滤。若要约束所有者，执行 `ALTER TABLE capstone.customer_notes FORCE ROW LEVEL SECURITY;`，并确保后台任务设置正确的会话参数。
4. 需要确认是否有唯一/外键/排他约束依赖、索引是否服务低频但关键的查询、统计是否尚未刷新、是否存在只读副本或统计重置；删索引前用 `pg_stat_statements` 和日志验证，并准备重建方案。

---

## 24.9 清理

本章所有对象都在 `capstone` schema 中，另有一个演示角色。验证完毕后清理：

```sql
DROP SCHEMA IF EXISTS capstone CASCADE;
DROP ROLE IF EXISTS capstone_support;

SELECT count(*) AS capstone_schemas
FROM pg_namespace
WHERE nspname = 'capstone';

SELECT count(*) AS capstone_roles
FROM pg_roles
WHERE rolname = 'capstone_support';
```

示例输出（`DROP SCHEMA ... CASCADE` 会级联删除表、分区、函数和分区上的索引）：

```text
NOTICE:  drop cascades to 6 other objects
DETAIL:  drop cascades to table capstone.inventory
drop cascades to table capstone.orders
drop cascades to table capstone.order_items
drop cascades to table capstone.order_events
drop cascades to table capstone.customer_notes
drop cascades to function capstone.create_order(text,integer,integer,integer,integer,text)
DROP SCHEMA
DROP ROLE

 capstone_schemas 
------------------
                0
(1 row)

 capstone_roles 
----------------
              0
(1 row)
```

> 清理前确保已退出 `capstone_support` 角色（`RESET ROLE;`），否则当前会话可能无权删除 schema 中的对象。

---

## 24.10 本章小结

本章围绕一个小型书店订单系统，把前面各章的能力串成一条完整链路：

- **建模**：从业务不变量出发设计主表、分区事件表、生成列和幂等下单函数；分区表按时间切片，查询要配合分区键才能裁剪。
- **查询优化**：先用 `EXPLAIN (ANALYZE, BUFFERS)` 建立基线，再按访问模式创建部分索引/覆盖索引；优化后验证行数、缓冲区访问和执行时间，而不是只看理论成本。
- **统计与维护**：`VACUUM`/`ANALYZE`、表统计与 PG 19 的 `pg_stat_autovacuum_scores` 帮助发现膨胀和清理压力；`REPACK` 适用于需要整理表/索引的场景，但要注意锁和并发限制。
- **安全**：RLS 配合最小权限角色限制行级访问；`FORCE ROW LEVEL SECURITY` 可约束所有者，但会影响后台任务，需显式设置会话参数。
- **并发与可靠性**：幂等键 + 唯一约束防止重复下单；异常/库存不足通过事务或子事务回滚；乐观锁与条件更新处理并发编辑；死锁通过统一加锁顺序、超时和有限重试来控制。
- **运维闭环**：慢查询排查先分层定位（锁/事务/计划/统计/配置），再修改并回归验证；上线前检查索引、备份、监控、权限和迁移方案，保留可回滚路径。

把这一章当作一个模板：换一个业务领域时，仍然按照“需求与不变量 → 建模与分区 → 查询与索引 → 事务与并发 → 安全与权限 → 监控与运维”的顺序推进，就能把零散的 PostgreSQL 特性组织成可上线的系统设计。
