# 附录 A：SQL 速查手册

本附录按主题汇总 PostgreSQL 19 中最常用的语法、函数、系统视图与运维命令，适合在阅读正文或排查问题时快速查阅。实际语法以官方文档为准；标注了版本的条目需要相应版本支持。

## A.1 psql 常用命令

| 命令 | 作用 |
|---|---|
| `\l` / `\l+` | 列出数据库 |
| `\dn` | 列出 schema |
| `\dt` / `\dt+ shop.*` | 列出表及大小 |
| `\d table` / `\d+ table` | 查看表结构、索引、约束 |
| `\di` | 列出索引 |
| `\dv` / `\dm` | 列出视图 / 物化视图 |
| `\df` / `\df+ func` | 列出函数 / 查看函数定义 |
| `\du` / `\dg` | 列出角色 |
| `\dp table` | 查看表权限（ACL） |
| `\x` | 切换扩展显示（适合宽表） |
| `\timing` | 显示 SQL 执行时间 |
| `\e` | 编辑上一条查询 |
| `\i file.sql` | 执行 SQL 文件 |
| `\copy table FROM 'file.csv' CSV HEADER` | 客户端 COPY |
| `\set ON_ERROR_STOP on` | 遇错停止执行脚本 |
| `\c dbname` | 切换数据库 |
| `\conninfo` | 显示当前连接信息 |

常用非交互参数：

```text
psql -X -v ON_ERROR_STOP=1 -h 127.0.0.1 -p 5433 -U root -d pgbook -f script.sql
psql -X -h 127.0.0.1 -p 5433 -U root -d pgbook -c "SELECT now();"
```

## A.2 SQL 逻辑执行顺序

```text
FROM / JOIN
  -> WHERE
  -> GROUP BY
  -> HAVING
  -> 窗口函数
  -> SELECT 投影
  -> DISTINCT
  -> UNION / INTERSECT / EXCEPT
  -> ORDER BY
  -> LIMIT / OFFSET
```

注意：`SELECT` 别名通常在 `ORDER BY` 中可用，但在 `WHERE` 中不可用；`HAVING` 过滤分组后的结果，`WHERE` 过滤分组前的行。

## A.3 查询与条件表达式

```sql
SELECT DISTINCT ON (category_id) category_id, title, price
FROM shop.books
ORDER BY category_id, price DESC;

SELECT count(*) FILTER (WHERE status = '已完成') AS completed,
       count(*) AS total
FROM shop.orders;

SELECT coalesce(note, '无备注') AS note_or_default,
       nullif(stock, 0) AS nonzero_stock
FROM shop.orders
LIMIT 5;

SELECT title
FROM shop.books
WHERE price BETWEEN 50 AND 150
  AND category_id = ANY (ARRAY[1, 2, 3])
  AND title ILIKE '%SQL%';

SELECT *
FROM shop.orders
WHERE ordered_at >= now() - interval '30 days';

SELECT title
FROM shop.books
WHERE (category_id, price) IN (
    SELECT category_id, max(price)
    FROM shop.books
    GROUP BY category_id
);
```

## A.4 连接与集合运算

```sql
-- 左连接保留左表全部行
SELECT c.full_name, count(o.order_id) AS order_cnt
FROM shop.customers c
LEFT JOIN shop.orders o ON o.customer_id = c.customer_id
GROUP BY c.customer_id, c.full_name;

-- LATERAL：每行调用一次子查询
SELECT c.customer_id, x.order_no, x.total_amount
FROM shop.customers c
LEFT JOIN LATERAL (
    SELECT order_no, total_amount
    FROM shop.orders o
    WHERE o.customer_id = c.customer_id
    ORDER BY o.ordered_at DESC
    LIMIT 3
) x ON true;

-- 集合运算
SELECT category_id FROM shop.books WHERE price > 100
UNION
SELECT category_id FROM shop.books WHERE stock = 0;
```

`UNION` 去重，`UNION ALL` 保留重复；`INTERSECT` 和 `EXCEPT` 同理。集合运算的列数和对应类型必须兼容。

## A.5 聚合、分组与窗口

