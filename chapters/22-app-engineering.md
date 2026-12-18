# 第 22 章 应用开发与 SQL 工程化

> 本书基于 **PostgreSQL 19** 编写。应用开发面对的数据库，不只是一个接受 SQL 的黑盒：连接如何建立、事务从哪里开始和结束、参数如何绑定、连接池如何复用会话、迁移如何加锁，都会直接决定系统的正确性、延迟和可运维性。本章从应用开发视角，把“能跑的 SQL”推进到“可上线、可回归、可观测的 SQL 工程”。

本章的目标读者是后端开发者、数据平台工程师和需要评审 SQL 的准 DBA。读完后，你应当能够：

- 解释 PostgreSQL 的连接、会话和事务模型，判断一段应用代码在什么位置开启事务、持有锁、占用连接；
- 用参数化查询、`PREPARE`/`EXECUTE`、`unnest`、`ON CONFLICT` 等方式写出既安全又高效的数据访问代码；
- 设计幂等、可重试的业务事务，并正确处理隔离级别、锁等待、语句超时和错误码；
- 理解连接池的 session/transaction/statement 三种模式，知道哪些会话状态不能跨事务池化复用；
- 用“扩展—收缩”式迁移、`NOT VALID` 约束和 `CREATE INDEX CONCURRENTLY` 控制 DDL 风险；
- 建立数据库测试、迁移回归、统计视图和日志监控的基本闭环。

> **版本提示**：本章用到的一些较新特性包括 `transaction_timeout`（自 PG 17 起支持）、`idle_session_timeout`（自 PG 14 起支持）和 `plan_cache_mode`（自 PG 12 起支持）。如果你使用更老的版本，请以其官方文档为准。PostgreSQL 19 官方文档中与本章直接相关的条目包括 `PREPARE`、`pg_prepared_statements`、`plan_cache_mode`、`DISCARD`、`CREATE INDEX`、`ALTER TABLE`、`pg_stat_activity`、`pg_stat_statements`、`pg_lock_status` 以及与连接/超时相关的运行时参数。

---

## 22.1 应用与数据库的边界

### 22.1.1 一次查询经过哪些层

一个应用请求通常经过下面这条链路：

```mermaid
flowchart LR
    App["应用代码 / 连接池客户端"] --> Pool["连接池<br/>PgBouncer 或驱动内置池"]
    Pool -->|"一条连接上的一次会话"| Backend["PostgreSQL backend 进程"]
    Backend --> Parse["解析 / 重写 / 计划"]
    Parse --> Exec["执行器 / 事务管理器"]
    Exec --> Buffer["shared_buffers / WAL"]
    Buffer --> Disk["数据文件 / WAL 文件"]
    Exec --> Locks["锁表 / 等锁 / MVCC 快照"]
    Locks --> Exec
```

PostgreSQL 使用“一连接一后端进程”的架构。每条客户端连接对应一个后端进程，进程在连接期间会持有会话状态：当前事务、临时表、预处理语句、会话级 GUC、advisory lock、`LISTEN` 注册等。理解这一点，就能理解为什么“把连接数调大”不等于“吞吐一定会变好”，也能理解为什么连接池的事务模式必须谨慎对待会话状态。

应用的职责可以概括成三件事：

1. **把业务操作映射为事务**：哪些 SQL 必须原子地一起提交，哪些可以分开；
2. **管理连接和会话**：连接从哪里来、何时归还、异常后是否处于 aborted transaction；
3. **处理数据库返回的事实**：约束冲突、死锁、序列化失败、锁超时、连接断开，都是需要应用显式处理的错误。

图 22.1 的每条边都有代价：建立连接需要认证、分配进程和内存；解析/计划需要 CPU；执行可能等锁或等 I/O。应用开发中的大多数“数据库慢”，都可以归到这条链路中的某一段，而不是笼统的“数据库不行”。

### 22.1.2 会话状态与事务边界

数据库会话（session）和事务（transaction）不是一回事：

- **会话**是客户端与后端进程之间的连接，可以跨越多个事务；
- **事务**是一组 SQL 的原子边界，由 `BEGIN`/`COMMIT` 或自动提交控制；
- **语句**是单条 SQL，在自动提交模式下，每条语句默认就是一个独立事务。

在自动提交模式下，如果应用连续执行：

```text
UPDATE appdev.inventory SET qty = qty - 1 WHERE sku = 'BOOK-PG';
INSERT INTO appdev.order_items(order_id, sku, qty, unit_price)
VALUES (1, 'BOOK-PG', 1, 99.00);
```

这两条语句默认属于两个事务。第一条提交后，第二条失败，库存已经扣掉，业务数据却不完整。应用必须用显式事务把需要原子性的操作包起来：

```text
BEGIN;
UPDATE appdev.inventory SET qty = qty - 1 WHERE sku = 'BOOK-PG';
INSERT INTO appdev.order_items(order_id, sku, qty, unit_price)
VALUES (1, 'BOOK-PG', 1, 99.00);
COMMIT;
```

注意：事务边界不是越“大”越好。长事务会持有快照和锁，导致 autovacuum 无法回收旧版本（第 11 章已讨论 MVCC 和膨胀），还会在连接池里制造 `idle in transaction`。事务边界应当恰好包住“必须一起成功或一起失败”的最小业务单元。

### 22.1.3 三条关键原则

本章后续的实践都围绕三条原则展开：

1. **参数化，不拼接**：用户输入永远作为参数绑定，不直接拼进 SQL 文本；动态 SQL 中的标识符必须走白名单或 `%I` 格式化。
2. **事务边界显式化**：不要让自动提交替应用决定业务原子性；也不要把网络调用、文件 IO、长时间计算放进事务。
3. **错误分类处理**：不是所有数据库错误都能重试。约束冲突通常要翻译成业务错误，序列化失败和死锁才适合有上限的重试，超时和连接断开则要看业务幂等性。

---

## 22.2 参数化查询与预处理语句

### 22.2.1 准备本章示例环境

本章所有示例放在独立 schema `appdev` 中，避免污染 `shop`。下面的 setup 脚本会重建 `appdev`，创建库存、订单、订单明细、作业、事件、文档、重试演示、批量导入和迁移记录表，并插入初始数据。执行后本章后续示例都从同一个干净状态开始。

```sql
DROP SCHEMA IF EXISTS appdev CASCADE;
CREATE SCHEMA appdev;

CREATE TABLE appdev.inventory (
    sku    text PRIMARY KEY,
    qty    integer NOT NULL CHECK (qty >= 0),
    price  numeric(10, 2) NOT NULL CHECK (price >= 0)
);

INSERT INTO appdev.inventory (sku, qty, price) VALUES
    ('BOOK-PG',  10, 99.00),
    ('BOOK-SQL',  5, 79.00),
    ('BOOK-RUST', 3, 109.00);

CREATE TABLE appdev.orders (
    order_id        bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    customer_id     integer NOT NULL,
    status          text NOT NULL DEFAULT 'created',
    total           numeric(12, 2) NOT NULL DEFAULT 0,
    idempotency_key text NOT NULL UNIQUE,
    created_at      timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE appdev.order_items (
    order_id   bigint NOT NULL REFERENCES appdev.orders(order_id),
    sku        text NOT NULL REFERENCES appdev.inventory(sku),
    qty        integer NOT NULL CHECK (qty > 0),
    unit_price numeric(10, 2) NOT NULL,
    PRIMARY KEY (order_id, sku)
);

CREATE TABLE appdev.jobs (
    job_id     bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    status     text NOT NULL DEFAULT 'queued',
    payload    jsonb NOT NULL,
    created_at timestamptz NOT NULL DEFAULT now(),
    started_at timestamptz
);

INSERT INTO appdev.jobs (status, payload) VALUES
    ('queued', '{"task": "send_email", "user": 101}'),
    ('queued', '{"task": "generate_report", "user": 102}'),
    ('done',   '{"task": "cleanup", "user": 103}'),
    ('queued', '{"task": "export", "user": 104}'),
    ('queued', '{"task": "notify", "user": 105}');

CREATE TABLE appdev.events (
    event_id   bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    event_type text NOT NULL,
    payload    jsonb NOT NULL,
    created_at timestamptz NOT NULL DEFAULT now()
);

INSERT INTO appdev.events (event_type, payload)
SELECT
    (ARRAY['order_paid', 'order_created', 'refund', 'shipment'])[1 + g % 4],
    jsonb_build_object('seq', g, 'group', g % 100)
FROM generate_series(1, 50000) AS g;

ANALYZE appdev.events;

CREATE TABLE appdev.documents (
    doc_id  bigint PRIMARY KEY,
    title   text NOT NULL,
    content text NOT NULL,
    version integer NOT NULL DEFAULT 1
);

INSERT INTO appdev.documents (doc_id, title, content, version)
VALUES (1, '接口设计', 'v1', 1);

CREATE TABLE appdev.retry_demo (
    id       integer PRIMARY KEY,
    attempts integer NOT NULL DEFAULT 0,
    value    integer NOT NULL DEFAULT 0
);

INSERT INTO appdev.retry_demo (id, attempts, value) VALUES (1, 0, 0);
CREATE SEQUENCE appdev.flaky_seq START WITH 1;

CREATE TABLE appdev.shipments (
    shipment_id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    sku         text NOT NULL,
    qty         integer NOT NULL CHECK (qty > 0),
    note        text
);

CREATE TABLE appdev.schema_migrations (
    version    text PRIMARY KEY,
    applied_at timestamptz NOT NULL DEFAULT now()
);
```

示例输出（节选）：

```text
DROP SCHEMA
CREATE SCHEMA
CREATE TABLE
INSERT 0 3
CREATE TABLE
CREATE TABLE
CREATE TABLE
INSERT 0 5
CREATE TABLE
INSERT 0 50000
ANALYZE
CREATE TABLE
INSERT 0 1
CREATE TABLE
INSERT 0 1
CREATE SEQUENCE
CREATE TABLE
CREATE TABLE
```

> 生产环境不要直接照搬 `DROP SCHEMA ... CASCADE`。这里只是为了教学可复现。

### 22.2.2 为什么必须参数化

考虑下面这种写法（伪代码）：

```text
-- 危险：把用户输入拼进 SQL 文本（伪代码，切勿在应用中这样写）
query = "SELECT * FROM shop.books WHERE title = '" + userInput + "'";
```

如果用户输入是 `' OR 1=1 --`，SQL 文本就会变成：

```text
SELECT * FROM shop.books WHERE title = '' OR 1=1 --';
```

条件恒真，或者更糟，输入中带有 `; DROP TABLE ...`。字符串拼接还会带来另一个问题：每次输入不同，SQL 文本就不同，数据库无法复用计划，`pg_stat_statements` 里也会出现大量“长得差不多”的条目。

参数化查询把 SQL 文本和参数值分开传输。SQL 文本只包含占位符，例如 SQL 标准风格的位置参数在 PostgreSQL 协议中写作 `$1`、`$2`，用户输入作为独立参数绑定，不会被当作 SQL 语法解析。例如在应用驱动中（伪代码）：

```text
cursor.execute(
    "SELECT book_id, title, price FROM shop.books WHERE title ILIKE %s",
    ("%PostgreSQL%",)
)
```