```sql
SELECT category_id,
       count(*) AS books,
       avg(price)::numeric(10,2) AS avg_price
FROM shop.books
GROUP BY ROLLUP (category_id)
HAVING count(*) > 0
ORDER BY category_id NULLS LAST;

SELECT order_id, total_amount,
       row_number() OVER (ORDER BY total_amount DESC) AS rn,
       rank() OVER (ORDER BY total_amount DESC) AS rnk,
       lag(total_amount) OVER (PARTITION BY customer_id ORDER BY ordered_at) AS prev_amount
FROM shop.orders;

SELECT extract(month FROM ordered_at) AS month,
       sum(total_amount) AS amount
FROM shop.orders
WHERE ordered_at >= '2026-01-01+00'
GROUP BY 1
ORDER BY 1;
```

窗口函数不会把行折叠成组；`PARTITION BY` 决定分区，`ORDER BY` 决定窗口内顺序，帧子句（如 `ROWS BETWEEN 2 PRECEDING AND CURRENT ROW`）决定参与计算的行范围。

## A.6 子查询与 CTE

```sql
WITH monthly AS (
    SELECT date_trunc('month', ordered_at) AS month,
           sum(total_amount) AS amount
    FROM shop.orders
    WHERE status IN ('已付款', '已发货', '已完成')
    GROUP BY 1
)
SELECT month, amount,
       amount - lag(amount) OVER (ORDER BY month) AS diff
FROM monthly
ORDER BY month;

WITH RECURSIVE tree AS (
    SELECT category_id, name, parent_id, 1 AS depth
    FROM shop.categories
    WHERE parent_id IS NULL
    UNION ALL
    SELECT c.category_id, c.name, c.parent_id, t.depth + 1
    FROM shop.categories c
    JOIN tree t ON c.parent_id = t.category_id
)
SELECT * FROM tree ORDER BY depth, category_id;
```

`WITH ... AS MATERIALIZED` 强制物化，`NOT MATERIALIZED` 允许内联；修改类 CTE（`WITH d AS (DELETE ... RETURNING ...) SELECT ...`）可把 DML 与查询组合在一个语句中。

## A.7 数据修改与 MERGE

```sql
INSERT INTO shop.books (isbn, title, category_id, price, cost, published_on)
VALUES ('9780000000001', '示例图书', 1, 59.00, 30.00, '2026-01-01');

INSERT INTO shop.inventory_movements (book_id, change_qty, reason)
VALUES (1, 10, '补货')
ON CONFLICT DO NOTHING;

UPDATE shop.books
SET price = price * 1.05
WHERE category_id = 1
RETURNING book_id, title, price;

DELETE FROM shop.order_events
WHERE occurred_at < '2025-01-01+00'
RETURNING event_id;

MERGE INTO shop.books AS target
USING (VALUES ('9780000000001', '示例图书（修订）')) AS source(isbn, title)
ON target.isbn = source.isbn
WHEN MATCHED THEN UPDATE SET title = source.title
WHEN NOT MATCHED THEN
    INSERT (isbn, title, category_id, price, cost, published_on)
    VALUES (source.isbn, source.title, 1, 59.00, 30.00, '2026-01-01');
```

PG 19 新增 `INSERT ... ON CONFLICT DO SELECT ... RETURNING`、`COPY ... TO (FORMAT JSON)` 等能力，详见第 23 章；使用前确认目标版本。

## A.8 DDL、约束与视图