不同驱动的占位符写法不同：libpq 使用 `$1`，psycopg 常用 `%s`，JDBC 用 `?`，但它们背后的机制都是“文本与参数分离”。这既是防 SQL 注入的根本手段，也是计划复用的基础。

> **注意**：参数化查询只能绑定“值”，不能绑定表名、列名、`ASC/DESC`、运算符等 SQL 结构。需要动态改变这些结构时，必须使用白名单和标识符引用，不能把结构当成普通参数。

### 22.2.3 `PREPARE`、`EXECUTE` 与 `DEALLOCATE`

SQL 层也可以显式准备语句：

```sql
PREPARE ch22_books_by_price(numeric) AS
SELECT book_id, title, price
FROM shop.books
WHERE price > $1
ORDER BY price DESC;
```

执行时传入参数：

```sql
EXECUTE ch22_books_by_price(100);
```

示例输出：

```text
 book_id |        title        |  price
---------+---------------------+---------
      10 | 深入理解操作系统     |  139.00
       2 | PostgreSQL 内核笔记  |  128.00
       5 | 机器学习方法与实践   |  118.00
       8 | Rust 系统编程        |  115.00
       4 | 从零构建推荐系统     |  109.00
      30 | 云原生架构           |  102.00
(6 rows)
```

再执行两次，模拟同一语句、不同参数：

```sql
EXECUTE ch22_books_by_price(120);
EXECUTE ch22_books_by_price(80);
```

查看服务器视角的预处理语句信息：

```sql
SELECT name, parameter_types, result_types, from_sql,
       generic_plans, custom_plans
FROM pg_prepared_statements
WHERE name = 'ch22_books_by_price';
```

示例输出：

```text
        name         | parameter_types |         result_types          | from_sql | generic_plans | custom_plans
---------------------+-----------------+-------------------------------+----------+---------------+--------------
 ch22_books_by_price | {numeric}       | {integer,"character varying",numeric} | t      |             0 |           3
```

几个容易混淆的细节：

- `from_sql = t` 表示是 SQL 层的 `PREPARE`；通过扩展查询协议（驱动 prepare）发起的语句，这里也能看到，但 `statement` 字段保存的是语句本身而不是 `PREPARE` 文本。
- `generic_plans` 与 `custom_plans` 统计的是执行时实际使用的通用计划/自定义计划次数，而不是“准备了多少次”。
- `parameter_types` 和 `result_types` 只在能推导出类型时显示；`SELECT *` 这类结果类型更复杂的情况可能显示为空，具体以你所用驱动/版本为准。

查看计划：

```sql
EXPLAIN (COSTS OFF)
EXECUTE ch22_books_by_price(100);
```

示例输出：

```text
                QUERY PLAN
------------------------------------------
 Sort
   Sort Key: price DESC
   ->  Seq Scan on books
         Filter: (price > '100'::numeric)
(4 rows)
```

`shop.books` 只有几十行，顺序扫描是合理的；这里重点是观察“计划长什么样”，而不是要求它必须走索引。

### 22.2.4 `plan_cache_mode`：通用计划与自定义计划

PostgreSQL 对预处理语句有两种计划选择：

- **custom plan**：每次执行都根据当前参数值重新规划，通常更精准，但规划开销更高；
- **generic plan**：不依赖具体参数值，只规划一次并复用，节省规划时间，但可能选到不适合当前参数的计划。

`plan_cache_mode` 的取值范围是 `auto`（默认）、`force_custom_plan`、`force_generic_plan`。默认的 `auto` 会在前几次执行比较估算成本，再决定是否切换到 generic plan。你可以在会话级别强制指定：

```sql
SET plan_cache_mode = force_generic_plan;
EXECUTE ch22_books_by_price(100);
SHOW plan_cache_mode;
RESET plan_cache_mode;
DEALLOCATE ch22_books_by_price;
```

示例输出（节选）：

```text
SET
EXECUTE 1
 plan_cache_mode
-----------------
 force_generic_plan
(1 row)
RESET
DEALLOCATE
```

> **实践建议**：不要为了“优化”随意把应用全局设成 `force_custom_plan` 或 `force_generic_plan`。先通过 `pg_stat_statements` 的 `plans`/`planning time`、`EXPLAIN` 和真实参数分布确认问题；通常让 PostgreSQL 的 `auto` 决定，只有数据分布极端倾斜、且已验证通用计划明显更差/更好时，才针对具体会话/语句调整。

### 22.2.5 数组参数与批量查询

“先查一批 id，再逐个查详情”是常见的 N+1 问题。PostgreSQL 支持数组参数，配合 `= ANY` 一次查出多个结果：

```sql
PREPARE ch22_books_by_ids(integer[]) AS
SELECT book_id, title, price
FROM shop.books
WHERE book_id = ANY($1)
ORDER BY book_id;

EXECUTE ch22_books_by_ids(ARRAY[1, 2, 3]);
```

示例输出：

```text
 book_id |        title        | price
---------+---------------------+-------
       1 | SQL 进阶之路         | 89.00
       2 | PostgreSQL 内核笔记  | 128.00
       3 | 数据库设计实战       | 79.00
```

批量写入也可以用 `unnest` 把一组数组展开成行，再 `INSERT ... SELECT`：

```sql
INSERT INTO appdev.shipments (sku, qty, note)
SELECT t.sku, t.qty, t.note
FROM unnest(
    ARRAY['BOOK-PG', 'BOOK-SQL'],
    ARRAY[2, 3],
    ARRAY['batch-1', 'batch-1']
) AS t(sku, qty, note);

SELECT shipment_id, sku, qty, note
FROM appdev.shipments
ORDER BY shipment_id;
```

示例输出：

```text
 shipment_id |   sku    | qty |  note
-------------+----------+-----+---------
           1 | BOOK-PG  |   2 | batch-1
           2 | BOOK-SQL |   3 | batch-1
```

这比在应用循环里发 N 条 `INSERT` 少很多网络往返，也减少了连接持有时间。批量大小要权衡：单条 SQL 过大、参数过多会增加解析/规划时间和内存占用；常见做法是每批几百到几千行，配合事务分批提交。

### 22.2.6 动态 SQL：`EXECUTE ... USING` 与白名单

有时必须动态构造 SQL，例如查询条件按用户选择动态拼接，或者封装一个通用的计数函数。原则是：

- **值**用 `$1` + `USING`，不要拼字符串；
- **表名、列名、方向**等结构用白名单或 `format('%I', identifier)`；
- 动态 SQL 仍要使用参数占位符，不要把参数用 `format('%L', value)` 拼进去当作首选；
- 在 `SECURITY DEFINER` 函数里尤其要锁定 `search_path`，并所有对象 schema 限定。

下面的两个函数演示安全参数化的静态 SQL 与动态 SQL 写法：

```sql
CREATE OR REPLACE FUNCTION appdev.find_books_safe(p_title_pattern text)
RETURNS TABLE(book_id integer, title varchar, price numeric)
LANGUAGE sql
AS $$
    SELECT book_id, title, price
    FROM shop.books
    WHERE title ILIKE p_title_pattern
      AND price > 0
    ORDER BY book_id;
$$;

SELECT * FROM appdev.find_books_safe('%PostgreSQL%');
SELECT count(*) AS injection_rows
FROM appdev.find_books_safe(''' OR 1=1 --');

CREATE OR REPLACE FUNCTION appdev.find_books_dynamic(p_min_price numeric)
RETURNS TABLE(book_id integer, title varchar, price numeric)
LANGUAGE plpgsql
AS $$
BEGIN
    RETURN QUERY EXECUTE
        'SELECT book_id, title, price
           FROM shop.books
          WHERE price >= $1
          ORDER BY book_id'
        USING p_min_price;
END;
$$;

SELECT * FROM appdev.find_books_dynamic(130);
```

示例输出（节选）：

```text
 book_id |        title        |  price
---------+---------------------+---------
       2 | PostgreSQL 内核笔记  |  128.00
(1 row)

 injection_rows
----------------
              0
(1 row)

 book_id |        title        |  price
---------+---------------------+---------
      10 | 深入理解操作系统     |  139.00
(1 row)
```

> 上面的恶意字符串被当作“标题模式”参数值，而不是 SQL 语法。由于没有任何书名包含这串字面量，返回 0 行；SQL 注入没有发生。

如果要动态表名，必须像下面这样校验：

```sql
CREATE OR REPLACE FUNCTION appdev.get_table_count(p_schema text, p_table text)
RETURNS bigint
LANGUAGE plpgsql
AS $$
DECLARE
    v_count bigint;
BEGIN
    IF p_schema NOT IN ('appdev', 'shop')
       OR p_table !~ '^[a-z_][a-z0-9_]*$' THEN
        RAISE EXCEPTION 'invalid identifier: %.%', p_schema, p_table
            USING ERRCODE = '22023';
    END IF;

    EXECUTE format('SELECT count(*) FROM %I.%I', p_schema, p_table)
    INTO v_count;
    RETURN v_count;
END;
$$;

SELECT appdev.get_table_count('appdev', 'jobs') AS jobs_count;
```

示例输出：

```text
 jobs_count
------------
          5
(1 row)
```

这里做了两层保护：schema 白名单 + 表名正则校验。`%I` 负责把标识符安全地加双引号，但它不能阻止“表名本身是语法上合法但业务上不允许的对象”；白名单/权限控制仍然必要。另请注意，`format('%s', ...)` 是原样插入，不能用来安全地拼接标识符或值。

### 22.2.7 应用驱动中的参数化与 `RETURNING`

在实际语言驱动中，参数化通常长这样（伪代码，具体 API 取决于驱动）：

```text
result = conn.execute(
    """
    INSERT INTO appdev.shipments (sku, qty, note)
    VALUES ($1, $2, $3)
    RETURNING shipment_id
    """,
    ("BOOK-PG", 1, "single")
).fetchone()
```

`RETURNING` 让应用在同一次往返中拿到数据库生成的主键、默认值或变更前后的值（`RETURNING OLD/NEW` 自 PG 18 起支持，见第 10 章），避免“插入后再查询”的第二次往返，也避免关联 `lastval()` 等不安全的做法。

> **不要在应用里用字符串拼接 `INSERT` 的值**：
>
> ```text
> -- 错误示例（伪代码）
> sql = "INSERT INTO appdev.shipments (sku, qty) VALUES ('" + sku + "', " + str(qty) + ")"
> ```
>
> 即使 `qty` 看起来是整数，用户输入也可能不是；如果是文本字段，还可能造成注入。始终使用参数占位符。

---

## 22.3 事务边界、幂等与并发

### 22.3.1 自动提交、显式事务与保存点

数据库客户端通常默认自动提交（autocommit）：不写 `BEGIN` 时，每条 SQL 执行完立即提交。显式事务用 `BEGIN` 开始，`COMMIT` 提交，`ROLLBACK` 回滚。

在事务中，错误会让事务进入 aborted 状态；后续语句会被拒绝，直到 `ROLLBACK` 或回滚到保存点：

```sql
BEGIN;
SAVEPOINT sp_demo;
UPDATE appdev.inventory SET qty = qty - 1 WHERE sku = 'BOOK-PG';
UPDATE appdev.inventory SET qty = qty - 1 WHERE sku = 'BOOK-SQL';
ROLLBACK TO SAVEPOINT sp_demo;
COMMIT;

SELECT sku, qty FROM appdev.inventory ORDER BY sku;
```

示例输出：

```text
      sku   | qty
------------+-----
 BOOK-PG    |  10
 BOOK-RUST  |   3
 BOOK-SQL   |   5
(3 rows)
```

保存点适合局部失败后可恢复的场景。在 PL/pgSQL 中，`BEGIN ... EXCEPTION ... END` 块会自动形成子事务，效果类似保存点；但子事务数量过多会带来性能开销，不能把异常块当作普通控制流滥用。

> 失败的 `UPDATE` 或约束错误不会提交，但**序列和 identity 的值不会回滚**。这就是为什么失败插入后主键可能“跳号”。应用不应把主键连续性当作业务约束。

### 22.3.2 隔离级别与并发异常

PostgreSQL 支持 `READ COMMITTED`、`REPEATABLE READ` 和 `SERIALIZABLE` 三种隔离级别。`READ COMMITTED` 是默认级别：每条语句看到的是语句开始时的快照；`REPEATABLE READ` 是一个事务内固定快照；`SERIALIZABLE` 在可串行化的基础上，可能以 `serialization_failure`（SQLSTATE `40001`）中止事务，要求应用重试。

常见的读—改—写竞态：

```text
-- 事务 A 读取 qty = 10
SELECT qty FROM appdev.inventory WHERE sku = 'BOOK-PG';

-- 事务 B 同时读取 qty = 10，并写回 9
UPDATE appdev.inventory SET qty = 9 WHERE sku = 'BOOK-PG';

-- 事务 A 也写回 9
UPDATE appdev.inventory SET qty = 9 WHERE sku = 'BOOK-PG';
```

结果是卖了两次，库存只减了一次。正确做法之一是原子更新：

```sql
BEGIN;
UPDATE appdev.inventory
SET qty = qty - 1
WHERE sku = 'BOOK-PG' AND qty >= 1
RETURNING qty;
ROLLBACK;
```

`UPDATE` 在行锁上串行化；第二个事务会等待第一个提交，然后重新检查 `WHERE` 条件（在 `READ COMMITTED` 下），因此不会把库存减成负数。另一种做法是 `SELECT ... FOR UPDATE` 显式锁行，再在事务内计算和更新。第 11 章已经详细讨论锁和 MVCC，这里的应用层结论是：**不要在应用内存里做“读—改—写”而不在数据库侧串行化或使用版本号**。

### 22.3.3 乐观锁：用版本号避免丢失更新

对于并发编辑同一文档、同一配置行的场景，可以使用版本号（optimistic locking）：

```sql
BEGIN;

UPDATE appdev.documents
SET content = 'v2', version = version + 1
WHERE doc_id = 1 AND version = 1
RETURNING doc_id, version;

-- 另一个用户基于旧版本提交：应更新 0 行
UPDATE appdev.documents
SET content = 'stale-write', version = version + 1
WHERE doc_id = 1 AND version = 1;

COMMIT;

UPDATE appdev.documents
SET content = 'v3', version = version + 1
WHERE doc_id = 1 AND version = 2
RETURNING doc_id, version;
```

示例输出：

```text
 doc_id | version
--------+---------
      1 |       2
(1 row)

UPDATE 0
UPDATE 1
 doc_id | version
--------+---------
      1 |       3
(1 row)
```

应用检查受影响行数：更新 0 行表示“期间被别人改过”，应提示冲突并让用户重新加载，而不是盲目覆盖。乐观锁适合冲突不频繁、冲突时可以由用户重试的场景；高冲突场景可能需要悲观锁或队列化。

### 22.3.4 设计幂等的写接口

网络超时后，客户端可能重发请求；支付回调可能重复到达；消息队列可能“至少一次”投递。写接口必须具备幂等性：同一个幂等键，多次调用得到相同的业务结果，不重复创建订单、不重复扣库存。

一个完整示例放在后面的 22.8 节，这里先看核心思路：

- 表中为业务幂等键建立唯一约束（如 `orders.idempotency_key UNIQUE`）；
- 在事务中先插入订单占位（或 `INSERT ... ON CONFLICT DO NOTHING`），遇到唯一冲突时查询并返回已有订单；
- 所有业务写的并发冲突通过行锁、唯一约束或版本号处理；
- 只有整个事务成功后提交，失败则整体回滚。

幂等键通常由客户端生成（如 UUID）并放在请求头/业务字段中，同一个逻辑请求重试时携带同一个键。注意：**数据库唯一约束是最后防线，不是可选的**；应用层的“先查再插”有并发窗口，必须让数据库约束兜底。

### 22.3.5 事务内的重试函数

只有**瞬态**错误适合重试：序列化失败 `40001`、死锁 `40P01`、部分连接错误。约束冲突 `23505`/`23514`、权限错误 `42501`、业务校验错误通常是确定性错误，重试不会成功，应该返回给调用方。

下面定义两个函数来演示“整个事务重试”的基本结构。`flaky_op` 第一次调用时模拟一次序列化失败；`retry_op` 捕获 `serialization_failure` 和 `deadlock_detected`，有限次数重试：

```sql
CREATE OR REPLACE FUNCTION appdev.flaky_op()
RETURNS integer
LANGUAGE plpgsql
AS $$
DECLARE
    v_n     bigint;
    v_value integer;
BEGIN
    v_n := nextval('appdev.flaky_seq');
    IF v_n = 1 THEN
        RAISE EXCEPTION 'simulated serialization failure'
            USING ERRCODE = '40001';
    END IF;

    UPDATE appdev.retry_demo
    SET attempts = attempts + 1,
        value = value + 1
    WHERE id = 1
    RETURNING value INTO v_value;

    RETURN v_value;
END;
$$;

CREATE OR REPLACE FUNCTION appdev.retry_op(p_max_attempts integer DEFAULT 3)
RETURNS integer
LANGUAGE plpgsql
AS $$
DECLARE
    v_attempt integer;
BEGIN
    FOR v_attempt IN 1..p_max_attempts LOOP
        BEGIN
            RETURN appdev.flaky_op();
        EXCEPTION
            WHEN serialization_failure OR deadlock_detected THEN
                IF v_attempt = p_max_attempts THEN
                    RAISE;
                END IF;
                PERFORM pg_sleep(0.01 * v_attempt);
        END;
    END LOOP;
    RETURN NULL;
END;
$$;

SELECT appdev.retry_op() AS first_retry_result;
SELECT appdev.retry_op() AS second_retry_result;

SELECT id, attempts, value FROM appdev.retry_demo;
```

示例输出：

```text
 first_retry_result
--------------------
                  1
(1 row)

 second_retry_result
---------------------
                   2
(1 row)

 id | attempts | value
----+----------+-------
  1 |        2 |     2
(1 row)
```

要点：

- 重试的是**整个事务**，不是某一条语句。在 PL/pgSQL 中，异常块形成子事务，回滚的是块内操作；在应用层，应该在 `ROLLBACK` 后重新开始一个新事务，连业务读取也要重做。
- 重试要有上限、退避和可观测性（记录 attempt、错误码、最终失败）。不要无限重试。
- 重试必须配合幂等性：如果事务中已经提交了外部副作用（发邮件、调支付），重试可能重复触发，必须用幂等键/outbox 等机制保护。
- 不要捕获 `WHEN OTHERS` 后盲目重试。`WHEN OTHERS` 容易把约束错误、权限错误、程序 bug 都吞掉；应明确列出可重试的 SQLSTATE。

### 22.3.6 超时与“别把连接拖死”

数据库里至少有五种常见超时，作用范围不同：

| 参数 | 作用 | 典型用途 |
| --- | --- | --- |
| `statement_timeout` | 单条语句执行超时 | 防止报表/接口跑飞；应用按接口设置 |
| `lock_timeout` | 等待锁的超时 | 迁移/DDL 避免无限排队 |
| `idle_in_transaction_session_timeout` | 事务 idle 超时 | 杀掉长事务、防止膨胀 |
| `idle_session_timeout` | 会话空闲超时 | 回收长期不用的连接（池化场景谨慎） |
| `transaction_timeout` | 整个事务超过时限 | 自 PG 17 起支持；兜底长事务 |

在事务内设置超时（例如为某个接口设置 500ms 语句超时）：

```sql
BEGIN;
SET LOCAL statement_timeout = '500ms';
SELECT current_setting('statement_timeout') AS in_tx_timeout;
COMMIT;

SELECT current_setting('statement_timeout') AS after_commit_timeout;
```

示例输出：

```text
 in_tx_timeout
---------------
 500ms
(1 row)

 after_commit_timeout
----------------------
 0
(1 row)
```

`SET LOCAL` 只在当前事务内生效，事务结束自动恢复，适合连接池复用场景。`slow` 查询被取消时，客户端会收到 `query_canceled`（SQLSTATE `57014`）。如果希望在数据库内部捕获并降级，可以这样写：

```sql
SET statement_timeout = '500ms';

DO $$
BEGIN
    PERFORM pg_sleep(1);
EXCEPTION
    WHEN query_canceled THEN
        RAISE NOTICE 'caught query_canceled: statement_timeout works';
END;
$$;

RESET statement_timeout;
SHOW statement_timeout;
```

示例输出：

```text
SET
NOTICE:  caught query_canceled: statement_timeout works
DO
RESET
 statement_timeout
-------------------
 0
(1 row)
```

如果不捕获，客户端看到的就是：

```text
ERROR:  canceling statement due to statement timeout
```

需要区分的几个细节：

- `statement_timeout` 在 PostgreSQL 19 的简单查询协议下会对每条查询单独计时；扩展查询协议下从解析/绑定/执行消息到达开始计时。不要依赖它精确限制“网络等待”或“应用处理”的时间。
- 官方文档不建议在 `postgresql.conf` 中全局设置 `statement_timeout`，因为会影响所有会话；推荐在角色、数据库或应用连接建立时设置。`ALTER ROLE app_user SET statement_timeout = '5s';` 这类角色级设置是常见做法。
- `statement_timeout` 到期会取消语句并回滚当前事务；连接仍然可用。`idle_in_transaction_session_timeout` 到期会终止会话。
- `idle_session_timeout` 不适合在事务池化中间件后面随意使用，因为客户端可能只是“暂时没有借到连接”，而不是真的不再使用会话。

### 22.3.7 Advisory Lock：跨会话的业务锁

PostgreSQL 提供会话级和事务级的 advisory lock，用于不依赖某张表行锁的业务互斥。它们不能代替数据库约束，但在“同一时间只允许一个任务执行”“限制某个租户的并发迁移”等场景很有用。

```sql
SELECT pg_try_advisory_lock(42) AS session_lock_acquired;
SELECT pg_advisory_unlock(42) AS session_lock_released;

BEGIN;
SELECT pg_try_advisory_xact_lock(43) AS xact_lock_inside;
COMMIT;
SELECT pg_try_advisory_xact_lock(43) AS xact_lock_after_commit;
```