```sql
CREATE TABLE IF NOT EXISTS demo.items (
    id          bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    name        text NOT NULL,
    price       numeric(10,2) NOT NULL CHECK (price >= 0),
    created_at  timestamptz NOT NULL DEFAULT now()
);

ALTER TABLE demo.items
    ADD COLUMN IF NOT EXISTS note text;

ALTER TABLE demo.items
    ADD CONSTRAINT items_name_not_blank CHECK (name <> '') NOT VALID;
ALTER TABLE demo.items VALIDATE CONSTRAINT items_name_not_blank;

CREATE UNIQUE INDEX CONCURRENTLY items_name_uidx ON demo.items (name);

CREATE TABLE demo.orders (
    order_id bigint GENERATED ALWAYS AS IDENTITY,
    customer_id int NOT NULL,
    valid_period tstzrange NOT NULL,
    PRIMARY KEY (order_id, customer_id),
    EXCLUDE USING gist (customer_id WITH =, valid_period WITH &&)
);

ALTER TABLE demo.orders
    ADD CONSTRAINT orders_customer_fk
    FOREIGN KEY (customer_id) REFERENCES shop.customers(customer_id)
    NOT VALID;
ALTER TABLE demo.orders VALIDATE CONSTRAINT orders_customer_fk;

CREATE VIEW shop.book_prices AS
SELECT book_id, title, price FROM shop.books;

CREATE VIEW shop.book_prices_safe WITH (security_invoker = true) AS
SELECT book_id, title, price FROM shop.books;

CREATE MATERIALIZED VIEW shop.book_sales AS
SELECT b.book_id, b.title, count(oi.order_id) AS orders
FROM shop.books b
LEFT JOIN shop.order_items oi ON oi.book_id = b.book_id
GROUP BY b.book_id, b.title;

REFRESH MATERIALIZED VIEW CONCURRENTLY shop.book_sales;
```

## A.9 事务与隔离级别

```sql
BEGIN ISOLATION LEVEL READ COMMITTED;
-- ...
COMMIT;
```

| 隔离级别 | 现象 | 说明 |
|---|---|---|
| `READ COMMITTED` | 默认；语句级快照 | 同一事务内每条语句可能看到不同已提交数据 |
| `REPEATABLE READ` | 事务级快照 | 阻止不可重复读；写冲突可能报序列化失败 |
| `SERIALIZABLE` | 完全可串行化 | 使用 SSI，应用需对 `40001` 做有限重试 |

```sql
BEGIN;
SAVEPOINT before_update;
UPDATE shop.books SET price = price + 1 WHERE book_id = 1;
ROLLBACK TO SAVEPOINT before_update;
COMMIT;
```

## A.10 权限与 RLS

```sql
CREATE ROLE app_reader LOGIN PASSWORD 'change-me' NOSUPERUSER NOCREATEDB NOCREATEROLE;
GRANT CONNECT ON DATABASE pgbook TO app_reader;
GRANT USAGE ON SCHEMA shop TO app_reader;
GRANT SELECT ON ALL TABLES IN SCHEMA shop TO app_reader;

ALTER DEFAULT PRIVILEGES IN SCHEMA shop
    GRANT SELECT ON TABLES TO app_reader;

GRANT SELECT (book_id, title) ON shop.books TO app_reader;

ALTER TABLE shop.customer_notes ENABLE ROW LEVEL SECURITY;
CREATE POLICY customer_self ON shop.customer_notes
    USING (customer_id = nullif(current_setting('app.customer_id', true), '')::int);

ALTER TABLE shop.customer_notes FORCE ROW LEVEL SECURITY;
```

权限层级从高到低：`CONNECT`（数据库）→ `USAGE`（schema）→ 对象权限（SELECT/INSERT/UPDATE/DELETE/TRUNCATE/REFERENCES/TRIGGER）。`SECURITY DEFINER` 函数以所有者身份执行，应固定 `search_path` 并限制 `EXECUTE` 权限。

## A.11 索引与执行计划

```sql
CREATE INDEX books_price_idx ON shop.books (price);
CREATE INDEX books_title_lower_idx ON shop.books (lower(title));
CREATE INDEX books_active_price_idx ON shop.books (price DESC)
    WHERE is_active = true;
CREATE INDEX books_sales_covering_idx ON shop.books (category_id)
    INCLUDE (title, price);

CREATE INDEX books_title_trgm_idx ON shop.books USING gin (title gin_trgm_ops);
CREATE INDEX books_tags_gin_idx ON shop.books USING gin (tags);
CREATE INDEX books_ordered_brin_idx ON shop.orders USING brin (ordered_at);

EXPLAIN (ANALYZE, BUFFERS, SETTINGS) SELECT ...;
```

| 索引类型 | 适用场景 |
|---|---|
| B-tree | 等值、范围、排序；默认索引 |
| Hash | 仅等值（不常用） |
| GIN | 数组、JSONB、全文检索、trigram |
| GiST | 范围、几何、全文，支持 KNN |
| SP-GiST | 非平衡结构，如电话号码、文本前缀 |
| BRIN | 超大规模、物理顺序与列相关的时间/序列数据 |