示例输出：

```text
 session_lock_acquired
-----------------------
 t
(1 row)

 session_lock_released
-----------------------
 t
(1 row)

 xact_lock_inside
------------------
 t
(1 row)
 xact_lock_after_commit
------------------------
 t
(1 row)
```

会话级锁在连接关闭或显式解锁前一直有效；事务级锁在事务结束自动释放。**连接池场景优先使用事务级锁**，因为会话级锁可能被归还到池里但未释放，导致后续请求意外拿不到锁。advisory lock 的键可以是单个 64 位整数，也可以是两个 32 位整数；业务上应统一命名/分配规则，避免不同模块键冲突。

---

## 22.4 连接管理与连接池

### 22.4.1 连接不是免费的

PostgreSQL 的每条客户端连接对应一个后端进程。连接建立需要 TCP/TLS/Unix socket 握手、认证、分配进程和内存；后端进程需要 `shared_buffers` 之外的私有内存、栈、缓存等。连接数升高时：

- 上下文切换、内存占用上升；
- 锁竞争、缓冲区竞争可能加剧；
- `max_connections` 是硬上限，耗尽后新连接直接失败（`53300 too_many_connections`）；
- 每个连接都可能持有事务和锁，连接泄漏会拖垮实例。

查看当前设置和连接状态：

```sql
SHOW max_connections;

SELECT state, count(*)
FROM pg_stat_activity
WHERE backend_type = 'client backend'
GROUP BY state
ORDER BY state;
```

示例输出：

```text
 max_connections
-----------------
 100
(1 row)
```

`pg_stat_activity` 的 `state` 常见值包括 `active`、`idle`、`idle in transaction`、`idle in transaction (aborted)`、`fastpath function call` 等；`backend_type = 'client backend'` 用来排除 autovacuum、checkpointer、logical replication 等后台进程。

一条值得长期监控的查询：找出 idle in transaction 的连接：

```sql
SELECT pid, usename, application_name, state,
       now() - xact_start AS xact_age,
       now() - state_change AS state_age,
       left(query, 80) AS last_query
FROM pg_stat_activity
WHERE state = 'idle in transaction'
ORDER BY xact_start;
```

如果没有结果输出，说明当前没有 idle in transaction 会话；这本身就是健康状态。生产上应把它作为告警指标：长时间 `idle in transaction` + 持有锁，会让其他会话排队并阻塞 vacuum。

### 22.4.2 连接池模式

常见连接池（PgBouncer、驱动内置池、云托管池）至少在语义上要区分三种模式：

| 模式 | 归还时机 | 能保留的会话状态 | 风险 |
| --- | --- | --- | --- |
| session | 客户端断开/归还连接 | 完整会话状态 | 池化效果有限；会话泄漏会占满连接 |
| transaction | 事务结束（COMMIT/ROLLBACK） | 仅事务内状态 | 事务外的会话状态不可依赖；部分特性需适配 |
| statement | 单条语句结束 | 几乎没有 | 多语句事务不可用；很多协议特性受限 |

**session pooling** 最接近普通连接，兼容性最好，但一个客户端独占一个后端连接直到归还；适合连接数不多、会话状态多的应用。**transaction pooling** 在事务结束后把后端连接还给池，能大幅降低后端连接需求，是 Web/微服务最常用的模式；代价是应用不能依赖跨事务的会话状态。**statement pooling** 粒度最细，但不支持跨语句事务，通常只适合特定场景，使用前务必确认驱动/中间件文档。

PgBouncer 的配置示例（`/etc/pgbouncer/pgbouncer.ini`，仅示意）：

```ini
[databases]
pgbook = host=127.0.0.1 port=5433 dbname=pgbook

[pgbouncer]
listen_addr = 127.0.0.1
listen_port = 6432
auth_type = scram-sha-256
auth_file = /etc/pgbouncer/userlist.txt
pool_mode = transaction
max_client_conn = 500
default_pool_size = 20
min_pool_size = 5
reserve_pool_size = 5
server_reset_query = DISCARD ALL
```

> 配置项默认值和可用性随 PgBouncer 版本变化。较新的 PgBouncer（1.21+）支持事务池化下的 prepared statements 跟踪；1.24 起 `max_prepared_statements` 默认为 200；旧版本或关闭该选项时，prepared statement 在事务池化下可能不能复用，需查对应版本文档。`auth_type`、TLS、`userlist.txt` 等安全配置也应与第 19 章对齐。

### 22.4.3 会话状态与 `DISCARD ALL`

事务池化下，一个客户端的事务结束后，它的后端连接可能被下一个客户端使用。因此，任何“带出事务”的状态都不应依赖：会话级 GUC、临时表、会话级 advisory lock、`LISTEN`、游标、未关闭的 prepared statement 等。对于会话池化，连接归还前通常执行重置；PostgreSQL 提供 `DISCARD ALL`，它会清理：

- 关闭游标（`CLOSE ALL`）；
- 重置会话授权（`SET SESSION AUTHORIZATION DEFAULT`）；
- 重置所有 GUC（`RESET ALL`）；
- 释放所有 prepared statements（`DEALLOCATE ALL`）；
- 取消所有 `LISTEN`；
- 释放所有会话级 advisory lock；
- 丢弃缓存的计划、临时表和序列状态。

`DISCARD ALL` 不能在事务块内执行。下面在一个会话里设置状态、准备语句，再执行 `DISCARD ALL`，观察状态被清理：

```sql
PREPARE ch22_discard_demo AS SELECT 1;
SET application_name = 'ch22_demo';
SET app.current_user_id = '42';

DISCARD ALL;

SELECT current_setting('application_name') AS app_name,
       current_setting('app.current_user_id', true) AS uid,
       count(*) AS prepared_left
FROM pg_prepared_statements;
```

示例输出：

```text
 app_name | uid | prepared_left
----------+-----+---------------
 psql     |     |             0
(1 row)
```

注意：`application_name` 被 `RESET ALL` 重置回连接启动时的默认值（这里是 `psql`）；`current_setting('app.current_user_id', true)` 返回**空字符串**而不是 `NULL`，因为自定义 GUC 被重置后仍然存在但值为空。应用读取时应使用 `nullif(current_setting('app.user_id', true), '')`，再决定是否报错。

另外，`DISCARD ALL` 不能执行 `SET LOCAL` 的“事务级清理”的替代；如果你在事务池化模式下使用事务级设置，应在事务内使用 `SET LOCAL`，让事务结束自动恢复。

### 22.4.4 应用侧的连接生命周期

无论是否使用 PgBouncer，应用侧都应该遵循几条规则：

1. **连接尽量晚获取、尽早归还**：不要在事务中做 HTTP 调用、文件上传、LLM 推理等长耗时操作；如果必须，先提交事务，再进行外部调用。
2. **显式设置超时**：连接建立超时、语句超时、锁等待超时都要有，不能让请求无限等待。连接池层面也要配置获取连接超时、健康检查、最大生命周期。
3. **异常后清理事务状态**：捕获数据库异常后，确保执行 `ROLLBACK`（或丢弃连接），不要把 aborted transaction 的连接还回池里。
4. **限制 `idle in transaction`**：通过应用代码避免“开了事务去调外部接口”，并用 `idle_in_transaction_session_timeout` 兜底。
5. **不要用 `max_connections` 当吞吐旋钮**：先测量连接占用和等待，调整池大小和查询效率；盲目增加连接会让内存和竞争更糟。

一个典型的事务边界错误：

```text
-- 错误示例（伪代码）：事务中调用外部服务
BEGIN;
UPDATE appdev.inventory SET qty = qty - 1 WHERE sku = 'BOOK-PG';
payment = call_payment_gateway(...)  -- 可能耗时数秒
INSERT INTO appdev.order_items (...);
COMMIT;
```

应该改成：

```text
-- 正确方向（伪代码）：缩短事务，外部调用前后拆分或使用 outbox/补偿
-- 1. 先在短事务中预占库存/创建订单，状态为 pending
-- 2. 调用支付网关
-- 3. 再用短事务确认或回滚库存
```

或者使用 outbox 表：业务事务内只写本地表（订单 + outbox 消息），由后台 worker 可靠地投递到外部系统。这样数据库事务短，外部调用可重试，系统最终一致。

### 22.4.5 连接池容量怎么估

一个粗略但实用的估算方法是：

```text
需要的后端连接数 ≈ (每秒请求数 × 平均事务持有连接时间) / 目标连接利用率
```

例如每秒 200 个请求、平均事务持有连接 20ms，则并发连接需求约 `200 × 0.02 = 4`；再考虑峰值、慢查询、后台任务、管理连接，池大小通常不需要几百，几十条往往足够。实际值必须通过压测和监控（`pg_stat_activity`、`pg_stat_database.numbackends`、连接等待时间）验证。

还要记住 `max_connections` 是集群级硬上限，`superuser_reserved_connections` 会为超级用户保留少量连接；连接池的 `max_client_conn` 可以大于后端连接数，但应用的获取连接超时和重试要配置合理，否则请求会在池里排队直到超时。


---

## 22.5 Schema 迁移与零停机 DDL

### 22.5.1 迁移的难点不是“执行一条 DDL”

对开发者来说，迁移看起来就是“改一下表结构，然后跑一次脚本”。生产环境里，DDL 的风险通常来自三点：

1. **锁队列**：DDL 需要获取 `ACCESS EXCLUSIVE` 等强锁。如果它前面有一个长查询/长事务持有锁，DDL 会排队；更重要的是，后面的新查询也会排在 DDL 后面，形成“锁队列堵塞”，即使 DDL 本身很快。
2. **重写与扫描**：某些 `ALTER TABLE` 会重写整张表或扫描全表，大表上可能持续很久。
3. **应用兼容性**：DDL 先执行、应用后发布，会出现一段“旧代码看不到新列/新代码依赖旧列不存在”的窗口。

因此，生产迁移的核心策略是 **扩展—收缩（expand-contract）**：先做向后兼容的扩展，让新旧代码都能工作；再回填、切换读路径；最后才删除旧结构。

```mermaid
flowchart LR
    Old["旧版本应用"] --> Expand["1. 扩展<br/>加列 / 加索引 / 加 NOT VALID 约束"]
    Expand --> Dual["2. 双写与回填<br/>新旧字段兼容"]
    Dual --> Switch["3. 切换<br/>应用改为读新列"]
    Switch --> Contract["4. 收缩<br/>删除旧列 / 旧索引"]
```

迁移还应做到：

- **可重复执行**：迁移脚本用 `IF NOT EXISTS`、`ON CONFLICT` 或迁移记录表避免重复执行；
- **可验证**：每一步有检查 SQL，能确认约束已生效、索引有效、版本已记录；
- **有锁超时**：DDL 会话设置 `lock_timeout`，拿不到锁就快速失败、稍后重试，而不是把整个系统堵住；
- **可回滚/可停止**：迁移前的备份、迁移中的观察点、失败后的补偿方案都要提前准备；
- **应用与数据库版本化协同**：迁移不是“在数据库里改完就算”，而是发布流程的一部分。

### 22.5.2 迁移记录表与迁移锁