## A.12 常用内置函数

| 类别 | 函数/表达式 |
|---|---|
| 字符串 | `length`、`substring`、`position`、`replace`、`split_part`、`trim`、`lpad`、`regexp_replace`、`string_agg` |
| 数值 | `round`、`ceil`、`floor`、`abs`、`mod`、`power`、`sqrt` |
| 日期时间 | `now`、`current_date`、`date_trunc`、`extract`、`age`、`make_interval`、`to_char` |
| 条件 | `CASE WHEN ... THEN ... ELSE ... END`、`coalesce`、`nullif`、`greatest`、`least` |
| 聚合 | `count`、`sum`、`avg`、`min`、`max`、`array_agg`、`jsonb_agg`、`string_agg`、`bool_and` |
| JSON | `->`、`->>`、`#>`、`#>>`、`@>`、`?`、`jsonb_path_query`、`jsonb_agg` |
| 数组 | `unnest`、`array_agg`、`array_length`、`array_append`、`= ANY` |
| 窗口 | `row_number`、`rank`、`dense_rank`、`lag`、`lead`、`first_value`、`last_value`、`sum() OVER` |
| 文本检索 | `to_tsvector`、`to_tsquery`、`plainto_tsquery`、`ts_rank`、`ts_headline` |
| 杂项 | `gen_random_uuid()`、`md5`、`encode`、`decode`、`format`、`quote_ident` |

## A.13 JSON 与全文检索

```sql
SELECT metadata ->> 'language' AS lang,
       metadata #> '{tags,0}' AS first_tag
FROM shop.books
WHERE metadata @> '{"language": "zh"}';

SELECT jsonb_path_query(metadata, '$.tags[*]')
FROM shop.books
WHERE jsonb_path_exists(metadata, '$.tags ? (@ == "SQL")');

SELECT title, ts_rank(to_tsvector('simple', title),
                      plainto_tsquery('simple', 'PostgreSQL')) AS rank
FROM shop.books
WHERE to_tsvector('simple', title) @@ plainto_tsquery('simple', 'PostgreSQL')
ORDER BY rank DESC;
```

JSONB 支持 GIN 索引（`jsonb_path_ops` 更小但只支持部分运算符）；全文检索通常用 `tsvector` + GIN，中文分词需要额外扩展或应用侧预处理。

## A.14 分区与维护

```sql
CREATE TABLE events (
    event_id bigint GENERATED ALWAYS AS IDENTITY,
    occurred_at timestamptz NOT NULL,
    payload jsonb NOT NULL DEFAULT '{}'::jsonb,
    PRIMARY KEY (event_id, occurred_at)
) PARTITION BY RANGE (occurred_at);

CREATE TABLE events_2026_01 PARTITION OF events
    FOR VALUES FROM ('2026-01-01+00') TO ('2026-02-01+00');

ALTER TABLE events DETACH PARTITION events_2026_01 CONCURRENTLY;
```

```sql
VACUUM (ANALYZE, VERBOSE) shop.orders;
ANALYZE shop.books;
REPACK (ANALYZE) shop.orders;          -- PG 19+
REPACK (CONCURRENTLY) shop.orders;     -- PG 19+，要求 identity 索引等条件
```

## A.15 备份与恢复速查

```text
# 逻辑备份
pg_dump -h 127.0.0.1 -p 5433 -U root -d pgbook -Fc -f /tmp/pgbook.dump
pg_dumpall --globals-only -h 127.0.0.1 -p 5433 -U root -f /tmp/globals.sql
pg_restore --no-owner --no-privileges -h 127.0.0.1 -p 5433 -U root -d pgbook_restore /tmp/pgbook.dump

# 基础备份与验证
pg_basebackup -D /tmp/basebackup -Fp -X stream -h 127.0.0.1 -p 5433 -U root
pg_verifybackup /tmp/basebackup
```

PITR 需要 `wal_level = replica`（或 `logical`）、`archive_mode = on`、有效的 `archive_command` 或 `archive_library`，恢复时配置 `restore_command`、`recovery_target_time` 等并使用 `recovery.signal`。详见第 20 章。

## A.16 监控与诊断