用一个迁移记录表记录已经执行过的版本：

```sql
INSERT INTO appdev.schema_migrations (version)
VALUES ('2026_01_initial');

SELECT version, applied_at IS NOT NULL AS applied
FROM appdev.schema_migrations
ORDER BY version;
```

示例输出：

```text
      version      | applied
-------------------+---------
 2026_01_initial   | t
(1 row)
```

多个实例同时启动时，可能同时尝试执行迁移。可以用事务级 advisory lock 保证“同一时间只有一个迁移者”：

```sql
BEGIN;
SELECT pg_advisory_xact_lock(hashtext('appdev_migrations'));
INSERT INTO appdev.schema_migrations (version)
VALUES ('2026_02_add_priority')
ON CONFLICT (version) DO NOTHING;
COMMIT;
```

> 迁移工具（Flyway、Liquibase、Alembic、Django migrations、Prisma 等）通常已经提供迁移表和锁，这里演示的是原理。自研脚本至少要保证“迁移记录写入”和“DDL 执行”在可控的顺序与锁下完成；对 `CREATE INDEX CONCURRENTLY` 这类不能在事务里执行的语句，工具通常需要“非事务迁移”配置。

### 22.5.3 加列与约束：先 `NOT VALID`，再 `VALIDATE`

给大表加列时，PostgreSQL 11+ 对非易失默认值支持“快速默认值”，通常只修改元数据而不重写表；但实际行为受默认值表达式、约束、版本影响，生产前应在同等规模副本上验证。下面的 `priority` 列有非空默认值，适合作为扩展步骤：

```sql
SET lock_timeout = '2s';

ALTER TABLE appdev.jobs
    ADD COLUMN priority text NOT NULL DEFAULT 'normal';

ALTER TABLE appdev.jobs
    ADD CONSTRAINT jobs_priority_check
    CHECK (priority IN ('low', 'normal', 'high')) NOT VALID;

ALTER TABLE appdev.jobs
    VALIDATE CONSTRAINT jobs_priority_check;

RESET lock_timeout;

SELECT column_name, is_nullable, column_default
FROM information_schema.columns
WHERE table_schema = 'appdev'
  AND table_name = 'jobs'
  AND column_name = 'priority';

SELECT conname, convalidated
FROM pg_constraint
WHERE conname = 'jobs_priority_check';
```

示例输出：

```text
 column_name | is_nullable | column_default
-------------+-------------+----------------
 priority    | NO          | 'normal'::text
(1 row)

         conname         | convalidated
-------------------------+--------------
 jobs_priority_check     | t
(1 row)
```

要点：

- `NOT VALID` 约束对**新写入**立即生效，但不会扫描历史行；对已有历史数据是否满足约束，需要后续 `VALIDATE CONSTRAINT` 检查。
- `VALIDATE CONSTRAINT` 需要的锁比 `ADD CONSTRAINT` 轻（`SHARE UPDATE EXCLUSIVE`），不会阻塞正常的读写；但如果历史数据有不满足约束的行，验证会失败，需要先清洗数据。
- `SET lock_timeout` 让 DDL 在等锁超过 2 秒时失败而不是无限排队；实际值应根据业务窗口设置。`SET` 是会话级的，之后要 `RESET` 或在会话结束自动恢复。
- 如果是外键约束，验证时还可能需要对被引用表加锁；大表迁移要分别评估两侧的锁。

### 22.5.4 `CREATE INDEX CONCURRENTLY`

普通 `CREATE INDEX` 会阻塞写入；`CREATE INDEX CONCURRENTLY` 允许构建期间继续写入，适合在线加索引，但代价是：

- **不能在事务块中执行**；很多迁移工具默认把迁移包在事务里，需要使用非事务迁移；
- 需要扫描表两次、等待旧事务结束，耗时可能更长；
- 如果中途失败，可能留下一个 `INVALID` 索引；需要检查并删除/重建；
- 对唯一索引、表达式索引等也有额外限制，使用前以官方文档为准。

```sql
CREATE INDEX CONCURRENTLY IF NOT EXISTS events_event_type_idx
ON appdev.events (event_type);

SELECT indexrelid::regclass AS index_name, indisvalid
FROM pg_index
WHERE indrelid = 'appdev.events'::regclass
ORDER BY index_name;
```

示例输出：

```text
          index_name          | indisvalid
------------------------------+------------
 appdev.events_pkey           | t
 appdev.events_event_type_idx | t
(2 rows)
```

如果索引创建失败，`indisvalid` 会是 `f`，应用不会使用它；此时应 `DROP INDEX CONCURRENTLY` 后重建，或根据情况修复。构建大索引还会消耗 I/O、CPU 和 `maintenance_work_mem`，应避开高峰并监控。

### 22.5.5 用有效 CHECK 辅助 `SET NOT NULL`

新增一个 `NOT NULL` 约束在大表上可能需要扫描全表。一个常见技巧是：

1. 先加一个 `CHECK (col IS NOT NULL) NOT VALID`；
2. `VALIDATE CONSTRAINT` 验证历史数据；
3. 再 `ALTER COLUMN ... SET NOT NULL`。

PostgreSQL 在存在有效 `CHECK` 约束证明列不含 NULL 时，可以跳过全表扫描来完成 `SET NOT NULL`（具体行为随版本演进，请以官方文档为准）。下面用一个新表演示完整过程：

```sql
CREATE TABLE appdev.migration_demo (
    id   integer PRIMARY KEY,
    code text
);

INSERT INTO appdev.migration_demo (id, code) VALUES (1, 'A'), (2, 'B');

ALTER TABLE appdev.migration_demo
    ADD CONSTRAINT migration_demo_code_not_null
    CHECK (code IS NOT NULL) NOT VALID;

ALTER TABLE appdev.migration_demo
    VALIDATE CONSTRAINT migration_demo_code_not_null;

ALTER TABLE appdev.migration_demo
    ALTER COLUMN code SET NOT NULL;

SELECT column_name, is_nullable
FROM information_schema.columns
WHERE table_schema = 'appdev'
  AND table_name = 'migration_demo'
  AND column_name = 'code';
```

示例输出：

```text
 column_name | is_nullable
-------------+-------------
 code        | NO
(1 row)
```

迁移完成后记录版本：

```sql
INSERT INTO appdev.schema_migrations (version)
VALUES ('2026_03_migration_demo')
ON CONFLICT (version) DO NOTHING;

SELECT version FROM appdev.schema_migrations ORDER BY version;
```

示例输出：

```text
        version
----------------------------
 2026_01_initial
 2026_02_add_priority
 2026_03_migration_demo
(3 rows)
```

### 22.5.6 回填数据：分批、可重入、可观测

给大表回填新列时，不要用一条 `UPDATE` 更新几百万行：那会产生巨大 WAL、持有大量行锁、阻塞 vacuum，并让事务长时间打开。推荐按主键/时间分片，每批 1000～10000 行，单独提交，并记录进度。下面伪代码演示思路（不是本章 setup 中的对象，不要直接执行）：

```text
-- 回填伪代码：分批提交，每批记录最大主键
UPDATE appdev.jobs
SET priority = 'normal'
WHERE job_id IN (
    SELECT job_id
    FROM appdev.jobs
    WHERE priority IS NULL
    ORDER BY job_id
    LIMIT 1000
);
-- 应用循环执行，直到受影响行数为 0；每批提交一次
```

实际生产中可以加进度表、限速、失败重试和监控。回填完成、验证无 NULL 后，再考虑加 `NOT NULL` 或删除旧字段（收缩阶段）。注意：**回填期间的并发写入**可能继续产生 NULL 或旧值，必须配合双写、触发器或应用层兼容策略。

### 22.5.7 迁移工具与实践清单

- **迁移前**：备份/快照、在副本上演练、估算锁和时间、设置 `lock_timeout`/`statement_timeout`、准备回滚方案。
- **迁移中**：监控 `pg_stat_activity` 的 `wait_event_type`/`wait_event`、`pg_locks`、`pg_stat_progress_create_index`（如果使用 `CREATE INDEX CONCURRENTLY`）；观察复制延迟、磁盘和 WAL。
- **迁移后**：检查约束 `convalidated`、索引 `indisvalid`、迁移记录、应用读写和性能；清理无效索引/旧结构。
- **工具选择**：Flyway/Liquibase/Alembic/Django/Prisma 等都能管理版本和迁移历史，但请确认它们对“非事务 DDL”“并发索引”“多实例迁移锁”的支持方式；不要假设工具会自动帮你处理锁超时。

---

## 22.6 数据访问模式

### 22.6.1 减少往返：一次查询拿回关联数据

应用层常见的 N+1 查询是：先查 20 篇帖子，再循环查每篇帖子：先查 20 篇帖子，再循环查每篇的评论。每次往返都有网络、解析、计划和事务开销；批量查询或聚合一次返回可以显著降低延迟。例如按分类聚合书名：

```sql
SELECT category_id,
       jsonb_agg(jsonb_build_object('book_id', book_id, 'title', title)
                 ORDER BY price DESC) AS top_books
FROM shop.books
WHERE category_id = 4
GROUP BY category_id;
```

示例输出：

```text
 category_id |                                     top_books
-------------+---------------------------------------------------------------------------------------
           4 | [{"title": "海边的十四行", "book_id": 28}, {"title": "春夜短诗", "book_id": 27}]
(1 row)
```

注意这里的结果顺序由 `ORDER BY price DESC` 决定，`jsonb_agg` 的顺序在 PostgreSQL 中是确定的；但对象内部键的顺序由 `jsonb` 实现决定，不要依赖 JSON 键的排列顺序做业务逻辑。

### 22.6.2 批量写入、COPY 与冲突处理

少量批量写入可以用 `unnest` 或 `VALUES` + 参数化；导入大量数据时应优先使用 `COPY`。`\copy` 是 psql 元命令，在客户端读取文件并发送 `COPY` 协议，适合开发者本机或容器内导入：

```bash
cat > /tmp/ch22_shipments.csv <<'CSV'
sku,qty,note
BOOK-PG,1,copy-1
BOOK-SQL,2,copy-2
CSV

PGPASSWORD=778899 psql -X -h 127.0.0.1 -p 5433 -U root -d pgbook <<'SQL'
\copy appdev.shipments (sku, qty, note) FROM '/tmp/ch22_shipments.csv' CSV HEADER
SELECT count(*) AS shipments_after_copy FROM appdev.shipments;
SQL
```

示例输出：

```text
COPY 2
 shipments_after_copy
----------------------
                    4
(1 row)
```

`COPY` 不能执行任意 SQL 表达式，字段类型/顺序/空值/CSV 引号需要匹配；导入前后要检查约束、触发器和权限。大数据导入通常配合 `COPY ... FROM STDIN`、临时表 + 校验 + `INSERT ... SELECT`，以及失败后的清理策略。

批量 upsert 使用 `ON CONFLICT`。例如对文档表按主键插入或更新：