```sql
-- 当前会话与等待事件
SELECT pid, usename, state, wait_event_type, wait_event,
       now() - xact_start AS xact_age, left(query, 80)
FROM pg_stat_activity
WHERE datname = current_database();

-- 锁等待关系
SELECT a.pid AS blocked_pid, a.query AS blocked_query,
       b.pid AS blocking_pid, b.query AS blocking_query
FROM pg_stat_activity a
JOIN pg_locks l1 ON l1.pid = a.pid AND NOT l1.granted
JOIN pg_locks l2 ON l2.locktype = l1.locktype
  AND l2.database IS NOT DISTINCT FROM l1.database
  AND l2.relation IS NOT DISTINCT FROM l1.relation
  AND l2.page IS NOT DISTINCT FROM l1.page
  AND l2.tuple IS NOT DISTINCT FROM l1.tuple
  AND l2.virtualxid IS NOT DISTINCT FROM l1.virtualxid
  AND l2.transactionid IS NOT DISTINCT FROM l1.transactionid
  AND l2.classid IS NOT DISTINCT FROM l1.classid
  AND l2.objid IS NOT DISTINCT FROM l1.objid
  AND l2.objsubid IS NOT DISTINCT FROM l1.objsubid
  AND l2.pid <> a.pid AND l2.granted
JOIN pg_stat_activity b ON b.pid = l2.pid;

-- 表统计与膨胀
SELECT relname, n_live_tup, n_dead_tup, last_vacuum, last_autovacuum
FROM pg_stat_user_tables
WHERE schemaname = 'shop'
ORDER BY n_dead_tup DESC;

-- PG 19 自动清理评分
SELECT relname, score, do_vacuum, do_analyze
FROM pg_stat_autovacuum_scores
ORDER BY score DESC
LIMIT 20;

-- 锁等待统计（PG 19）
SELECT * FROM pg_stat_lock;
```

## A.17 扩展与 PG 19 新特性速查

| 扩展/特性 | 用途 | 版本提示 |
|---|---|---|
| `pg_stat_statements` | SQL 聚合耗时/调用次数 | 扩展；1.13 起有 generic/custom plan 计数等 |
| `pg_trgm` | 模糊匹配、相似度、GIN/GiST | 常用扩展 |
| `postgres_fdw` | 访问远程 PostgreSQL | 核心 contrib |
| `pgvector` | 向量类型与 ANN 索引 | 第三方扩展，需安装 |
| `REPACK` | 整理表/索引、回收空间 | PG 19+ |
| `WAIT FOR LSN` | 等待 LSN 回放/刷盘 | PG 19+ |
| `ON CONFLICT DO SELECT` | 冲突时查询已有行 | PG 19+ |
| `COPY ... TO (FORMAT JSON)` | COPY 输出 JSON | PG 19+ |
| 窗口 `IGNORE NULLS` | 忽略空值取相邻值 | PG 19+ |
| 逻辑复制序列 | 复制序列当前值 | PG 19+（`FOR ALL SEQUENCES`） |
| `pg_stat_lock` | 锁等待统计视图 | PG 19+ |
| `pg_stat_autovacuum_scores` | 自动清理评分 | PG 19+ |
| 虚拟生成列 | 不占存储、查询时计算 | PG 18+ |
| B-tree skip scan | 非前导列等值查询优化 | PG 18+（实验确认） |
| 增量备份 | `pg_basebackup --incremental` | PG 17+，需开启 WAL 摘要 |

## A.18 常见 SQLSTATE

| SQLSTATE | 含义 | 典型处理 |
|---|---|---|
| `23505` | unique_violation | 捕获冲突，走幂等/更新路径 |
| `23503` | foreign_key_violation | 检查引用顺序或删除子行 |
| `23514` | check_violation | 校验业务约束 |
| `40001` | serialization_failure | 事务重试 |
| `40P01` | deadlock_detected | 统一加锁顺序 + 有限重试 |
| `57014` | query_canceled | `statement_timeout` 或用户取消 |
| `55P03` | lock_not_available | `lock_timeout` / NOWAIT |
| `42P01` | undefined_table | 检查 schema、search_path、拼写 |
| `42703` | undefined_column | 检查列名/迁移版本 |
| `28P01` | invalid_password | 检查认证配置 |