```sql
INSERT INTO appdev.documents (doc_id, title, content)
VALUES (99, '缓存设计', 'draft')
ON CONFLICT (doc_id) DO UPDATE
SET content = EXCLUDED.content,
    version = appdev.documents.version + 1
RETURNING doc_id, title, content, version;

INSERT INTO appdev.documents (doc_id, title, content)
VALUES (99, '缓存设计', 'updated')
ON CONFLICT (doc_id) DO UPDATE
SET content = EXCLUDED.content,
    version = appdev.documents.version + 1
RETURNING doc_id, title, content, version;
```

示例输出：

```text
 doc_id |   title  | content | version
--------+----------+---------+---------
     99 | 缓存设计 | draft   |       1
(1 row)

 doc_id |   title  | content | version
--------+----------+---------+---------
     99 | 缓存设计 | updated |       2
(1 row)
```

使用 upsert 时注意：

- `ON CONFLICT` 的目标列必须有唯一索引/约束，或使用表达式匹配；
- 一条 `INSERT` 中如果重复键出现两次，`ON CONFLICT DO UPDATE` 会报错（“cannot affect row a second time”），应在写入前按业务键去重；
- `RETURNING` 返回的是最终写入/更新的行，应用应检查返回结果与期望是否一致；
- 如果 upsert 同时要更新计数器（如库存、库存扣减），表达式要基于当前行或 `EXCLUDED`，并考虑并发；必要时使用 `FOR UPDATE` 或原子 `UPDATE`；
- 大批量 upsert 的性能和锁竞争需要压测；必要时改为 `INSERT ... SELECT` + 临时表或分批提交。

### 22.6.3 键集分页（keyset pagination）

`LIMIT/OFFSET` 分页在深页时性能差：数据库需要扫描并丢弃前面所有行。键集分页用“上一页最后一行”作为游标，利用索引直接定位下一页：

```sql
CREATE INDEX CONCURRENTLY IF NOT EXISTS events_type_created_idx
ON appdev.events (event_type, created_at DESC, event_id DESC);
```

查询第一页：

```sql
EXPLAIN (ANALYZE, BUFFERS)
SELECT event_id, event_type, created_at
FROM appdev.events
WHERE event_type = 'order_paid'
  AND (created_at, event_id) < (now(), 9223372036854775807)
ORDER BY created_at DESC, event_id DESC
LIMIT 5;
```

示例输出（节选，实际耗时随环境变化）：

```text
 Limit  (cost=0.42..0.64 rows=5 width=29) (actual time=0.026..0.026 rows=5.00 loops=1)
   Buffers: shared hit=4
   ->  Index Only Scan using events_type_created_idx on events
         Index Cond: ((event_type = 'order_paid'::text)
                      AND (ROW(created_at, event_id) < ROW(now(), '9223372036854775807'::bigint)))
         Heap Fetches: 0
```

示例结果：

```text
 event_id | event_type |          created_at
----------+------------+-------------------------------
    50000 | order_paid | 2026-12-18 11:53:13.550848+08
    49996 | order_paid | 2026-12-18 11:53:13.550848+08
    49992 | order_paid | 2026-12-18 11:53:13.550848+08
    49988 | order_paid | 2026-12-18 11:53:13.550848+08
    49984 | order_paid | 2026-12-18 11:53:13.550848+08
(5 rows)
```

下一页的 SQL 在应用中使用上一页最后一行的 `created_at` 和 `event_id` 作为参数：

```text
-- 伪代码：下一页（$1 = 上一页最后一行 created_at，$2 = event_id）
SELECT event_id, event_type, created_at
FROM appdev.events
WHERE event_type = 'order_paid'
  AND (created_at, event_id) < ($1, $2)
ORDER BY created_at DESC, event_id DESC
LIMIT 5;
```

要点：

- `ORDER BY` 必须与索引列顺序/方向匹配，并包含唯一的 tie-breaker（如 `event_id`），否则边界行可能重复或遗漏；
- 游标类型必须在数据库和驱动层一致，时间戳精度、时区、NULL 处理都要明确；
- 键集分页不支持随机跳页（如直接跳到第 1000 页），但适合“加载更多”“无限滚动”“后台批处理”；
- 如果过滤条件复杂或排序不固定，需要重新设计索引或使用其他分页方案。

### 22.6.4 连接生命周期内的数据访问清单

- 读多写少的接口尽量使用短事务；只读查询不显式开事务时，自动提交也可，但如果需要多条查询一致快照，使用 `REPEATABLE READ`/`SERIALIZABLE` 事务或单条 SQL。
- 不要把“查询结果集”长时间留在应用内存；大结果集用游标/服务端游标，或按主键分批取。
- 应用连接关闭或归还池前，回滚未提交事务、释放游标、避免遗留 `SET` 状态；事务池化下依赖 `SET LOCAL` 和 `DISCARD ALL` 的边界。
- 对批量操作设置批大小、超时和重试；对失败批次记录主键范围，确保可重入。
- 所有用户输入参数化；所有动态标识符走白名单；所有数据库错误映射为可处理的业务错误。

---

## 22.7 测试、可观测性与故障处理

### 22.7.1 用事务隔离测试数据

数据库测试常见问题是“测试之间互相污染”。一个简单有效的方式是把每个测试放在事务里，执行后 `ROLLBACK`：

```sql
BEGIN READ ONLY;
SELECT count(*) AS jobs_read_only FROM appdev.jobs;
ROLLBACK;

BEGIN;
INSERT INTO appdev.jobs (payload) VALUES ('{"task": "test"}'::jsonb);
SELECT count(*) AS jobs_inside_test FROM appdev.jobs;
ROLLBACK;

SELECT count(*) AS jobs_after_rollback FROM appdev.jobs;
```

示例输出：

```text
 jobs_read_only
----------------
              5
(1 row)

 jobs_inside_test
------------------
                6
(1 row)

 jobs_after_rollback
---------------------
                   5
(1 row)
```

更完整的测试体系通常包含：

- **单元/集成测试**：用独立 schema 或临时数据库（每次 CI 从模板库创建），测试迁移后的真实结构；
- **迁移回归测试**：从空库执行全部迁移，再从旧版本升级到新版本，确认数据、约束和索引有效；
- **契约/集成测试**：验证 SQL 返回类型、列名、排序、事务行为；不要只测“SQL 没报错”；
- **性能回归**：对核心查询采集 `EXPLAIN (ANALYZE, BUFFERS)` 或 `pg_stat_statements`，比较计划变化和耗时；
- **故障注入**：模拟唯一冲突、死锁、序列化失败、超时、连接断开，验证重试和幂等逻辑。

注意：在测试中 `ROLLBACK` 不能撤销序列/identity 消耗、文件系统副作用、外部 API 调用；测试应避免依赖这些不可回滚副作用。`BEGIN READ ONLY` 适合只读断言，防止测试意外写入。

### 22.7.2 计划回归：看 `EXPLAIN` 不只看结果

同一条 SQL 在数据量、统计信息、索引变化后可能换计划。关键接口上线前后应对比执行计划：

```sql
EXPLAIN (ANALYZE, BUFFERS)
SELECT book_id, title
FROM shop.books
WHERE price > 100
ORDER BY price DESC
LIMIT 3;
```

示例输出（节选）：

```text
 Limit  (cost=... rows=3 width=...)
   ->  Sort
         Sort Key: price DESC
         ->  Seq Scan on books
               Filter: (price > '100'::numeric)
```

在这里 `shop.books` 很小，顺序扫描合理；不要机械地认为“Seq Scan 就是坏计划”。判断标准是：行数估算是否接近实际、缓冲区命中/读取是否异常、是否有意外落盘、是否在循环里重复执行了昂贵子查询。`EXPLAIN (FORMAT JSON)` 可把计划交给程序做回归比较；`pg_stat_statements` 可看累计耗时和调用次数；`auto_explain` 可记录慢查询的实际计划，但这些扩展需要安装并在服务器加载，生产启用前要评估开销。

### 22.7.3 观察活动会话与后台作业

数据库内部能看到当前会话在做什么。先启动一个后台会话（在另一个终端或后台运行）：

```bash
PGPASSWORD=778899 psql -X -h 127.0.0.1 -p 5433 -U root -d pgbook \
  -c "SET application_name='ch22_worker'; SELECT pg_sleep(4);" &
sleep 1

PGPASSWORD=778899 psql -X -h 127.0.0.1 -p 5433 -U root -d pgbook -c "
SELECT pid, usename, application_name, state,
       wait_event_type, wait_event,
       round(extract(epoch FROM now() - xact_start)::numeric, 2) AS xact_age_s,
       left(query, 40) AS query
FROM pg_stat_activity
WHERE application_name = 'ch22_worker';"

wait
```

示例输出（pid 和时间会变化）：

```text
 pid  | usename | application_name | state  | wait_event_type | wait_event | xact_age_s |         query
------+---------+------------------+--------+-----------------+------------+------------+-----------------------
 71786 | root    | ch22_worker      | active | Timeout         | PgSleep    |       2.73 | SET application_name='...
(1 row)
```

监控活动会话时，重点看：

- `state`：`active` 在跑，`idle` 空闲，`idle in transaction` 是危险信号；
- `wait_event_type`/`wait_event`：`Lock` 表示等锁，`IO` 表示等 I/O，`Timeout` 可能是 `pg_sleep` 或锁超时；不要只看 `state`；
- `xact_start`：事务已经开始多久，是否包含外部调用；
- `query`：当前或最后一条 SQL；注意长 SQL 的截断，且查询文本可能包含敏感数据，监控系统要控制访问权限。

数据库级累计指标：

```sql
SELECT datname, numbackends, xact_commit, xact_rollback
FROM pg_stat_database
WHERE datname = current_database();
```

示例输出（数字随实例变化）：

```text
  datname  | numbackends | xact_commit | xact_rollback
-----------+-------------+-------------+---------------
 pgbook    |           1 |        ...  |          ...
(1 row)
```

`xact_rollback` 异常升高、`numbackends` 接近上限、`idle in transaction` 增多、锁等待时间变长，都是需要调查的信号。`pg_stat_statements`（第 21 章）提供按规范化 SQL 聚合的调用次数、耗时、计划时间和缓冲区统计，需要创建扩展并在 `shared_preload_libraries` 中加载；生产是否启用应权衡开销。

### 22.7.4 日志与审计配置

除了查询系统视图，PostgreSQL 还能记录慢查询、锁等待和临时文件。典型配置（在 `postgresql.conf` 或 `ALTER SYSTEM` 中设置后重载）：

```text
log_min_duration_statement = '500ms'  -- 记录超过 500ms 的语句
log_lock_waits = on                   -- 记录等待锁超过 deadlock_timeout 的语句
log_temp_files = 0                    -- 记录所有临时文件
log_checkpoints = on
```

查看当前值：

```sql
SHOW log_min_duration_statement;
SHOW log_lock_waits;
SHOW log_temp_files;
```

不要把日志配置当成“开了就万事大吉”：日志量、敏感信息、磁盘空间、日志轮转和采集都需要规划。错误日志中应保留 SQLSTATE、上下文和绑定参数（如果安全允许），方便应用侧错误分类与重试。

### 22.7.5 错误分类与重试边界

应用侧应把数据库错误映射成清晰的业务结果。常见 SQLSTATE：

| SQLSTATE | 条件名 | 含义 | 建议处理 |
| --- | --- | --- | --- |
| `23505` | `unique_violation` | 唯一约束冲突 | 或返回业务冲突/已有资源；或幂等读取 |
| `23514` | `check_violation` | CHECK 约束失败 | 返回参数错误；不要重试 |
| `23503` | `foreign_key_violation` | 外键约束失败 | 返回引用不存在/仍被引用 |
| `40001` | `serialization_failure` | 可串行化事务冲突 | 回滚后有限重试（配合幂等） |
| `40P01` | `deadlock_detected` | 死锁被检测并中止 | 回滚后有限重试（配合幂等） |
| `57014` | `query_canceled` | 语句被取消/超时 | 检查超时与负载；不要无脑重试长查询 |
| `25P03` | `idle_in_transaction_session_timeout` | 空闲事务被终止 | 修正事务边界；重连/重试 |
| `25P04` | `transaction_timeout` | 事务超时（自 PG 17 起） | 检查长事务；重试需评估幂等 |
| `53300` | `too_many_connections` | 连接数耗尽 | 退避重试/限流；检查连接池 |
| `42501` | `insufficient_privilege` | 权限不足 | 修正授权；不要重试 |

原则是：**确定性错误不要重试，瞬态错误才重试，重试前先回滚，重试必须幂等且有上限**。对连接失败、网络超时，也要区分“请求是否可能已经提交成功”；这种情况下仅重试数据库事务是不够的，必须依赖幂等键或状态查询确认结果。

---

## 22.8 综合实战：幂等订单与并发作业队列

### 22.8.1 业务需求

把前面的知识组合成一个可运行的小型服务层：

1. **创建订单**：客户端传入幂等键、客户 ID、商品明细 JSON；同一幂等键重复调用必须返回同一订单，不能重复扣库存；
2. **库存并发**：多个订单同时扣同一商品库存，不能超卖；订单明细按商品顺序加锁，降低死锁概率；
3. **后台作业**：多个 worker 并发领取待处理作业，每个作业只能被一个 worker 领取；领取失败/完成由 worker 更新状态；
4. **可观测**：事务内有明确约束、错误码和日志点；失败后可重试/排查。

### 22.8.2 创建订单函数

```sql
CREATE OR REPLACE FUNCTION appdev.create_order(
    p_key text,
    p_customer_id integer,
    p_items jsonb
)
RETURNS bigint
LANGUAGE plpgsql
AS $$
DECLARE
    v_order_id bigint;
    v_sku      text;
    v_qty      integer;
    v_price    numeric(10, 2);
    v_total    numeric(12, 2);
BEGIN
    IF p_key IS NULL OR btrim(p_key) = '' THEN
        RAISE EXCEPTION 'idempotency key is required'
            USING ERRCODE = '22023';
    END IF;

    -- 先占位：并发请求中只有一个事务能成功插入；
    -- 失败者捕获唯一冲突后返回已存在订单。
    BEGIN
        INSERT INTO appdev.orders (customer_id, idempotency_key)
        VALUES (p_customer_id, p_key)
        RETURNING order_id INTO v_order_id;
    EXCEPTION
        WHEN unique_violation THEN
            SELECT order_id INTO v_order_id
            FROM appdev.orders
            WHERE idempotency_key = p_key;
            RETURN v_order_id;
    END;

    -- 按 sku 排序加锁，避免两个订单以相反顺序锁库存造成死锁。
    FOR v_sku, v_qty IN
        SELECT item->>'sku', (item->>'qty')::integer
        FROM jsonb_array_elements(p_items) AS item
        ORDER BY item->>'sku'
    LOOP
        SELECT price INTO v_price
        FROM appdev.inventory
        WHERE sku = v_sku
        FOR UPDATE;

        IF NOT FOUND THEN
            RAISE EXCEPTION 'unknown sku: %', v_sku
                USING ERRCODE = 'P0002';
        END IF;

        IF (SELECT qty FROM appdev.inventory WHERE sku = v_sku) < v_qty THEN
            RAISE EXCEPTION 'insufficient stock for %: need %, have %',
                v_sku, v_qty,
                (SELECT qty FROM appdev.inventory WHERE sku = v_sku)
                USING ERRCODE = 'P0001';
        END IF;

        UPDATE appdev.inventory
        SET qty = qty - v_qty
        WHERE sku = v_sku;

        INSERT INTO appdev.order_items (order_id, sku, qty, unit_price)
        VALUES (v_order_id, v_sku, v_qty, v_price);
    END LOOP;

    SELECT COALESCE(sum(qty * unit_price), 0)
    INTO v_total
    FROM appdev.order_items
    WHERE order_id = v_order_id;

    UPDATE appdev.orders
    SET total = v_total
    WHERE order_id = v_order_id;

    RETURN v_order_id;
END;
$$;
```

这段函数体现了几个应用层模式：

- **唯一约束 + 捕获 `unique_violation`** 实现幂等；并发时，后到的 INSERT 会等待先到的事务提交/回滚，再看到冲突；
- **`FOR UPDATE` 行锁** 保护库存；按 `sku` 排序加锁，降低多商品订单交叉锁定导致的死锁；
- **异常码**（`22023`/`P0002`/`P0001`）区分参数错误、未知商品和库存不足，便于应用映射；
- 事务由调用方控制；函数内没有 `COMMIT`，所以失败会由外层事务整体回滚。

### 22.8.3 调用与幂等验证

第一次调用：

```sql
SELECT appdev.create_order(
    'key-001', 7,
    '[{"sku": "BOOK-PG", "qty": 2}, {"sku": "BOOK-SQL", "qty": 1}]'::jsonb
) AS first_call;
```

重复调用同一个幂等键：

```sql
SELECT appdev.create_order(
    'key-001', 7,
    '[{"sku": "BOOK-PG", "qty": 2}, {"sku": "BOOK-SQL", "qty": 1}]'::jsonb
) AS duplicate_call;
```

第三个调用，使用不同幂等键：

```sql
SELECT appdev.create_order(
    'key-002', 7,
    '[{"sku": "BOOK-RUST", "qty": 1}]'::jsonb
) AS third_call;
```

示例输出：

```text
 first_call
------------
          1
(1 row)

 duplicate_call
----------------
              1
(1 row)

 third_call
------------
          3
(1 row)
```

检查库存、订单和明细：

```sql
SELECT sku, qty FROM appdev.inventory ORDER BY sku;
SELECT order_id, total, idempotency_key FROM appdev.orders ORDER BY order_id;
SELECT order_id, count(*) AS line_count
FROM appdev.order_items
GROUP BY order_id
ORDER BY order_id;
```

示例输出：

```text
   sku    | qty
----------+-----
 BOOK-PG  |   8
 BOOK-RUST|   2
 BOOK-SQL |   4
(3 rows)

 order_id |  total  | idempotency_key
----------+---------+-----------------
        1 |  277.00 | key-001
        3 |  109.00 | key-002
(2 rows)

 order_id | line_count
----------+------------
        1 |          2
        3 |          1
(2 rows)
```

注意第三个调用的订单号是 **3** 而不是 2：重复调用 `key-001` 时，第二次 `INSERT` 先消耗了一个 identity 值（2），然后因唯一冲突被回滚。identity/序列值不回滚，所以出现空洞是正常现象；这说明**主键值不连续，不能把序号当作业务编号**。如果业务需要连续编号，应使用单独的编号系统并处理并发，而不是依赖 identity。

失败调用不会留下订单或库存变化：

```sql
DO $$
DECLARE
    v_order_id bigint;
BEGIN
    BEGIN
        PERFORM appdev.create_order(
            'key-fail', 7,
            '[{"sku": "BOOK-RUST", "qty": 999}]'::jsonb
        );
    EXCEPTION
        WHEN raise_exception THEN
            RAISE NOTICE 'expected error: %', SQLERRM;
    END;
END;
$$;

SELECT count(*) AS failed_order_count
FROM appdev.orders
WHERE idempotency_key = 'key-fail';

SELECT sku, qty FROM appdev.inventory ORDER BY sku;
```

示例输出：

```text
NOTICE:  expected error: insufficient stock for BOOK-RUST: need 999, have 2
DO
 failed_order_count
--------------------
                  0
(1 row)

   sku    | qty
----------+-----
 BOOK-PG  |   8
 BOOK-RUST|   2
 BOOK-SQL |   4
(3 rows)
```

验证幂等查询走唯一索引：

```sql
EXPLAIN (COSTS OFF)
SELECT order_id, total
FROM appdev.orders
WHERE idempotency_key = 'key-001';
```

示例输出：

```text
 Index Scan using orders_idempotency_key_key on orders
   Index Cond: (idempotency_key = 'key-001'::text)
```

> 真实生产里，`create_order` 应该把异常映射为应用可理解的错误；并发重试/死锁时外层需要回滚并重新调用（依赖幂等键）。另外，订单插入占位后如果后续扣库存失败，整个事务回滚，占位订单也不存在；不会留下“半成品订单”。

### 22.8.4 并发作业队列：`FOR UPDATE SKIP LOCKED`

多个 worker 并发领取 `jobs` 表中 `queued` 的作业。`FOR UPDATE SKIP LOCKED` 允许 worker 跳过已被其他事务锁定的行，避免相互等待：

```sql
CREATE OR REPLACE FUNCTION appdev.claim_jobs(p_limit integer)
RETURNS TABLE(job_id bigint, payload jsonb)
LANGUAGE sql
AS $$
    WITH picked AS (
        SELECT job_id
        FROM appdev.jobs
        WHERE status = 'queued'
        ORDER BY job_id
        FOR UPDATE SKIP LOCKED
        LIMIT p_limit
    )
    UPDATE appdev.jobs AS j
    SET status = 'processing',
        started_at = now()
    FROM picked AS p
    WHERE j.job_id = p.job_id
    RETURNING j.job_id, j.payload;
$$;
```

调用两次，每次领取 2 个作业：

```sql
SELECT * FROM appdev.claim_jobs(2);
SELECT * FROM appdev.claim_jobs(2);
SELECT job_id, status FROM appdev.jobs ORDER BY job_id;
```

示例输出：

```text
 job_id |                     payload
--------+-------------------------------------------------
      1 | {"task": "send_email", "user": 101}
      2 | {"task": "generate_report", "user": 102}
(2 rows)

 job_id |                   payload
--------+---------------------------------------------
      4 | {"task": "export", "user": 104}
      5 | {"task": "notify", "user": 105}
(2 rows)

 job_id |   status
--------+------------
      1 | processing
      2 | processing
      3 | done
      4 | processing
      5 | processing
(5 rows)
```

要点：

- 领取和状态更新在同一条 `UPDATE ... FROM picked` 中完成，原子地把 `queued` 改成 `processing`；
- `SKIP LOCKED` 让并发 worker 不会卡在同一行；没有可用行时返回空；
- worker 处理完成后应更新 `status='done'`，失败则根据策略更新为 `failed` 或退回 `queued` 并增加重试次数；需要设置 `started_at` 超时回收，防止 worker 崩溃后作业永久卡在 `processing`；
- 作业表要建立合适索引（如 `(status, job_id)`），否则每次领取都要扫描大量已完成作业；生产还要考虑优先级、租约/锁超时、幂等和监控；
- `FOR UPDATE SKIP LOCKED` 不是“分布式锁”的完整替代品；它适合数据库内的任务队列。若队列跨数据库/跨服务，应配合外部消息系统或更完整的租约机制。

### 22.8.5 综合检查清单

上线前至少确认：

- 幂等键有唯一约束，重复调用返回同一订单/结果；
- 库存扣减在事务中原子完成，并发下不超卖；商品锁顺序一致；
- 失败时事务回滚、库存不泄漏、错误码可识别；
- 作业领取使用 `FOR UPDATE SKIP LOCKED` 且领取与状态更新原子；
- 关键查询有索引，外部调用不放在长事务里；
- 所有 SQL 参数化，动态标识符走白名单；
- 有超时、连接池上限、`idle in transaction` 监控；
- 迁移脚本可重复执行，DDL 有 `lock_timeout` 和回滚方案。

---

## 22.9 常见误区

### 误区 1：“参数化查询只是防注入，对性能没影响”

参数化确实首先解决安全和正确性，但它也影响计划复用：预处理语句可能使用 custom plan 或 generic plan；参数分布倾斜时，generic plan 可能不如 custom plan。要结合 `EXPLAIN`、`pg_stat_statements` 和 `plan_cache_mode` 判断，而不是把“参数化”当作性能银弹或性能负担。

### 误区 2：“连接越多，吞吐越高”

每条连接对应一个后端进程，连接会消耗内存、锁和调度资源。连接数超过数据库承载能力后，上下文切换和竞争会让吞吐下降；连接池的价值是复用少量后端连接、保护数据库。正确做法是测量事务持有时间、池等待和数据库 CPU/IO，再定池大小。

### 误区 3：“事务池化可以保留会话状态”

事务池化下，事务结束连接就归还，下一次请求可能拿到另一个后端连接。会话级 GUC、临时表、会话级 advisory lock、`LISTEN`、未关闭游标/prepared statement 都不能可靠地跨事务保留。需要保留的状态应放进事务内（`SET LOCAL`、事务级锁）或请求参数/外部存储。

### 误区 4：“只要出错就重试”

唯一约束、CHECK、权限错误等确定性错误重试不会成功；盲目重试还会放大负载。只对 `40001`/`40P01` 等瞬态错误做有限、退避、幂等的重试；事务失败后先回滚，重试整个事务，而不是只重试失败的那条 SQL。

### 误区 5：“`CREATE INDEX CONCURRENTLY` 可以放在事务里”

不能。它也不能和某些需要事务上下文的操作混在一起；如果迁移工具默认把迁移包在事务里，需要把该迁移标记为非事务。并发建索引失败可能留下 invalid 索引，必须检查 `pg_index.indisvalid` 并清理。

### 误区 6：“所有 `NOT NULL` 都要全表扫描，加默认值一定重写表”

不是。带有效 CHECK 约束的 `SET NOT NULL` 可以避免扫描；非易失默认值的 `ADD COLUMN ... DEFAULT` 在新版本中通常是快速元数据操作。但具体行为依赖版本、默认值表达式和表状态，生产前必须用相同版本、相近数据量验证，不能只凭记忆。

### 误区 7：“自动提交下每条语句独立，所以不用管事务”

自动提交只适合单条语句的原子操作。跨表业务写、读—改—写、幂等占位 + 扣库存，都必须在显式事务中完成；否则部分成功会造成数据不一致。事务边界要小但要覆盖完整的业务原子单元。

### 误区 8：“数据库错误都应该在数据库里捕获并返回 NULL”

`WHEN OTHERS` 吞掉错误会掩盖编程 bug、权限问题和约束冲突。数据库函数应抛出清晰的错误码/消息，由应用分类处理；只有真正可恢复的局部失败才在函数内捕获。错误信息要避免泄露敏感数据，但诊断信息（SQLSTATE、约束名、上下文）要保留给日志/监控。

### 误区 9：“连接池不用设超时，数据库会处理”

数据库可以设置语句/事务超时，但应用还需要连接获取超时、网络超时、重试预算和熔断。没有超时的请求会占满连接池，拖垮整个服务；`idle_in_transaction_session_timeout` 只能兜底，不能替代应用侧的事务边界设计。

### 误区 10：“测试库可以随便用生产数据，迁移测试可以跳过”

生产数据含隐私/敏感信息，测试环境应使用脱敏数据或合成数据；迁移不测试直接上线是高风险操作。至少要在与生产同版本的副本上演练迁移，验证锁时间、数据校验、回滚计划和性能影响。

---

## 22.10 练习

### 练习 1：用预处理语句按 SKU 批量查库存

要求：准备一条接受 `text[]` 参数的查询，返回 `sku, qty`，按 `sku` 排序；执行查询 `BOOK-PG` 和 `BOOK-RUST`，最后释放。

参考答案：

```sql
PREPARE ch22_ex_by_skus(text[]) AS
SELECT sku, qty
FROM appdev.inventory
WHERE sku = ANY($1)
ORDER BY sku;

EXECUTE ch22_ex_by_skus(ARRAY['BOOK-PG', 'BOOK-RUST']);
DEALLOCATE ch22_ex_by_skus;
```

示例输出：

```text
   sku    | qty
----------+-----
 BOOK-PG  |   8
 BOOK-RUST|   2
(2 rows)
```

### 练习 2：批量 upsert 文档表

要求：使用 `unnest` 插入或更新 `doc_id` 为 201、202 的两篇文档；已存在时更新 `content` 并递增 `version`，返回 `doc_id, title, version`。

参考答案：

```sql
INSERT INTO appdev.documents (doc_id, title, content)
SELECT *
FROM unnest(
    ARRAY[201, 202],
    ARRAY['迁移清单', '监控清单'],
    ARRAY['v1', 'v1']
) AS t(doc_id, title, content)
ON CONFLICT (doc_id) DO UPDATE
SET content = EXCLUDED.content,
    version = appdev.documents.version + 1
RETURNING doc_id, title, version;
```

示例输出：

```text
 doc_id |   title   | version
--------+-----------+---------
    201 | 迁移清单   |       1
    202 | 监控清单   |       1
(2 rows)
```

### 练习 3：键集分页取前 5 条 `order_paid` 事件

要求：按 `event_id` 倒序取 `event_type = 'order_paid'` 的前 5 条，用于验证分页边界。

参考答案：

```sql
SELECT event_id, event_type, created_at
FROM appdev.events
WHERE event_type = 'order_paid'
  AND event_id < 50001
ORDER BY event_id DESC
LIMIT 5;
```

示例输出：

```text
 event_id | event_type |          created_at
----------+------------+-------------------------------
    50000 | order_paid | <setup 时的时间戳>
    49996 | order_paid | <setup 时的时间戳>
    49992 | order_paid | <setup 时的时间戳>
    49988 | order_paid | <setup 时的时间戳>
    49984 | order_paid | <setup 时的时间戳>
(5 rows)
```

### 练习 4：乐观锁更新并识别过期写入

要求：对 `doc_id = 1` 执行一次基于旧版本 `version = 1` 的更新，确认影响 0 行；再用当前版本（应为 3）更新，确认成功并返回新版本。

参考答案：

```sql
UPDATE appdev.documents
SET content = 'exercise-stale',
    version = version + 1
WHERE doc_id = 1 AND version = 1;

UPDATE appdev.documents
SET content = 'exercise-ok',
    version = version + 1
WHERE doc_id = 1 AND version = 3
RETURNING doc_id, version;
```

示例输出：

```text
UPDATE 0
 doc_id | version
--------+---------
      1 |       4
(1 row)
```

### 练习 5：找出当前 idle in transaction 的会话

要求：查询 `pg_stat_activity`，列出处于 `idle in transaction` 的连接及其事务持续时间。

参考答案：

```sql
SELECT pid, usename, application_name, state,
       now() - xact_start AS xact_age
FROM pg_stat_activity
WHERE state = 'idle in transaction'
ORDER BY xact_start;
```

示例输出：

```text
 pid | usename | application_name | state | xact_age
-----+---------+------------------+-------+----------
(0 rows)
```

> 生产环境里，如果这个查询有结果，应检查应用是否在事务中做了外部调用、是否忘记提交/回滚，并考虑 `idle_in_transaction_session_timeout` 兜底。

---

## 22.11 清理

本章所有示例对象都在 `appdev` schema 中，清理时删除整个 schema：

```sql
DROP SCHEMA IF EXISTS appdev CASCADE;

SELECT count(*) AS leftover_appdev_schemas
FROM pg_namespace
WHERE nspname = 'appdev';
```

示例输出：

```text
DROP SCHEMA
 leftover_appdev_schemas
-------------------------
                       0
(1 row)
```

清理后 `appdev` 下的表、函数、索引、序列和约束都随 schema 删除；`shop` schema 中的基础表、第 21 章的扩展不受影响。应用连接池中如果还缓存了 prepared statement 或会话级 GUC，请用 `DEALLOCATE ALL` / `DISCARD ALL` 或在连接回收时重置。

---

## 22.12 本章小结

| 主题 | 关键结论 |
| --- | --- |
| 连接 | 一连接一后端进程；连接成本高，要用连接池；不要盲目提高 `max_connections` |
| 事务 | 事务边界要覆盖业务原子单元且尽量短；错误后回滚；`SET LOCAL` 适合池化 |
| 参数化 | 值用参数绑定，结构用白名单/`%I`；动态 SQL 仍用 `USING` 传值 |
| 预处理 | `PREPARE`/`EXECUTE` 支持参数化和计划复用；`plan_cache_mode` 谨慎调整 |
| 幂等 | 唯一约束 + 捕获冲突是最后防线；重试必须幂等、有上限、有退避 |
| 并发 | 原子更新或行锁避免丢失更新；乐观锁用版本号；`SKIP LOCKED` 适合作业队列 |
| 超时 | `statement_timeout`、`lock_timeout`、`idle_in_transaction_session_timeout`、`idle_session_timeout`、`transaction_timeout`（PG 17+）各司其职 |
| 连接池 | session/transaction/statement 模式语义不同；事务池化不保留会话状态；`DISCARD ALL` 可重置会话 |
| 迁移 | 扩展—收缩；`NOT VALID` + `VALIDATE`；`CREATE INDEX CONCURRENTLY` 不能在事务中；设置 `lock_timeout` |
| 数据访问 | 减少 N+1；`unnest`/`COPY`/批量 upsert；键集分页替代深 OFFSET |
| 测试 | 事务内测试 + 回滚；迁移从空库回归；`EXPLAIN` 和统计视图做性能回归 |
| 错误处理 | 分类 SQLSTATE；只重试瞬态错误；记录错误码和上下文，不吞异常 |

掌握这些原则后，SQL 不再只是“能查出结果”的文本，而是应用系统中可测试、可迁移、可观测、可恢复的一部分。下一章我们将讨论 PostgreSQL 扩展与生态，看看 `pg_stat_statements`、`pg_trgm`、`postgres_fdw` 和 `pgvector` 如何把数据库能力扩展到统计分析、模糊检索、跨库访问和向量检索。
