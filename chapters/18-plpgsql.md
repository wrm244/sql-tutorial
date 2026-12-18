# 第18章 PL/pgSQL 编程：函数、过程、游标与动态 SQL

> **目标**：把业务逻辑可靠地放进 PostgreSQL 服务器端。学完本章，你应当能够编写可维护的 PL/pgSQL 函数、存储过程和触发器，正确使用游标、异常处理、动态 SQL，并理解安全性、性能和调试要点。
>
> **版本说明**：本章以 PostgreSQL 19 为准。`DO` 自 PostgreSQL 9.0 起支持；`ASSERT` 自 PostgreSQL 9.5 起支持；`CREATE PROCEDURE`、`CALL`、过程内事务控制以及触发器的 `EXECUTE FUNCTION` 语法自 PostgreSQL 11 起支持；`CREATE OR REPLACE TRIGGER` 自 PostgreSQL 14 起支持；过渡表（transition tables）自 PostgreSQL 10 起支持。旧版本不可用的语法会在相应位置标注。

---

## 18.0 准备

本章使用 `shop` schema 下的 5 张演示表：

- `plp_accounts`：账户余额；
- `plp_ledger`：账户流水；
- `plp_products`：商品与库存；
- `plp_stock_log`：库存流水；
- `plp_audit`：触发器写入的审计日志。

先执行准备脚本。脚本会删除并重建本章对象，因此可以重复运行：

```sql
DROP TABLE IF EXISTS shop.plp_audit, shop.plp_stock_log, shop.plp_ledger, shop.plp_products, shop.plp_accounts CASCADE;

DROP FUNCTION IF EXISTS
    shop.plp_add(int, int),
    shop.plp_add_plpgsql(int, int),
    shop.plp_apply_discount(numeric, numeric),
    shop.plp_variadic_sum(VARIADIC int[]),
    shop.plp_accounts_above(numeric),
    shop.plp_account_summary(int, OUT text, OUT numeric),
    shop.plp_product_label(int),
    shop.plp_update_stock(int, int),
    shop.plp_control_demo(int),
    shop.plp_cursor_demo(numeric),
    shop.plp_cursor_bound(numeric),
    shop.plp_for_query(numeric),
    shop.plp_cursor_update(int, int),
    shop.plp_safe_divide(numeric, numeric),
    shop.plp_error_info(),
    shop.plp_raise_demo(int),
    shop.plp_exception_subxact(),
    shop.plp_assert_demo(int),
    shop.plp_count_table(regclass),
    shop.plp_products_between(numeric, numeric),
    shop.plp_dynamic_update_price(regclass, int, numeric),
    shop.plp_audit_fn(),
    shop.plp_products_before_update(),
    shop.plp_get_balance(int),
    shop.plp_exercise_account_count(numeric),
    shop.plp_exercise_safe_int(text)
CASCADE;

DROP PROCEDURE IF EXISTS
    shop.plp_transfer(int, int, numeric),
    shop.plp_batch_insert(int),
    shop.plp_sell(int, int),
    shop.plp_checkout(int, int, int)
CASCADE;

CREATE TABLE shop.plp_accounts (
    account_id int PRIMARY KEY,
    owner text NOT NULL,
    balance numeric(12,2) NOT NULL CHECK (balance >= 0)
);
INSERT INTO shop.plp_accounts VALUES
    (1, 'alice', 1000.00),
    (2, 'bob',   1000.00),
    (3, 'carol',  500.00);

CREATE TABLE shop.plp_ledger (
    entry_id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    account_id int NOT NULL REFERENCES shop.plp_accounts,
    amount numeric(12,2) NOT NULL,
    note text,
    created_at timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE shop.plp_products (
    product_id int PRIMARY KEY,
    name text NOT NULL,
    price numeric(12,2) NOT NULL CHECK (price > 0),
    stock int NOT NULL CHECK (stock >= 0),
    updated_at timestamptz NOT NULL DEFAULT now()
);
INSERT INTO shop.plp_products (product_id, name, price, stock) VALUES
    (1, '键盘', 199.00, 10),
    (2, '鼠标', 99.00, 20),
    (3, '显示器', 1299.00, 5);

CREATE TABLE shop.plp_stock_log (
    log_id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    product_id int NOT NULL REFERENCES shop.plp_products,
    delta int NOT NULL,
    note text,
    created_at timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE shop.plp_audit (
    audit_id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    table_name text NOT NULL,
    operation text NOT NULL,
    row_key text,
    old_data jsonb,
    new_data jsonb,
    changed_at timestamptz NOT NULL DEFAULT now()
);
```

执行成功后，`shop.plp_accounts` 有 3 行、`shop.plp_products` 有 3 行，其余表为空。后续示例按章节顺序执行，输出会基于前面示例留下的数据状态；如果你中途重跑，建议从准备脚本重新开始。

---

## 18.1 为什么使用 PL/pgSQL

### 18.1.1 服务器端编程的取舍

应用代码和数据库函数都能实现业务逻辑，区别主要在**执行位置、事务边界、调用开销和权限模型**：

| 方式 | 适合场景 | 优点 | 代价 |
|------|----------|------|------|
| 应用层 SQL + 代码 | 大多数业务逻辑、需要调用外部服务、复杂编排 | 易测试、易部署、生态丰富 | 多次网络往返；事务需要应用管理 |
| SQL 函数（`LANGUAGE sql`） | 简单表达式、可内联的查询封装 | 优化器可内联，计划灵活 | 控制结构弱，复杂逻辑可读性差 |
| PL/pgSQL 函数 | 需要变量、循环、条件、异常处理、动态 SQL 的数据库逻辑 | 减少往返；在事务内原子执行；可复用 | 需要数据库端测试/调试；过度使用会让业务逻辑分散 |
| 存储过程 | 需要事务控制、批处理、运维操作的流程 | 可以在顶层 `CALL` 中 `COMMIT`/`ROLLBACK`；适合批处理 | 不能被 SQL 表达式调用；事务控制有调用环境限制 |
| 触发器 | 数据一致性、审计、派生字段维护 | 自动执行，应用无法绕过 | 隐式行为、调试困难、性能影响需评估 |

一个实用原则：

- **数据完整性**优先交给约束（`CHECK`、`UNIQUE`、外键、排他约束）；
- **集合运算**优先用一条 SQL 完成，不要用逐行循环替代 `INSERT ... SELECT`、`UPDATE ... FROM`、`MERGE`；
- **需要过程式控制、异常处理或动态 SQL** 时再用 PL/pgSQL；
- **审计、派生字段、跨表同步**等必须对所有写入路径生效的逻辑，可以考虑触发器，但要控制复杂度并做好测试。

### 18.1.2 执行模型

PL/pgSQL 是 PostgreSQL 内置的过程语言。调用一个 PL/pgSQL 函数时，大致经历以下过程：

```mermaid
flowchart LR
    C[客户端 SQL] --> P[函数/过程调用]
    P --> B[PL/pgSQL 块]
    B --> V[变量与流程控制]
    V --> S[SQL 语句]
    S --> E[SQL 执行器]
    E --> R[结果/异常]
    R --> B
    B --> C
```

PL/pgSQL 函数体是一个**块（block）**：

```text
[ <<label>> ]
[ DECLARE
    declarations ]
BEGIN
    statements
[ EXCEPTION
    WHEN condition [ OR condition ... ] THEN
        handler_statements
    [ WHEN ... THEN ... ] ]
END [ label ];
```

函数被调用时，PL/pgSQL 引擎会编译块、分配变量、执行 SQL 语句，并把结果返回给调用者。SQL 语句由 PostgreSQL 执行器执行，因此函数内的 SQL 仍然可以走索引、使用事务和约束。

先看一个最小的 `DO` 块。`DO` 不创建持久对象，适合一次性执行匿名代码：

```sql
DO $$
BEGIN
    RAISE NOTICE 'hello from PL/pgSQL';
END $$;
```

```text
NOTICE:  hello from PL/pgSQL
DO
```

`RAISE NOTICE` 把消息发送给客户端；`DO` 命令本身执行成功。`$$` 是美元引用（dollar quoting）的分隔符，可以避免函数体内的单引号转义；如果函数体里有 `$$`，可以改用 `$body$` 等自定义标签。

### 18.1.3 函数、过程、触发器与 DO 块

| 对象 | 调用方式 | 是否有返回值 | 是否能在 SQL 表达式中使用 | 事务控制 |
|------|----------|--------------|----------------------------|----------|
| 函数（`FUNCTION`） | `SELECT func(...)`、`FROM func(...)` | 可以返回标量、行、集合 | 可以 | 不能显式 `COMMIT`/`ROLLBACK` |
| 过程（`PROCEDURE`） | `CALL proc(...)` | 通过 `OUT`/`INOUT` 参数返回结果行 | 不可以 | 在顶层 `CALL` 中可以控制事务（PostgreSQL 11+） |
| 触发器函数（`RETURNS trigger`） | 由 DML/DDL 事件自动调用 | 返回触发器记录（通常被忽略或用于 `BEFORE` 修改行） | 不可以直接调用 | 随触发语句的事务 |
| `DO` 块 | 直接执行 | 无 | 无 | 随当前事务；不能提交当前事务 |

---

## 18.2 函数与存储过程基础

### 18.2.1 `CREATE FUNCTION` 语法要点

简化后的语法：

```text
CREATE [ OR REPLACE ] FUNCTION name (
    [ [ argmode ] [ argname ] argtype [ { DEFAULT | = } default_expr ] [, ...] ]
)
RETURNS rettype
LANGUAGE plpgsql
[ IMMUTABLE | STABLE | VOLATILE ]
[ STRICT ]
[ SECURITY INVOKER | SECURITY DEFINER ]
[ PARALLEL { UNSAFE | RESTRICTED | SAFE } ]
[ COST execution_cost ]
[ ROWS result_rows ]
[ SET configuration_parameter { TO value | = value | FROM CURRENT } ]
AS 'definition';
```

关键点：

- **参数模式**：`IN`（默认，传入）、`OUT`（输出）、`INOUT`（传入并输出）、`VARIADIC`（可变参数，必须是最后一个参数）；
- **返回类型**：标量类型、复合类型、`SETOF`、`TABLE(...)`、`trigger` 等；
- **函数体**：用单引号或美元引用包围；函数体是字符串，`CREATE FUNCTION` 时不执行其中的 SQL（但会做语法检查）；
- **易变性**：
  - `IMMUTABLE`：相同参数永远返回相同结果，不读数据库；可以用于索引表达式；
  - `STABLE`：同一语句/事务内结果稳定，可以读数据库；适合查询函数；
  - `VOLATILE`（默认）：每次调用都可能不同；写入数据的函数必须是 `VOLATILE`；
- **`STRICT`**：任一参数为 `NULL` 时，函数不执行，直接返回 `NULL`；适合数学、字符串处理函数；
- **`SECURITY DEFINER`**：以函数所有者权限执行，默认是 `SECURITY INVOKER`；使用时必须小心 `search_path`；
- **`PARALLEL`**：声明函数能否在并行查询中执行；有副作用或修改数据库的函数通常是 `UNSAFE`；
- **`COST`/`ROWS`**：给优化器的成本估计；返回集合的函数尤其应设置合理的 `ROWS`。

> **注意**：`CREATE OR REPLACE FUNCTION` 可以替换函数体，但不能改变函数的返回类型或参数名/参数类型（否则需要先 `DROP` 再 `CREATE`）。修改参数名可能导致已有调用依赖变化，生产环境应通过迁移脚本管理。

### 18.2.2 SQL 函数与 PL/pgSQL 函数

最简单的加法函数可以用 SQL 语言写：

```sql
CREATE FUNCTION shop.plp_add(a int, b int) RETURNS int
LANGUAGE sql IMMUTABLE STRICT AS $$ SELECT a + b $$;

CREATE FUNCTION shop.plp_add_plpgsql(a int, b int) RETURNS int
LANGUAGE plpgsql IMMUTABLE STRICT AS $$
BEGIN
    RETURN a + b;
END;
$$;

SELECT shop.plp_add(2, 3) AS sql_result, shop.plp_add_plpgsql(2, 3) AS plpgsql_result;
```

```text
 sql_result | plpgsql_result 
------------+----------------
          5 |              5
(1 row)
```

两个函数都声明了 `STRICT`，所以传入 `NULL` 时不会执行函数体，直接返回 `NULL`：

```sql
SELECT shop.plp_add(NULL, 1) AS strict_null;
```

```text
 strict_null 
-------------
            
(1 row)
```

对于这种简单表达式，`LANGUAGE sql` 函数通常更容易被优化器内联；PL/pgSQL 适合需要变量、条件、循环或异常处理的场景。

### 18.2.3 默认参数与命名参数

函数参数可以有默认值，调用时省略默认参数，或者用 `name => value` 命名传参：

```sql
CREATE FUNCTION shop.plp_apply_discount(p_price numeric, p_rate numeric DEFAULT 0.10)
RETURNS numeric LANGUAGE sql IMMUTABLE AS $$
    SELECT round(p_price * (1 - p_rate), 2)
$$;

SELECT shop.plp_apply_discount(100.00) AS default_rate,
       shop.plp_apply_discount(100.00, 0.20) AS explicit_rate,
       shop.plp_apply_discount(p_price => 100.00, p_rate => 0.05) AS named_args;
```

```text
 default_rate | explicit_rate | named_args 
--------------+---------------+------------
        90.00 |         80.00 |      95.00
(1 row)
```

默认参数必须放在必填参数之后（或者使用命名参数避免歧义）。命名参数提高可读性，但参数名属于函数 API 的一部分，修改参数名要谨慎。

### 18.2.4 可变参数（`VARIADIC`）

`VARIADIC` 把调用时提供的多个同类型参数收集成数组：

```sql
CREATE FUNCTION shop.plp_variadic_sum(VARIADIC nums int[]) RETURNS int
LANGUAGE sql IMMUTABLE AS $$
    SELECT coalesce(sum(x), 0)::int FROM unnest(nums) AS x
$$;

SELECT shop.plp_variadic_sum(1, 2, 3, 4) AS total,
       shop.plp_variadic_sum(VARIADIC ARRAY[5, 6]) AS array_total;
```

```text
 total | array_total 
-------+-------------
    10 |          11
(1 row)
```

也可以直接用 `VARIADIC` 传入一个数组。注意，未带默认值的 `VARIADIC` 参数在调用时至少要提供一个元素；如果需要零参数调用，可以给参数加默认值 `DEFAULT '{}'`。

### 18.2.5 返回集合与表

#### `RETURNS TABLE`

`RETURNS TABLE(...)` 定义返回的列名和类型，函数体内用 `RETURN QUERY` 返回查询结果：

```sql
CREATE FUNCTION shop.plp_accounts_above(p_min numeric)
RETURNS TABLE(account_id int, owner text, balance numeric)
LANGUAGE plpgsql STABLE AS $$
BEGIN
    RETURN QUERY
    SELECT a.account_id, a.owner, a.balance
    FROM shop.plp_accounts a
    WHERE a.balance >= p_min
    ORDER BY a.account_id;
END;
$$;

SELECT * FROM shop.plp_accounts_above(900.00);
```

```text
 account_id | owner | balance 
------------+-------+---------
          1 | alice | 1000.00
          2 | bob   | 1000.00
(2 rows)
```

`RETURNS TABLE` 的列名在函数体内会成为变量名；如果查询列与变量同名，注意用表别名限定（如 `a.account_id`）。`RETURN QUERY` 可以执行多条查询，结果会依次追加；`RETURN NEXT` 则逐行追加。

#### `OUT` 参数

函数也可以用 `OUT` 参数返回一行结果：

```sql
CREATE FUNCTION shop.plp_account_summary(p_account_id int, OUT owner text, OUT balance numeric)
LANGUAGE plpgsql STABLE AS $$
BEGIN
    SELECT a.owner, a.balance INTO owner, balance
    FROM shop.plp_accounts a
    WHERE a.account_id = p_account_id;
END;
$$;

SELECT * FROM shop.plp_account_summary(2);
```

```text
 owner | balance 
-------+---------
 bob   | 1000.00
(1 row)
```

`OUT` 参数会成为结果集的列；调用时用 `SELECT * FROM func(...)`。如果没有找到行，普通 `SELECT INTO` 会把输出变量留为 `NULL`，不会报错；如果需要严格校验，可以使用 `INTO STRICT`，它会分别抛出 `NO_DATA_FOUND`（没有行）或 `TOO_MANY_ROWS`（多行）。

> **管理提示**：带 `OUT` 参数的函数，其签名包含 `OUT` 参数的类型。删除时要写完整签名，例如 `DROP FUNCTION shop.plp_account_summary(int, OUT text, OUT numeric);`。不确定时可以用 `\df+ shop.plp_account_summary` 或查询 `pg_proc`。

#### `SETOF` 与 `RETURNS TABLE` 的取舍

- `RETURNS TABLE(...)` 可读性好，适合固定列的结果集；
- `RETURNS SETOF composite_type` 适合直接返回某张表或复合类型的多行；
- 返回集合的函数可以是 `STABLE`，也可以在 `FROM` 中像表一样使用；
- 如果函数只是封装一条 SQL，优先考虑 `LANGUAGE sql` 或视图，避免不必要的 PL/pgSQL 开销。

### 18.2.6 存储过程与 `CALL`

存储过程用 `CREATE PROCEDURE` 创建，用 `CALL` 调用。它不能出现在 `SELECT` 表达式或 `FROM` 中，但可以在顶层 `CALL` 中执行事务控制（`COMMIT`/`ROLLBACK`）。

下面的过程实现账户转账：先锁定转出账户，检查余额，再更新两个账户并写入流水。任意一步失败，整个过程的效果都会回滚：

```sql
CREATE PROCEDURE shop.plp_transfer(p_from int, p_to int, p_amount numeric)
LANGUAGE plpgsql AS $$
DECLARE
    v_from_balance numeric(12,2);
BEGIN
    IF p_amount <= 0 THEN
        RAISE EXCEPTION 'amount must be positive' USING ERRCODE = '22023';
    END IF;

    SELECT balance INTO v_from_balance
    FROM shop.plp_accounts
    WHERE account_id = p_from
    FOR UPDATE;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'account % not found', p_from USING ERRCODE = 'P0002';
    END IF;
    IF v_from_balance < p_amount THEN
        RAISE EXCEPTION 'insufficient balance: % < %', v_from_balance, p_amount
            USING ERRCODE = 'P0001';
    END IF;

    UPDATE shop.plp_accounts SET balance = balance - p_amount WHERE account_id = p_from;
    UPDATE shop.plp_accounts SET balance = balance + p_amount WHERE account_id = p_to;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'account % not found', p_to USING ERRCODE = 'P0002';
    END IF;

    INSERT INTO shop.plp_ledger (account_id, amount, note)
    VALUES (p_from, -p_amount, 'transfer out'),
           (p_to, p_amount, 'transfer in');
END;
$$;

CALL shop.plp_transfer(1, 2, 100.00);
SELECT account_id, owner, balance FROM shop.plp_accounts ORDER BY account_id;
SELECT entry_id, account_id, amount, note FROM shop.plp_ledger ORDER BY entry_id;
```

```text
CALL
 account_id | owner | balance 
------------+-------+---------
          1 | alice |  900.00
          2 | bob   | 1100.00
          3 | carol |  500.00
(3 rows)

 entry_id | account_id | amount  |     note     
----------+------------+---------+--------------
        1 |          1 | -100.00 | transfer out
        2 |          2 |  100.00 | transfer in
(2 rows)
```

现在尝试转出超过余额的金额：

```sql
CALL shop.plp_transfer(1, 2, 10000.00);
```

```text
ERROR:  insufficient balance: 900.00 < 10000.00
CONTEXT:  PL/pgSQL function plp_transfer(integer,integer,numeric) line 17 at RAISE
```

再查询账户，余额保持不变：

```sql
SELECT account_id, balance FROM shop.plp_accounts ORDER BY account_id;
```

```text
 account_id | balance 
------------+---------
          1 |  900.00
          2 | 1100.00
          3 |  500.00
(3 rows)
```

说明：

- `SELECT ... INTO ... FOR UPDATE` 锁定转出账户行，避免并发转账同时透支；
- `IF NOT FOUND` 在 `SELECT INTO`、`UPDATE` 等语句之后检查是否找到行；
- `RAISE EXCEPTION ... USING ERRCODE` 抛出带 SQLSTATE 的错误，事务回滚；
- 检查目标账户是否存在应在更新之前或之后进行，示例在更新后检查 `NOT FOUND`；实际系统可以在开始时同时锁定两个账户，并按 `account_id` 排序以避免死锁。

#### 过程内事务控制

过程可以在顶层 `CALL` 中执行 `COMMIT` 和 `ROLLBACK`，适合批处理：

```sql
CREATE PROCEDURE shop.plp_batch_insert(p_count int)
LANGUAGE plpgsql AS $$
BEGIN
    IF p_count < 0 OR p_count > 100 THEN
        RAISE EXCEPTION 'count out of range: %', p_count USING ERRCODE = '22023';
    END IF;
    FOR i IN 1..p_count LOOP
        INSERT INTO shop.plp_products (product_id, name, price, stock)
        VALUES (100 + i, 'batch-' || i, 10.00, i);
        IF i % 2 = 0 THEN
            COMMIT;
        END IF;
    END LOOP;
    COMMIT;
END;
$$;

CALL shop.plp_batch_insert(4);
SELECT product_id, name, price, stock FROM shop.plp_products WHERE product_id > 100 ORDER BY product_id;
DELETE FROM shop.plp_products WHERE product_id > 100;
```

```text
CALL
 product_id |  name   | price | stock 
------------+---------+-------+-------
        101 | batch-1 | 10.00 |     1
        102 | batch-2 | 10.00 |     2
        103 | batch-3 | 10.00 |     3
        104 | batch-4 | 10.00 |     4
(4 rows)

DELETE 4
```

注意：

- 过程内的 `COMMIT` 会提交当前事务，已经提交的部分无法被后续错误回滚；批处理要设计好幂等键或断点续跑策略；
- **事务控制只能在顶层 `CALL` 中进行**。如果在显式事务块中调用会执行 `COMMIT` 的过程，PostgreSQL 会报 `ERROR: invalid transaction termination`（SQLSTATE `2D000`）；
- 函数中不能使用 `COMMIT`/`ROLLBACK`；过程也不能像函数一样用在 SQL 表达式中；
- 过程可以有 `OUT`/`INOUT` 参数，但 `CALL` 的写法与函数不同，业务中更常见的是用 `IN` 参数加 `SELECT` 查询结果，或者用函数返回结果集。

### 18.2.7 函数/过程的管理

查看函数和过程：

```sql
\df+ shop.plp_*
\df+ shop.plp_transfer
```

删除函数/过程时必须提供参数类型签名：

```text
DROP FUNCTION shop.plp_add(int, int);
DROP PROCEDURE shop.plp_transfer(int, int, numeric);
```

常用目录视图/表：

- `pg_proc`：函数、过程、聚合函数的定义；
- `pg_get_functiondef(oid)`：重建函数定义的 SQL；
- `information_schema.routines`：标准信息模式视图；
- `\df+`：psql 下的函数列表。

---

## 18.3 PL/pgSQL 结构

### 18.3.1 块、标签与嵌套

PL/pgSQL 函数体由块组成。块可以嵌套，外层块声明的变量对内层块可见；标签用于在 `EXIT`/`CONTINUE` 时指定跳出哪一层循环，或在内层块中限定变量名：

```sql
DO $$
<<outer_block>>
DECLARE
    v_x int := 10;
BEGIN
    DECLARE
        v_y int := 5;
    BEGIN
        RAISE NOTICE 'outer=% inner=%', v_x, v_y;
    END;
    RAISE NOTICE 'outer still=%', v_x;
END outer_block;
$$;
```

```text
NOTICE:  outer=10 inner=5
NOTICE:  outer still=10
DO
```

块结构：

- `DECLARE` 部分可选，但 `BEGIN ... END` 必须有；
- 变量在声明时可以用 `:=` 或 `=` 赋初值，也可以用 `DEFAULT`；
- 异常处理部分 `EXCEPTION` 可选，详见 18.6 节；
- 结束标签（如 `END outer_block;`）可选，但嵌套较深时建议写上，便于定位错误。

### 18.3.2 变量、常量与类型

常用声明形式：

```text
name [ CONSTANT ] type [ COLLATE collation_name ] [ NOT NULL ] [ { DEFAULT | := | = } expression ];
name table_name%ROWTYPE;
name table_name.column_name%TYPE;
name RECORD;
```

示例函数：

```sql
CREATE FUNCTION shop.plp_product_label(p_id int) RETURNS text
LANGUAGE plpgsql STABLE AS $$
DECLARE
    v_product shop.plp_products%ROWTYPE;
    c_label CONSTANT text := '商品';
BEGIN
    SELECT * INTO STRICT v_product FROM shop.plp_products WHERE product_id = p_id;
    RETURN format('%s:%s(¥%s)', c_label, v_product.name, v_product.price);
EXCEPTION
    WHEN NO_DATA_FOUND THEN
        RETURN '未找到';
END;
$$;

SELECT shop.plp_product_label(1) AS label, shop.plp_product_label(999) AS missing;
```

```text
       label        | missing 
--------------------+---------
 商品:键盘(¥199.00) | 未找到
(1 row)
```

说明：

- `shop.plp_products%ROWTYPE` 声明一个与表行结构相同的记录变量；
- `c_label CONSTANT text := '商品'` 声明常量；常量在块内不能重新赋值；
- `SELECT * INTO STRICT` 要求恰好返回一行；没有行抛出 `NO_DATA_FOUND`，多行抛出 `TOO_MANY_ROWS`；
- `EXCEPTION WHEN NO_DATA_FOUND` 捕获异常并返回友好提示；
- `format()` 是普通 SQL 函数，在 PL/pgSQL 中可以直接调用。

变量命名建议：

- 参数用 `p_` 前缀，局部变量用 `v_` 前缀，常量用 `c_` 前缀；
- 避免变量名与表列名完全相同，减少歧义；如果必须同名，使用 `#variable_conflict` 或块标签限定；
- PL/pgSQL 默认 `plpgsql.variable_conflict = error`，遇到歧义会报错，而不是静默选择。

### 18.3.3 `SELECT INTO`、`PERFORM`、`FOUND` 与 `GET DIAGNOSTICS`

#### `SELECT INTO`

`SELECT ... INTO` 把查询结果赋给变量；没有 `STRICT` 时，无行返回会把变量置为 `NULL`，多行则只取第一行（不推荐依赖这种行为）：

```text
SELECT col1, col2 INTO v1, v2 FROM table WHERE ...;
SELECT * INTO STRICT v_row FROM table WHERE ...;
```

#### `PERFORM`

`PERFORM` 用于执行不返回结果的查询（或忽略结果）：

```text
PERFORM function_call(...);
PERFORM 1 FROM some_table WHERE ...;
```

在 PL/pgSQL 中不能直接写一条没有 `INTO` 的 `SELECT`（会报错 `query has no destination for result data`）；要么用 `PERFORM`，要么把结果存入变量。

#### `FOUND`

`FOUND` 是一个布尔变量，反映最近一次相关语句是否影响/返回了行：

- `SELECT INTO`：至少返回一行时为 `true`；
- `PERFORM`：至少返回一行时为 `true`；
- `UPDATE`/`INSERT`/`DELETE`/`MERGE`：至少影响一行时为 `true`；
- `FETCH`：取到一行时为 `true`；
- `FOR`/`FOREACH` 循环：循环结束后 `FOUND` 为 `true`（如果循环执行过）；
- `EXECUTE` **不设置** `FOUND`；动态 SQL 后请用 `GET DIAGNOSTICS ROW_COUNT`。

示例：

```sql
CREATE FUNCTION shop.plp_update_stock(p_id int, p_delta int) RETURNS text
LANGUAGE plpgsql AS $$
DECLARE
    v_rows bigint;
    v_found boolean;
BEGIN
    UPDATE shop.plp_products SET stock = stock + p_delta WHERE product_id = p_id;
    v_found := FOUND;
    GET DIAGNOSTICS v_rows = ROW_COUNT;
    IF NOT v_found THEN
        RETURN 'missing';
    END IF;
    RETURN format('updated %s row(s)', v_rows);
END;
$$;

SELECT shop.plp_update_stock(2, 5) AS update_result,
       shop.plp_update_stock(999, 5) AS missing_result;
SELECT stock FROM shop.plp_products WHERE product_id = 2;
```

```text
  update_result   | missing_result 
------------------+----------------
 updated 1 row(s) | missing
(1 row)

 stock 
-------
    25
(1 row)
```

`GET DIAGNOSTICS` 可以读取语句执行后的状态，例如 `ROW_COUNT`、`RESULT_OID`、`PG_CONTEXT`，在异常处理中还可以用 `GET STACKED DIAGNOSTICS` 读取异常信息（见 18.6 节）。

#### 匿名块中的查询

```sql
DO $$
DECLARE
    v_count int;
BEGIN
    SELECT count(*) INTO v_count FROM shop.plp_products;
    RAISE NOTICE 'product count = %', v_count;
END $$;
```

```text
NOTICE:  product count = 3
DO
```

注意：此时 `plp_products` 有 3 行（1、2、3）；批处理示例插入的 101～104 已在示例中删除。

### 18.3.4 赋值、NULL 与类型转换

- 赋值可以用 `:=` 或 `=`（在 PL/pgSQL 赋值语句中两者等价；推荐 `:=`，避免和 SQL 比较混淆）；
- 变量默认值是 `NULL`；未初始化的变量参与运算时结果通常也是 `NULL`；
- 处理 `NULL` 常用 `coalesce(expr, fallback)`；
- 需要显式类型转换时用 `CAST(expr AS type)` 或 `expr::type`；
- 把查询结果赋给变量时，数据库会做隐式/赋值转换；不兼容时会报错；
- `NOT NULL` 变量如果被赋 `NULL` 会抛异常，可用于内部不变量检查。

```text
v_total := coalesce(v_total, 0) + v_delta;
v_date := (p_date)::date;
```

---

## 18.4 控制结构

### 18.4.1 `IF` / `ELSIF` / `ELSE`

```text
IF condition THEN
    statements
ELSIF condition THEN
    statements
ELSE
    statements
END IF;
```

`condition` 是 SQL 布尔表达式；`NULL` 被视为假（不会进入 `THEN` 分支）。注意不要写成 `ELSIF ...` 之外的 `ELSE IF`（那是嵌套 `IF`）。

### 18.4.2 `CASE`

PL/pgSQL 支持两种 `CASE`：

```text
-- 简单 CASE：比较一个表达式
CASE expression
    WHEN value THEN statements
    WHEN value THEN statements
    ELSE statements
END CASE;

-- 搜索 CASE：按条件求值
CASE
    WHEN condition THEN statements
    WHEN condition THEN statements
    ELSE statements
END CASE;
```

`CASE` 表达式也可以直接用在赋值或 `RETURN` 中：

```text
v_label := CASE WHEN v_score >= 90 THEN 'A' WHEN v_score >= 60 THEN 'B' ELSE 'C' END;
```

### 18.4.3 循环

PL/pgSQL 提供多种循环：

- `LOOP ... END LOOP;`：无限循环，需要 `EXIT`/`RETURN` 退出；
- `WHILE condition LOOP ... END LOOP;`：条件为真时循环；
- `FOR i IN [REVERSE] lower..upper [BY step] LOOP ... END LOOP;`：整数范围循环；
- `FOR record IN query LOOP ... END LOOP;`：遍历查询结果（隐式游标）；
- `FOREACH element IN ARRAY array_expr LOOP ... END LOOP;`：遍历数组元素；
- `EXIT [label] [WHEN condition];`、`CONTINUE [label] [WHEN condition];`。

综合示例：

```sql
CREATE FUNCTION shop.plp_control_demo(p_n int) RETURNS text
LANGUAGE plpgsql IMMUTABLE AS $$
DECLARE
    v_sum int := 0;
    v_i int;
    v_item int;
    v_total int := 0;
BEGIN
    IF p_n <= 0 THEN
        RETURN 'n<=0';
    ELSIF p_n > 10 THEN
        RETURN 'n>10';
    END IF;

    CASE
        WHEN p_n <= 3 THEN v_sum := -1;
        WHEN p_n <= 6 THEN v_sum := -2;
        ELSE v_sum := -3;
    END CASE;

    FOR v_i IN 1..p_n LOOP
        CONTINUE WHEN v_i % 2 = 0;
        v_sum := v_sum + v_i;
    END LOOP;

    FOREACH v_item IN ARRAY ARRAY[10, 20, 30] LOOP
        v_total := v_total + v_item;
    END LOOP;

    RETURN format('sum=%s, array_total=%s', v_sum, v_total);
END;
$$;

SELECT shop.plp_control_demo(5) AS control_5,
       shop.plp_control_demo(0) AS control_0,
       shop.plp_control_demo(11) AS control_11;
```

```text
       control_5       | control_0 | control_11 
-----------------------+-----------+------------
 sum=7, array_total=60 | n<=0      | n>10
(1 row)
```

`p_n = 5` 时，`CASE` 把 `v_sum` 设为 `-2`，`FOR` 只累加奇数 `1 + 3 + 5 = 9`，结果为 `7`；`FOREACH` 累加 `10 + 20 + 30 = 60`。

`WHILE` 示例：

```sql
DO $$
DECLARE
    i int := 1;
BEGIN
    WHILE i <= 3 LOOP
        RAISE NOTICE 'i=%', i;
        i := i + 1;
    END LOOP;
END $$;
```

```text
NOTICE:  i=1
NOTICE:  i=2
NOTICE:  i=3
DO
```

循环注意事项：

- 循环变量在 `FOR i IN ...` 中由 PL/pgSQL 自动声明，循环内只读；不要在循环内修改它；
- `FOR record IN query` 的 `record` 在每次迭代时重新赋值；循环结束后仍保留最后一次的值；
- 在循环中执行大量单行 DML 通常比一条集合 SQL 慢；能写成 `INSERT ... SELECT`、`UPDATE ... FROM` 的，优先集合写法；
- 在循环中执行 `RAISE NOTICE` 会产生大量客户端消息，生产代码应移除或降级为 `DEBUG`。

### 18.4.4 `RETURN`、`RETURN NEXT` 与 `RETURN QUERY`

- 标量函数：`RETURN expression;` 立即结束并返回；
- 集合函数：`RETURN NEXT;` 追加当前输出变量的一行；`RETURN QUERY SELECT ...;` 追加一个查询结果集；最后用 `RETURN;` 结束；
- 过程：`RETURN;` 提前结束，不返回值；
- 触发器函数：`RETURN NEW/OLD/NULL;`，语义见 18.8 节；
- 函数内所有路径都应有返回值（或抛出异常），否则运行时报 `control reached end of function without RETURN`。

```text
-- 标量函数
RETURN v_result;

-- 返回集合
RETURN NEXT;
RETURN QUERY SELECT ...;
RETURN;
```

---

## 18.5 游标

### 18.5.1 游标的概念与生命周期

游标（cursor）让函数可以逐行处理查询结果，而不必一次性把全部结果装入内存。PL/pgSQL 中常见的游标有三种：

1. **隐式游标**：`FOR record IN SELECT ... LOOP`，由 PL/pgSQL 自动管理；
2. **未绑定游标**：声明为 `refcursor`，在运行时 `OPEN cur FOR SELECT ...`；
3. **绑定游标**：声明为 `CURSOR [(参数列表)] FOR SELECT ...`，打开时传参数。

显式游标的生命周期：

```mermaid
stateDiagram-v2
    [*] --> 已声明: DECLARE
    已声明 --> 已打开: OPEN
    已打开 --> 已打开: FETCH / MOVE
    已打开 --> 已关闭: CLOSE
    已关闭 --> [*]
    已打开 --> [*]: 事务结束（非 WITH HOLD）
```

几个基本操作：

- `OPEN cur FOR SELECT ...;`：打开未绑定游标；
- `OPEN cur(args);`：打开绑定游标；
- `FETCH [direction] FROM cur INTO target;`：取一行；`direction` 可以是 `NEXT`、`PRIOR`、`FIRST`、`LAST`、`ABSOLUTE n`、`RELATIVE n`、`ALL` 等；
- `MOVE [direction] FROM cur;`：移动游标位置，不返回行；
- `CLOSE cur;`：关闭游标，释放服务器端资源。

> 可滚动游标（`SCROLL`）和 `FETCH PRIOR/FIRST/LAST` 需要声明游标时指定 `SCROLL`；默认游标只能向前移动。`WITH HOLD` 游标可以在事务提交后继续使用，但会在提交时物化结果，通常用于返回结果给客户端，而不是函数内部逐行处理。

### 18.5.2 未绑定 `refcursor`

下面的函数打开一个 `refcursor`，逐行读取账户并追加到返回集合：

```sql
CREATE FUNCTION shop.plp_cursor_demo(p_min numeric)
RETURNS TABLE(account_id int, owner text, balance numeric)
LANGUAGE plpgsql STABLE AS $$
DECLARE
    cur refcursor;
    rec record;
BEGIN
    OPEN cur FOR
        SELECT a.account_id, a.owner, a.balance
        FROM shop.plp_accounts a
        WHERE a.balance >= p_min
        ORDER BY a.account_id;
    LOOP
        FETCH cur INTO rec;
        EXIT WHEN NOT FOUND;
        account_id := rec.account_id;
        owner := rec.owner;
        balance := rec.balance;
        RETURN NEXT;
    END LOOP;
    CLOSE cur;
END;
$$;

SELECT * FROM shop.plp_cursor_demo(900.00);
```

```text
 account_id | owner | balance 
------------+-------+---------
          1 | alice |  900.00
          2 | bob   | 1100.00
(2 rows)
```

注意：

- `FETCH` 没有更多行时，`FOUND` 为 `false`，循环用 `EXIT WHEN NOT FOUND` 退出；
- `RETURNS TABLE` 的输出列（`account_id`、`owner`、`balance`）在函数体内是变量，可以直接赋值；
- 函数正常结束时游标已关闭；如果中途 `RETURN`，应确保没有泄漏游标（在异常处理中关闭，或使用 `FOR` 循环避免手动管理）。

### 18.5.3 绑定游标与参数

绑定游标在声明时固定查询，并在 `OPEN` 时传入参数：

```sql
CREATE FUNCTION shop.plp_cursor_bound(p_min numeric)
RETURNS TABLE(account_id int, owner text, balance numeric)
LANGUAGE plpgsql STABLE AS $$
DECLARE
    cur CURSOR (v_min numeric) FOR
        SELECT a.account_id, a.owner, a.balance
        FROM shop.plp_accounts a
        WHERE a.balance >= v_min
        ORDER BY a.account_id;
    rec record;
BEGIN
    OPEN cur(p_min);
    LOOP
        FETCH cur INTO rec;
        EXIT WHEN NOT FOUND;
        account_id := rec.account_id;
        owner := rec.owner;
        balance := rec.balance;
        RETURN NEXT;
    END LOOP;
    CLOSE cur;
END;
$$;

SELECT * FROM shop.plp_cursor_bound(900.00);
```

```text
 account_id | owner | balance 
------------+-------+---------
          1 | alice |  900.00
          2 | bob   | 1100.00
(2 rows)
```

绑定游标的参数在 `OPEN cur(...)` 时求值，适合封装参数化查询。与 `refcursor` 相比，绑定游标可读性更好；与 `FOR` 循环相比，它允许更细粒度的 `FETCH`、`MOVE` 和 `WHERE CURRENT OF` 操作。

### 18.5.4 `FOR record IN query` 与隐式游标

大多数逐行处理场景不需要显式游标，`FOR ... IN SELECT` 更简洁：

```sql
CREATE FUNCTION shop.plp_for_query(p_min numeric) RETURNS int
LANGUAGE plpgsql STABLE AS $$
DECLARE
    rec record;
    v_count int := 0;
BEGIN
    FOR rec IN
        SELECT a.account_id, a.owner
        FROM shop.plp_accounts a
        WHERE a.balance >= p_min
        ORDER BY a.account_id
    LOOP
        v_count := v_count + 1;
    END LOOP;
    RETURN v_count;
END;
$$;

SELECT shop.plp_for_query(900.00) AS account_count;
```

```text
 account_count 
---------------
             2
(1 row)
```

`FOR rec IN query` 在内部打开一个隐式游标，每次迭代取一行，循环结束后自动关闭。它适合：

- 需要对每行执行复杂过程式逻辑；
- 每行需要调用其他函数或写审计日志；
- 结果集不大，或者确实无法用集合 SQL 表达。

如果只是计数、聚合、批量更新，优先写一条 SQL，而不是 `FOR` 循环。

### 18.5.5 `WHERE CURRENT OF` 与 `FOR UPDATE`

游标可以配合 `FOR UPDATE` 锁定行，并用 `WHERE CURRENT OF` 更新当前行：

```sql
CREATE FUNCTION shop.plp_cursor_update(p_id int, p_delta int) RETURNS int
LANGUAGE plpgsql AS $$
DECLARE
    cur CURSOR FOR
        SELECT stock FROM shop.plp_products WHERE product_id = p_id FOR UPDATE;
    v_stock int;
    v_rows int := 0;
BEGIN
    OPEN cur;
    FETCH cur INTO v_stock;
    IF NOT FOUND THEN
        CLOSE cur;
        RETURN 0;
    END IF;
    UPDATE shop.plp_products SET stock = stock + p_delta WHERE CURRENT OF cur;
    GET DIAGNOSTICS v_rows = ROW_COUNT;
    CLOSE cur;
    RETURN v_rows;
END;
$$;

SELECT shop.plp_cursor_update(3, 1) AS cursor_update_rows;
SELECT stock FROM shop.plp_products WHERE product_id = 3;
```

```text
 cursor_update_rows 
--------------------
                  1
(1 row)

 stock 
-------
     6
(1 row)
```

要点：

- 游标查询必须包含 `FOR UPDATE`（或 `FOR NO KEY UPDATE`/`FOR SHARE` 等可锁定行的子句），否则 `WHERE CURRENT OF` 报错；
- `WHERE CURRENT OF` 只能用于可更新游标，且当前行必须来自该游标；
- 游标锁定行后，其他事务对该行的更新/删除会被阻塞或按隔离级别处理；
- 如果只是按主键更新一行，直接 `UPDATE ... WHERE product_id = p_id` 更简单，也更不容易出错。

### 18.5.6 游标的性能与事务注意

- **逐行 vs 集合**：游标逐行处理会有多次执行开销，通常比集合 SQL 慢；只在确实需要逐行逻辑时使用；
- **客户端游标**：`DECLARE ... CURSOR WITH HOLD` 会把结果物化到服务器端临时存储，事务提交后仍可 `FETCH`，适合大结果集分页；
- **函数内游标**：函数返回 `refcursor` 时，调用者负责 `FETCH` 和 `CLOSE`；函数不能自动关闭返回给调用者的游标；
- **事务边界**：非 `WITH HOLD` 游标在事务结束时自动关闭；在显式事务或过程的事务控制中要特别注意游标生命周期；
- **并发**：游标默认是快照读（取决于隔离级别），不会看到其他事务未提交的修改；`FOR UPDATE` 会锁定读取的行；
- **资源**：打开大量游标而不关闭会占用服务器内存和锁，务必在异常路径也关闭游标。

---

## 18.6 异常处理

### 18.6.1 异常块结构

PL/pgSQL 的 `EXCEPTION` 子句捕获块内语句抛出的错误：

```text
BEGIN
    statements
EXCEPTION
    WHEN condition [ OR condition ... ] THEN
        handler_statements
    WHEN condition THEN
        handler_statements
END;
```

- `condition` 可以是标准错误名（如 `division_by_zero`、`unique_violation`、`foreign_key_violation`）、SQLSTATE 字符串（如 `'22012'`）或 `OTHERS`；
- 进入异常处理时，**块内从 `BEGIN` 到出错点的数据库修改会被回滚**，这相当于一个子事务（subtransaction）；
- 异常处理块内可以继续执行 SQL、赋值、返回，或者重新抛出异常（`RAISE;`）；
- `OTHERS` 捕获除 `query_canceled`、`assert_failure` 等少数情况外的所有错误；不要用 `OTHERS` 吞掉所有错误，至少要记录或重新抛出；
- 异常处理只能捕获当前块内的错误；如果 `EXCEPTION` 子句本身抛出异常，会传播到外层块。

```mermaid
flowchart TD
    A[BEGIN 块开始] --> B[执行语句]
    B -->|成功| C[END 正常返回]
    B -->|抛出异常| D{匹配 WHEN?}
    D -->|是| E[回滚到块开始<br/>执行 handler]
    D -->|否| F[传播到外层]
    E --> C
    E -->|handler 再抛异常| F
```

### 18.6.2 `RAISE` 与错误信息

`RAISE` 用于输出消息或抛出异常：

```text
RAISE level 'format' [, expression ...] [ USING option = expression ... ];
RAISE condition_name [ USING option = expression ... ];
RAISE SQLSTATE 'sqlstate' [ USING option = expression ... ];
RAISE;
```

级别：`DEBUG`、`LOG`、`INFO`、`NOTICE`、`WARNING`、`EXCEPTION`。只有 `EXCEPTION` 会中止当前语句并抛出错误；其他级别只是发送消息。

常用 `USING` 选项：

- `ERRCODE`：SQLSTATE 错误码，例如 `'22023'`（无效参数值）、`'P0001'`（用户自定义异常）；
- `MESSAGE`、`DETAIL`、`HINT`、`COLUMN`、`CONSTRAINT`、`DATATYPE`、`TABLE`、`SCHEMA`；
- 在 `RAISE EXCEPTION 'format %', value` 中，`%` 会被参数替换，`%%` 输出字面量 `%`。

示例：

```sql
CREATE FUNCTION shop.plp_raise_demo(p int) RETURNS void
LANGUAGE plpgsql AS $$
BEGIN
    IF p < 0 THEN
        RAISE EXCEPTION 'negative value: %', p
            USING ERRCODE = '22023', HINT = 'provide a value >= 0';
    END IF;
END;
$$;

SELECT shop.plp_raise_demo(-1);
```

```text
ERROR:  negative value: -1
HINT:  provide a value >= 0
CONTEXT:  PL/pgSQL function plp_raise_demo(integer) line 4 at RAISE
```

这里 `ERRCODE = '22023'` 表示 `invalid_parameter_value`，比默认的 `P0001` 更精确，便于应用层按 SQLSTATE 处理。`CONTEXT` 中的行号由函数体位置决定，修改函数后行号会变化。

重新抛出当前异常（在 `EXCEPTION` 块中使用）：

```text
EXCEPTION
    WHEN OTHERS THEN
        RAISE NOTICE 'something went wrong';
        RAISE;   -- 保留原始 SQLSTATE 和错误信息
```

### 18.6.3 捕获异常与诊断信息

下面的函数捕获除零异常并返回 `NULL`：

```sql
CREATE FUNCTION shop.plp_safe_divide(a numeric, b numeric) RETURNS numeric
LANGUAGE plpgsql IMMUTABLE AS $$
BEGIN
    RETURN a / b;
EXCEPTION
    WHEN division_by_zero THEN
        RAISE NOTICE 'division by zero: % / %', a, b;
        RETURN NULL;
END;
$$;

SELECT shop.plp_safe_divide(10, 0) AS zero_result,
       round(shop.plp_safe_divide(10, 4), 2) AS normal_result;
```

```text
NOTICE:  division by zero: 10 / 0
 zero_result | normal_result 
-------------+---------------
             |          2.50
(1 row)
```

在异常处理块内，用 `GET STACKED DIAGNOSTICS` 读取异常的详细信息：

```sql
CREATE FUNCTION shop.plp_error_info() RETURNS text
LANGUAGE plpgsql AS $$
DECLARE
    v_state text;
    v_msg text;
BEGIN
    PERFORM 1 / 0;
EXCEPTION
    WHEN division_by_zero THEN
        GET STACKED DIAGNOSTICS v_state = RETURNED_SQLSTATE, v_msg = MESSAGE_TEXT;
        RETURN format('state=%s msg=%s', v_state, v_msg);
END;
$$;

SELECT shop.plp_error_info() AS error_info;
```

```text
            error_info            
----------------------------------
 state=22012 msg=division by zero
(1 row)
```

`GET STACKED DIAGNOSTICS` 常用字段：

| 字段 | 含义 |
|------|------|
| `RETURNED_SQLSTATE` | 异常 SQLSTATE，例如 `22012` |
| `MESSAGE_TEXT` | 主要错误信息 |
| `PG_EXCEPTION_DETAIL` | `DETAIL` 信息 |
| `PG_EXCEPTION_HINT` | `HINT` 信息 |
| `PG_EXCEPTION_CONTEXT` | 调用栈/上下文 |
| `COLUMN_NAME` / `CONSTRAINT_NAME` / `PG_DATATYPE_NAME` / `TABLE_NAME` / `SCHEMA_NAME` | 与约束、列、表相关的诊断信息（可用时） |

注意：`GET DIAGNOSTICS`（不带 `STACKED`）用于读取当前语句的执行状态，如 `ROW_COUNT`、`RESULT_OID`、`PG_CONTEXT`；`GET STACKED DIAGNOSTICS` 只能出现在 `EXCEPTION` 处理块中，用于读取被捕获的异常。

常见异常条件名与 SQLSTATE：

| 条件名 | SQLSTATE | 典型原因 |
|--------|----------|----------|
| `division_by_zero` | `22012` | 除数为 0 |
| `invalid_text_representation` | `22P02` | 字符串转数字/日期失败 |
| `unique_violation` | `23505` | 唯一约束冲突 |
| `foreign_key_violation` | `23503` | 外键约束冲突 |
| `check_violation` | `23514` | `CHECK` 约束失败 |
| `not_null_violation` | `23502` | `NOT NULL` 约束失败 |
| `no_data_found` | `P0002` | `SELECT INTO STRICT` 无行 |
| `too_many_rows` | `P0003` | `SELECT INTO STRICT` 多行 |
| `raise_exception` | `P0001` | 用户 `RAISE EXCEPTION` 默认错误码 |
| `query_canceled` | `57014` | 语句被取消/超时 |
| `serialization_failure` | `40001` | 序列化失败 |
| `deadlock_detected` | `40P01` | 死锁 |

处理策略：

- **能处理的具体错误**：用具体条件名捕获，如 `unique_violation`、`invalid_text_representation`；
- **需要记录后继续抛出**：捕获 `OTHERS`，记录日志，再 `RAISE;`；
- **不要吞错**：捕获后返回 `NULL` 或默认值只适用于业务上明确的“可降级”场景；
- **不要在异常处理里做昂贵操作**：异常处理块也是事务的一部分，出错时数据库状态已回滚到块开始，避免在 handler 中依赖失败语句的中间结果。

### 18.6.4 异常与子事务

`EXCEPTION` 块会创建一个子事务。块内失败前的修改会被回滚，但**序列（sequence）的推进不会回滚**：

```sql
CREATE FUNCTION shop.plp_exception_subxact() RETURNS int
LANGUAGE plpgsql AS $$
BEGIN
    INSERT INTO shop.plp_stock_log (product_id, delta, note)
    VALUES (1, -999, 'before error');
    RAISE EXCEPTION 'boom' USING ERRCODE = 'P0001';
EXCEPTION
    WHEN SQLSTATE 'P0001' THEN
        INSERT INTO shop.plp_stock_log (product_id, delta, note)
        VALUES (1, 0, 'handler');
        RETURN 1;
END;
$$;

SELECT shop.plp_exception_subxact() AS handled;
SELECT log_id, product_id, delta, note FROM shop.plp_stock_log ORDER BY log_id;
```

```text
 handled 
---------
       1
(1 row)

 log_id | product_id | delta |  note   
--------+------------+-------+---------
      2 |          1 |     0 | handler
(1 row)
```

解释：

- 第一条 `INSERT` 使用 identity 列，分配了 `log_id = 1`；随后抛出异常，块内修改被回滚，所以 `log_id = 1` 的行不存在；
- 异常处理块中第二条 `INSERT` 继续使用序列，得到 `log_id = 2`；
- 因此出现了“序列空洞” `1`。这是正常行为，不能假设 identity/sequence 值连续；
- 如果业务需要无空洞编号，应使用业务编号或显式计数（并处理并发），而不是依赖序列连续性；
- 异常子事务回滚的只是数据库修改；`RAISE NOTICE` 已经发送给客户端，不会撤回。

### 18.6.5 `ASSERT`

`ASSERT` 用于检查开发者认为“永远为真”的内部不变量：

```sql
CREATE FUNCTION shop.plp_assert_demo(p int) RETURNS int
LANGUAGE plpgsql AS $$
BEGIN
    ASSERT p > 0, 'p must be positive';
    RETURN p;
END;
$$;

SELECT shop.plp_assert_demo(5) AS assert_ok;
SELECT shop.plp_assert_demo(-1);
```

```text
 assert_ok 
-----------
         5
(1 row)

ERROR:  p must be positive
CONTEXT:  PL/pgSQL function plp_assert_demo(integer) line 3 at ASSERT
```

`ASSERT` 的行为受 `plpgsql.check_asserts` 控制（默认 `on`）。关闭后：

```sql
SET plpgsql.check_asserts = off;
SELECT shop.plp_assert_demo(-1);
RESET plpgsql.check_asserts;
```

```text
 plp_assert_demo 
-----------------
              -1
(1 row)
```

`ASSERT` 失败时抛出 `assert_failure`（SQLSTATE `P0004`）。它适合检查“不应该发生”的内部状态，不适合校验用户输入：用户输入错误应该用 `IF ... THEN RAISE EXCEPTION` 返回明确的业务错误码，而不是依赖 `ASSERT`。

---

## 18.7 动态 SQL

### 18.7.1 `EXECUTE` 基础

PL/pgSQL 的 `EXECUTE` 执行运行时构造的 SQL 字符串：

```text
EXECUTE command-string
    [ INTO [ STRICT ] target ]
    [ USING expression [, ...] ];
```

示例：统计任意表的行数。参数类型使用 `regclass`，它表示“已经解析好的表名/对象标识”，`format('%s', p_table)` 会输出适合 SQL 使用的表名：

```sql
CREATE FUNCTION shop.plp_count_table(p_table regclass) RETURNS bigint
LANGUAGE plpgsql STABLE AS $$
DECLARE
    v_count bigint;
BEGIN
    EXECUTE format('SELECT count(*) FROM %s', p_table) INTO v_count;
    RETURN v_count;
END;
$$;

SELECT shop.plp_count_table('shop.plp_products'::regclass) AS product_count;
```

```text
 product_count 
---------------
             3
(1 row)
```

返回动态查询结果集：

```sql
CREATE FUNCTION shop.plp_products_between(p_min numeric, p_max numeric)
RETURNS TABLE(product_id int, name text, price numeric)
LANGUAGE plpgsql STABLE AS $$
BEGIN
    RETURN QUERY EXECUTE
        'SELECT product_id, name, price FROM shop.plp_products
         WHERE price BETWEEN $1 AND $2 ORDER BY product_id'
        USING p_min, p_max;
END;
$$;

SELECT * FROM shop.plp_products_between(100.00, 1000.00);
```

```text
 product_id | name | price  
------------+------+--------
          1 | 键盘 | 199.00
(1 row)
```

执行动态 `UPDATE` 并用 `GET DIAGNOSTICS` 获取影响行数：

```sql
CREATE FUNCTION shop.plp_dynamic_update_price(p_table regclass, p_id int, p_price numeric)
RETURNS bigint LANGUAGE plpgsql AS $$
DECLARE
    v_rows bigint;
BEGIN
    EXECUTE format('UPDATE %s SET price = $1 WHERE product_id = $2', p_table)
        USING p_price, p_id;
    GET DIAGNOSTICS v_rows = ROW_COUNT;
    RETURN v_rows;
END;
$$;

SELECT shop.plp_dynamic_update_price('shop.plp_products'::regclass, 2, 109.00) AS updated_rows;
SELECT price FROM shop.plp_products WHERE product_id = 2;
```

```text
 updated_rows 
--------------
            1
(1 row)

 price  
--------
 109.00
(1 row)
```

注意：

- `EXECUTE` 的 SQL 字符串**不**参与 PL/pgSQL 的静态计划缓存，每次执行都可能重新解析/规划；对高频调用，静态 SQL 通常更好；
- `EXECUTE` 不会设置 `FOUND`；用 `GET DIAGNOSTICS ... = ROW_COUNT` 或 `INTO STRICT` 判断结果；
- `EXECUTE ... INTO STRICT` 在无行/多行时分别抛出 `NO_DATA_FOUND`/`TOO_MANY_ROWS`；
- `USING` 传递的值会作为参数绑定，**不要**把用户数据拼进 SQL 字符串；
- 动态 SQL 在 `SECURITY DEFINER` 函数中风险更高，必须严格限制可执行的 SQL 和对象名。

### 18.7.2 标识符与字面量：`format`、`%I`、`%L`

`format()` 是构造动态 SQL 的重要工具：

| 格式符 | 用途 | 示例 | 结果 |
|--------|------|------|------|
| `%I` | SQL 标识符（表名、列名、schema 名） | `format('%I', 'a"b')` | `"a""b"` |
| `%L` | SQL 字面量（字符串、数字等） | `format('%L', 'O''Reilly')` | `'O''Reilly'` |
| `%s` | 原样字符串 | `format('%s', 42)` | `42` |
| `%` | 输出百分号 | `format('100%%')` | `100%` |

示例：

```sql
SELECT format('%I.%I', 'shop', 'plp_products') AS safe_ident,
       format('%L', 'O''Reilly') AS safe_literal;
```

```text
    safe_ident     | safe_literal 
-------------------+--------------
 shop.plp_products | 'O''Reilly'
(1 row)
```

也可以使用 `quote_ident(text)` 和 `quote_literal(text)`，它们分别等价于对标识符/字面量加引号；`quote_nullable(text)` 对 `NULL` 返回字符串 `NULL`。

**错误与正确做法对比**：

```text
-- 错误：把用户输入直接拼进 SQL 字符串（SQL 注入风险）
EXECUTE 'SELECT * FROM shop.plp_products WHERE name = ''' || p_name || '''';

-- 正确：值用参数绑定
EXECUTE 'SELECT * FROM shop.plp_products WHERE name = $1' USING p_name;

-- 表名/列名必须作为标识符处理，且最好用 regclass 或白名单
EXECUTE format('SELECT count(*) FROM %I.%I', p_schema, p_table);
```

`%I` 只负责“安全地引用标识符”，并不验证对象是否存在或是否有权限；`%L` 只负责“安全地引用字面量”，不要把 `%L` 用于表名，也不要把 `%I` 用于字符串值。

### 18.7.3 动态 SQL 的安全与性能陷阱

1. **SQL 注入**：任何来自外部的值都必须用 `USING` 参数绑定；表名、列名、排序方向、`LIMIT` 等不能直接参数化的部分，必须用白名单或 `regclass`/`format('%I')` 严格校验。
2. **`SECURITY DEFINER` + 动态 SQL**：如果函数以高权限运行，用户输入能影响 SQL 结构，就可能导致权限提升。尽量固定 SQL 结构，限制可操作对象。
3. **`search_path`**：动态 SQL 中的未限定对象名会按调用时的 `search_path` 解析；在 `SECURITY DEFINER` 函数中应固定 `SET search_path = pg_catalog, public`（或只包含可信 schema）。
4. **权限检查时机**：动态 SQL 在 `EXECUTE` 时检查权限，而不是在函数创建时；调用者需要相应的表权限（除非函数是 `SECURITY DEFINER`）。
5. **计划与性能**：动态 SQL 每次执行都可能重新规划；复杂查询考虑用静态 SQL、视图或 `PREPARE`；`EXECUTE` 不能使用 PL/pgSQL 的静态计划缓存。
6. **调试**：动态 SQL 出错时错误上下文可能不够直观；可以在 `RAISE DEBUG` 中输出 `format` 后的 SQL（注意不要记录敏感数据），并使用 `GET STACKED DIAGNOSTICS` 获取 SQLSTATE。
7. **`FOUND` 不更新**：动态 DML 后用 `GET DIAGNOSTICS ROW_COUNT`，不要依赖 `FOUND`。

---

## 18.8 触发器

### 18.8.1 触发器函数基础

触发器函数返回 `trigger` 类型，由 `CREATE TRIGGER` 绑定到表的 DML 事件：

```text
CREATE FUNCTION trigger_function_name() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
    -- 读取 OLD / NEW，执行检查或修改
    RETURN NEW;  -- BEFORE 行触发器返回修改后的行
END;
$$;

CREATE TRIGGER trigger_name
{BEFORE | AFTER | INSTEAD OF} {INSERT | UPDATE [OF column_list] | DELETE | TRUNCATE}
ON table_name
[FOR [EACH] {ROW | STATEMENT}]
[WHEN (condition)]
EXECUTE FUNCTION trigger_function_name();
```

> 版本说明：`EXECUTE FUNCTION` 自 PostgreSQL 11 起支持；旧版本使用 `EXECUTE PROCEDURE`，PostgreSQL 19 仍接受旧写法但不推荐。`CREATE OR REPLACE TRIGGER` 自 PostgreSQL 14 起支持；过渡表（`REFERENCING NEW TABLE AS ...`）自 PostgreSQL 10 起支持。

触发器函数中的特殊变量：

| 变量 | 含义 |
|------|------|
| `NEW` | 新行（`INSERT`/`UPDATE` 的行级触发器可用；`DELETE` 时为 `NULL`） |
| `OLD` | 旧行（`UPDATE`/`DELETE` 的行级触发器可用；`INSERT` 时为 `NULL`） |
| `TG_OP` | `INSERT`、`UPDATE`、`DELETE`、`TRUNCATE` |
| `TG_WHEN` | `BEFORE`、`AFTER`、`INSTEAD OF` |
| `TG_LEVEL` | `ROW` 或 `STATEMENT` |
| `TG_TABLE_NAME` / `TG_TABLE_SCHEMA` | 触发的表名/schema |
| `TG_RELID` | 表的 OID |
| `TG_NAME` | 触发器名称 |
| `TG_NARGS` / `TG_ARGV` | `CREATE TRIGGER ...` 中传入的字符串参数及个数 |

返回值规则：

| 触发器类型 | 返回 `NULL` | 返回 `NEW`/`OLD` |
|------------|-------------|------------------|
| `BEFORE` 行触发器 | 跳过该行操作（不执行 INSERT/UPDATE/DELETE） | 返回修改后的行（`NEW`）或旧行（`OLD`，用于 DELETE 跳过） |
| `AFTER` 行触发器 | 返回值被忽略 | 返回值被忽略 |
| `INSTEAD OF` 行触发器（视图） | 跳过操作 | 返回行（通常 `NEW`）；实际效果由函数内 DML 决定 |
| 语句级触发器 | 返回值被忽略 | 返回值被忽略 |

注意：

- `BEFORE` 行触发器可以修改 `NEW` 的字段，修改会反映到实际写入的行；
- `AFTER` 行触发器不能修改 `NEW` 来改变已写入的行（修改无效）；
- 语句级触发器没有 `OLD`/`NEW`；
- 同一个事件上的多个触发器按名称字母顺序执行；`BEFORE` 触发器按顺序修改 `NEW`，后面的触发器看到前面修改后的结果；
- 触发器函数可以带参数，用 `TG_ARGV[0]` 等读取；参数在 `CREATE TRIGGER` 中以字符串字面量给出。

### 18.8.2 审计触发器

下面的函数把 `plp_products` 的每次行变化写入 `plp_audit`：

```sql
CREATE FUNCTION shop.plp_audit_fn() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
    INSERT INTO shop.plp_audit (table_name, operation, row_key, old_data, new_data)
    VALUES (
        TG_TABLE_NAME,
        TG_OP,
        CASE WHEN TG_OP = 'DELETE' THEN OLD.product_id::text ELSE NEW.product_id::text END,
        CASE WHEN TG_OP IN ('UPDATE', 'DELETE') THEN to_jsonb(OLD) END,
        CASE WHEN TG_OP IN ('INSERT', 'UPDATE') THEN to_jsonb(NEW) END
    );
    IF TG_OP = 'DELETE' THEN
        RETURN OLD;
    END IF;
    RETURN NEW;
END;
$$;

CREATE TRIGGER plp_products_audit
AFTER INSERT OR UPDATE OR DELETE ON shop.plp_products
FOR EACH ROW EXECUTE FUNCTION shop.plp_audit_fn();

INSERT INTO shop.plp_products (product_id, name, price, stock)
VALUES (4, '测试商品', 50.00, 2);
UPDATE shop.plp_products SET price = 55.00 WHERE product_id = 4;
UPDATE shop.plp_products SET stock = stock + 1 WHERE product_id = 4;
DELETE FROM shop.plp_products WHERE product_id = 4;

SELECT audit_id, operation, row_key,
       old_data->>'price' AS old_price,
       new_data->>'price' AS new_price
FROM shop.plp_audit ORDER BY audit_id;
```

```text
INSERT 0 1
UPDATE 1
UPDATE 1
DELETE 1
 audit_id | operation | row_key | old_price | new_price 
----------+-----------+---------+-----------+-----------
        1 | INSERT    | 4       |           | 50.00
        2 | UPDATE    | 4       | 50.00     | 55.00
        3 | UPDATE    | 4       | 55.00     | 55.00
        4 | DELETE    | 4       | 55.00     | 
(4 rows)
```

说明：

- `to_jsonb(OLD)`/`to_jsonb(NEW)` 把整行转为 JSONB，适合通用审计；生产环境可以只记录关键字段，减少存储和敏感信息泄露；
- `CASE` 根据 `TG_OP` 选择 `OLD`/`NEW`，避免在 `INSERT` 时访问 `OLD`（此时 `OLD` 为 `NULL`）；
- `AFTER` 触发器在行写入成功后执行；如果审计 `INSERT` 失败，整个业务语句回滚，保证审计和业务一致；
- 触发器在调用者权限下执行（除非函数是 `SECURITY DEFINER`）；如果业务角色没有 `plp_audit` 的插入权限，需要授权或把触发器函数设为 `SECURITY DEFINER`（并做好安全审计）；
- 审计表会持续增长，生产系统应考虑分区、归档、异步审计或限制记录范围。

### 18.8.3 `BEFORE` 触发器与 `WHEN`

`BEFORE` 触发器可以修改 `NEW`，常用于自动更新 `updated_at`、规范化字段、校验业务规则：

```sql
CREATE FUNCTION shop.plp_products_before_update() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
    NEW.updated_at := now();
    RETURN NEW;
END;
$$;

CREATE TRIGGER plp_products_touch
BEFORE UPDATE ON shop.plp_products
FOR EACH ROW
WHEN (OLD.price IS DISTINCT FROM NEW.price)
EXECUTE FUNCTION shop.plp_products_before_update();

CREATE TEMP TABLE plp_tmp_ts AS
SELECT updated_at FROM shop.plp_products WHERE product_id = 1;
SELECT pg_sleep(0.02);
UPDATE shop.plp_products SET stock = stock + 1 WHERE product_id = 1;
SELECT (p.updated_at > t.updated_at) AS stock_touch
FROM shop.plp_products p, plp_tmp_ts t WHERE p.product_id = 1;
SELECT pg_sleep(0.02);
UPDATE shop.plp_products SET price = price + 1 WHERE product_id = 1;
SELECT (p.updated_at > t.updated_at) AS price_touch
FROM shop.plp_products p, plp_tmp_ts t WHERE p.product_id = 1;
```

```text
SELECT 1
 pg_sleep 
----------
 
(1 row)

UPDATE 1
 stock_touch 
-------------
 f
(1 row)

 pg_sleep 
----------
 
(1 row)

UPDATE 1
 price_touch 
-------------
 t
(1 row)
```

解释：

- 触发器 `WHEN (OLD.price IS DISTINCT FROM NEW.price)` 只在价格发生变化时触发；
- 第一次更新 `stock` 没有触发触发器，`updated_at` 保持不变，所以 `stock_touch = f`；
- 第二次更新 `price` 触发触发器，`NEW.updated_at := now()` 被写回，所以 `price_touch = t`；
- `now()` 返回当前事务开始时间；在自动提交模式下每条语句是一个事务，因此两次更新之间 `now()` 会变化；如果希望记录真实墙钟时间，可以使用 `clock_timestamp()`；
- `pg_sleep(0.02)` 只是为了在测试中拉开时间差，生产触发器里不应有睡眠；
- `CREATE TEMP TABLE` 只在当前会话有效，必须在同一个 psql 会话中执行后续查询。

`UPDATE OF column_list` 与 `WHEN` 的区别：

- `UPDATE OF price` 只在 `SET` 子句中提到 `price` 时触发，即使值没变也触发；
- `WHEN (OLD.price IS DISTINCT FROM NEW.price)` 在值真正变化时触发；
- 两者可以组合使用，但要注意 `UPDATE OF` 不能用于 `INSERT`/`DELETE`。

### 18.8.4 触发器与存储过程协作

触发器会在存储过程执行的 DML 中自动生效。下面的过程销售商品并写库存流水；`plp_products` 上的审计触发器也会随之触发：

```sql
TRUNCATE shop.plp_stock_log RESTART IDENTITY;

CREATE PROCEDURE shop.plp_sell(IN p_product_id int, IN p_qty int)
LANGUAGE plpgsql AS $$
DECLARE
    v_stock int;
BEGIN
    IF p_qty <= 0 THEN
        RAISE EXCEPTION 'qty must be positive' USING ERRCODE = '22023';
    END IF;
    SELECT stock INTO v_stock
    FROM shop.plp_products
    WHERE product_id = p_product_id
    FOR UPDATE;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'product % not found', p_product_id USING ERRCODE = 'P0002';
    END IF;
    IF v_stock < p_qty THEN
        RAISE EXCEPTION 'insufficient stock: have %, need %', v_stock, p_qty USING ERRCODE = 'P0001';
    END IF;
    UPDATE shop.plp_products SET stock = stock - p_qty WHERE product_id = p_product_id;
    INSERT INTO shop.plp_stock_log (product_id, delta, note)
    VALUES (p_product_id, -p_qty, 'sale');
END;
$$;

CALL shop.plp_sell(1, 3);
SELECT stock FROM shop.plp_products WHERE product_id = 1;
CALL shop.plp_sell(1, 100);
SELECT stock FROM shop.plp_products WHERE product_id = 1;
SELECT log_id, product_id, delta, note FROM shop.plp_stock_log ORDER BY log_id;
```

```text
TRUNCATE TABLE
CALL
 stock 
-------
     8
(1 row)

ERROR:  insufficient stock: have 8, need 100
CONTEXT:  PL/pgSQL function plp_sell(integer,integer) line 16 at RAISE
 stock 
-------
     8
(1 row)

 log_id | product_id | delta | note 
--------+------------+-------+------
      1 |          1 |    -3 | sale
(1 row)
```

说明：

- 成功调用后库存从 11 变为 8（前面 18.8.3 的示例把库存加了 1），并写入一条 `sale` 流水；
- 失败调用抛出异常，整个 `CALL` 事务回滚：库存不变，`plp_stock_log` 也没有新增行；
- 过程只使用 `IN` 参数，避免 `CALL` 时为 `OUT` 参数提供占位值的麻烦；如果需要返回结果，可以再用 `SELECT` 查询，或者改用函数；
- 触发器和过程共享同一个事务：触发器内的审计写入如果失败，库存更新也会回滚。

### 18.8.5 触发器管理

查看触发器：

```sql
SELECT tgname, tgrelid::regclass AS table_name, tgenabled,
       pg_get_triggerdef(oid)
FROM pg_trigger
WHERE tgrelid = 'shop.plp_products'::regclass
  AND NOT tgisinternal
ORDER BY tgname;
```

临时禁用/启用触发器：

```sql
ALTER TABLE shop.plp_products DISABLE TRIGGER plp_products_touch;
ALTER TABLE shop.plp_products ENABLE TRIGGER plp_products_touch;
```

`tgenabled` 取值：

- `O`：正常启用（origin）；
- `D`：禁用；
- `R`：仅 replica 模式触发；
- `A`：总是触发。

其他管理要点：

- `ALTER TABLE ... DISABLE TRIGGER USER` 禁用用户触发器，但不会禁用外键等内部触发器；`DISABLE TRIGGER ALL` 需要超级用户权限；
- `session_replication_role = replica` 会让普通触发器不触发（需要超级用户），只应用于受控的批量加载/复制场景，不要在生产业务中随意使用；
- `CREATE OR REPLACE TRIGGER` 可以替换触发器定义（PostgreSQL 14+），但修改触发事件/表等结构变化仍建议先 `DROP`；
- 触发器函数被多个触发器共享时，删除函数需要 `CASCADE`，会同时删除依赖它的触发器；
- 避免触发器递归调用自身（例如触发器更新同一张表再次触发自己），必要时用 `WHEN`、条件判断或 `pg_trigger_depth()` 限制；
- 触发器中的异常会导致整个 DML 语句回滚，业务错误应抛出明确的 SQLSTATE 和消息；
- 过渡表（`REFERENCING NEW TABLE AS ...`）适合语句级批量审计，但只能用于普通表的 `AFTER` 触发器，且不能与多个事件/列列表组合使用（详见第 12 章）。

---

## 18.9 安全、性能与调试

### 18.9.1 `SECURITY DEFINER` 与 `search_path`

默认情况下，函数以调用者的权限执行（`SECURITY INVOKER`）。`SECURITY DEFINER` 函数以函数所有者的权限执行，适合封装需要访问底层表、但不希望把表权限直接授予应用角色的操作。

示例：允许普通角色查询账户余额，但不直接授予 `plp_accounts` 的 `SELECT` 权限：

```sql
CREATE FUNCTION shop.plp_get_balance(p_account_id int) RETURNS numeric
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = pg_catalog, public AS $$
DECLARE
    v_balance numeric;
BEGIN
    SELECT balance INTO v_balance
    FROM shop.plp_accounts
    WHERE account_id = p_account_id;
    RETURN v_balance;
END;
$$;

REVOKE ALL ON FUNCTION shop.plp_get_balance(int) FROM PUBLIC;
SELECT shop.plp_get_balance(1) AS balance;
```

```text
 balance 
---------
  900.00
(1 row)
```

查看函数的执行属性：

```sql
SELECT proname, prosecdef, provolatile, proisstrict, proparallel, proconfig
FROM pg_proc
WHERE pronamespace = 'shop'::regnamespace
  AND proname IN ('plp_add', 'plp_get_balance', 'plp_add_plpgsql')
ORDER BY proname;
```

```text
     proname     | prosecdef | provolatile | proisstrict | proparallel |             proconfig              
-----------------+-----------+-------------+-------------+-------------+------------------------------------
 plp_add         | f         | i           | t           | u           | 
 plp_add_plpgsql | f         | i           | t           | u           | 
 plp_get_balance | t         | s           | f           | u           | {"search_path=pg_catalog, public"}
(3 rows)
```

安全要点：

1. **最小权限**：函数所有者应使用专门的、权限受限的角色，而不是超级用户；`SECURITY DEFINER` 函数只做必要操作；
2. **固定 `search_path`**：在函数定义中写 `SET search_path = pg_catalog, public`（或只包含可信 schema），避免调用者通过 `search_path` 劫持未限定对象；
3. **限定对象名**：函数体内尽量写 `shop.plp_accounts` 这样的全限定名；
4. **撤销 `PUBLIC` 执行权限**：PostgreSQL 默认把新函数的 `EXECUTE` 权限授予 `PUBLIC`；敏感函数应执行 `REVOKE ALL ON FUNCTION ... FROM PUBLIC;`，再按需 `GRANT EXECUTE` 给指定角色；
5. **禁止不安全的动态 SQL**：`SECURITY DEFINER` + 动态 SQL + 用户可控标识符是高风险组合；
6. **审计**：记录谁调用了敏感函数、修改了什么；必要时把函数调用封装在受控过程中。

> 提示：`SECURITY DEFINER` 不会自动阻止 SQL 注入；如果函数拼接用户输入，攻击者可能以函数所有者的权限执行任意 SQL。安全边界来自“固定的 SQL 结构 + 参数绑定 + 最小权限”，而不是 `SECURITY DEFINER` 本身。

### 18.9.2 权限与依赖管理

函数/过程的权限：

```text
-- 授予角色执行权限（示例角色 app_reader 需提前创建）
GRANT EXECUTE ON FUNCTION shop.plp_get_balance(int) TO app_reader;
GRANT EXECUTE ON PROCEDURE shop.plp_transfer(int, int, numeric) TO app_writer;

-- 修改所有者（需要相应角色和权限）
ALTER FUNCTION shop.plp_get_balance(int) OWNER TO app_owner;
```

依赖与删除：

- 函数可以依赖表、类型、其他函数、扩展对象；`DROP ... CASCADE` 会删除依赖对象，生产环境执行前应先用 `pg_depend` 或 `DROP ... RESTRICT` 检查影响范围；
- 被视图、触发器、索引表达式、生成列、其他函数引用的函数不能随意删除；
- `CREATE OR REPLACE FUNCTION` 适合修改函数体，但不要用它改变参数/返回类型；结构变更应通过迁移脚本 `DROP` + `CREATE`；
- 函数在索引表达式、生成列、分区键等位置使用时必须是 `IMMUTABLE`；错误的易变性声明会导致索引损坏或查询结果不一致。

### 18.9.3 性能建议

| 建议 | 说明 |
|------|------|
| 优先集合 SQL | 一条 `INSERT ... SELECT`、`UPDATE ... FROM`、`MERGE` 通常比逐行循环快得多 |
| 避免在循环中执行 SQL | 如果必须循环，尽量批量处理；不要在循环中逐行提交（过程内频繁 `COMMIT` 会增加事务开销） |
| 减少 `RAISE NOTICE` | 循环中的 `NOTICE` 会产生大量客户端消息；生产代码用 `DEBUG` 或移除 |
| 静态 SQL 优先 | PL/pgSQL 会缓存静态 SQL 的计划；`EXECUTE` 每次可能重新解析/规划 |
| 正确声明易变性 | 只读函数用 `STABLE`，纯计算用 `IMMUTABLE`，写数据用 `VOLATILE`；错误的 `IMMUTABLE` 会影响优化器 |
| 使用 `STRICT` | 参数为 `NULL` 时直接返回 `NULL`，避免无意义的函数体执行 |
| 合理设置 `COST`/`ROWS` | 返回集合的函数应设置 `ROWS` 估计，帮助优化器选择连接方式 |
| 避免 `SECURITY DEFINER` 滥用 | 权限提升函数应尽量小、固定 SQL、撤销 `PUBLIC` |
| 监控 | 用 `pg_stat_statements`、`auto_explain`、`EXPLAIN (ANALYZE, BUFFERS)` 定位慢函数调用和函数内 SQL |

`PARALLEL` 标记说明：

- `PARALLEL UNSAFE`：不能在并行查询中执行（有副作用/写数据/不安全）；
- `PARALLEL RESTRICTED`：只能在并行查询的 leader 进程中执行；
- `PARALLEL SAFE`：可以在并行 worker 中执行；
- 默认是 `UNSAFE`；不要给有副作用或依赖会话状态的函数标记 `SAFE`。

### 18.9.4 调试与诊断

常用手段：

- `RAISE NOTICE/DEBUG/INFO`：输出变量和分支信息；生产环境用 `DEBUG` 并配合 `client_min_messages`/`log_min_messages`；
- `GET STACKED DIAGNOSTICS`：获取 SQLSTATE、错误消息、DETAIL、HINT、CONTEXT；
- `ASSERT` + `plpgsql.check_asserts`：检查内部不变量；
- `plpgsql.extra_warnings`：例如 `SET plpgsql.extra_warnings = 'all';` 可提示可疑写法（以官方文档为准）；
- `plpgsql.variable_conflict`：控制变量/列名歧义时的行为（默认 `error`）；
- `pg_get_functiondef(oid)`：查看函数的完整定义；
- `\df+` / `\sf`：psql 下查看函数定义；
- `auto_explain`：记录函数内慢 SQL 的执行计划；
- `pg_stat_statements`：按规范化 SQL 统计调用次数、耗时、行数；
- `RAISE EXCEPTION` 的业务错误应带明确 `ERRCODE`，应用层按 SQLSTATE 分类处理（重试、提示、告警）。

### 18.9.5 版本与兼容性

| 特性 | 最低版本 | 说明 |
|------|----------|------|
| `DO` 匿名块 | PostgreSQL 9.0 | 执行一次性 PL/pgSQL 代码 |
| `ASSERT` | PostgreSQL 9.5 | 受 `plpgsql.check_asserts` 控制 |
| 过渡表（`REFERENCING ... TABLE`） | PostgreSQL 10 | 仅用于普通表的 `AFTER` 触发器 |
| `CREATE PROCEDURE`、`CALL`、过程内事务控制 | PostgreSQL 11 | 过程可执行 `COMMIT`/`ROLLBACK`（顶层 `CALL`） |
| 触发器 `EXECUTE FUNCTION` | PostgreSQL 11 | 旧写法 `EXECUTE PROCEDURE` 仍兼容 |
| `CREATE OR REPLACE TRIGGER` | PostgreSQL 14 | 替换触发器定义 |
| 本章目标版本 | PostgreSQL 19 | 所有示例在 PostgreSQL 19 上验证 |

PL/pgSQL 是 PostgreSQL 默认安装的过程语言；如果数据库被手工移除，可以用 `CREATE EXTENSION plpgsql;` 安装（需要相应权限）。不同版本在错误信息、计划选择和细节行为上可能有差异；跨版本部署前请用目标版本回归测试。

---

## 18.10 综合实战：`plp_checkout` 结算过程

下面的过程把“检查库存、检查余额、扣库存、扣款、写库存流水、写账户流水”封装成一个原子操作：

```mermaid
sequenceDiagram
    participant App as 应用
    participant Proc as plp_checkout
    participant Prod as plp_products
    participant Acct as plp_accounts
    participant Log as 流水表
    App->>Proc: CALL plp_checkout(2, 2, 2)
    Proc->>Prod: SELECT ... FOR UPDATE
    Proc->>Acct: SELECT ... FOR UPDATE
    Proc->>Proc: 检查库存与余额
    Proc->>Prod: UPDATE stock
    Proc->>Acct: UPDATE balance
    Proc->>Log: INSERT stock_log / ledger
    Proc-->>App: CALL 完成（或异常回滚）
```

```sql
CREATE PROCEDURE shop.plp_checkout(IN p_product_id int, IN p_qty int, IN p_account_id int)
LANGUAGE plpgsql AS $$
DECLARE
    v_stock int;
    v_price numeric(12,2);
    v_balance numeric(12,2);
    v_total numeric(12,2);
BEGIN
    IF p_qty <= 0 THEN
        RAISE EXCEPTION 'qty must be positive' USING ERRCODE = '22023';
    END IF;
    SELECT stock, price INTO v_stock, v_price
    FROM shop.plp_products
    WHERE product_id = p_product_id
    FOR UPDATE;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'product % not found', p_product_id USING ERRCODE = 'P0002';
    END IF;
    SELECT balance INTO v_balance
    FROM shop.plp_accounts
    WHERE account_id = p_account_id
    FOR UPDATE;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'account % not found', p_account_id USING ERRCODE = 'P0002';
    END IF;
    v_total := round(v_price * p_qty, 2);
    IF v_stock < p_qty THEN
        RAISE EXCEPTION 'insufficient stock: have %, need %', v_stock, p_qty USING ERRCODE = 'P0001';
    END IF;
    IF v_balance < v_total THEN
        RAISE EXCEPTION 'insufficient balance: have %, need %', v_balance, v_total USING ERRCODE = 'P0001';
    END IF;
    UPDATE shop.plp_products SET stock = stock - p_qty WHERE product_id = p_product_id;
    UPDATE shop.plp_accounts SET balance = balance - v_total WHERE account_id = p_account_id;
    INSERT INTO shop.plp_stock_log (product_id, delta, note)
    VALUES (p_product_id, -p_qty, 'checkout');
    INSERT INTO shop.plp_ledger (account_id, amount, note)
    VALUES (p_account_id, -v_total, format('checkout product %s x %s', p_product_id, p_qty));
END;
$$;

CALL shop.plp_checkout(2, 2, 2);
SELECT product_id, stock FROM shop.plp_products WHERE product_id = 2;
SELECT account_id, balance FROM shop.plp_accounts WHERE account_id = 2;
SELECT entry_id, account_id, amount, note FROM shop.plp_ledger ORDER BY entry_id;
SELECT log_id, product_id, delta, note FROM shop.plp_stock_log ORDER BY log_id;
```

```text
CALL
 product_id | stock 
------------+-------
          2 |    23
(1 row)

 account_id | balance 
------------+---------
          2 |  882.00
(1 row)

 entry_id | account_id | amount  |          note          
----------+------------+---------+------------------------
        1 |          1 | -100.00 | transfer out
        2 |          2 |  100.00 | transfer in
        3 |          2 | -218.00 | checkout product 2 x 2
(3 rows)

 log_id | product_id | delta |   note   
--------+------------+-------+----------
      1 |          1 |    -3 | sale
      2 |          2 |    -2 | checkout
(2 rows)
```

失败场景一：余额不足：

```sql
CALL shop.plp_checkout(2, 10, 3);
SELECT account_id, balance FROM shop.plp_accounts WHERE account_id = 3;
SELECT product_id, stock FROM shop.plp_products WHERE product_id = 2;
```

```text
ERROR:  insufficient balance: have 500.00, need 1090.00
CONTEXT:  PL/pgSQL function plp_checkout(integer,integer,integer) line 30 at RAISE
 account_id | balance 
------------+---------
          3 |  500.00
(1 row)

 product_id | stock 
------------+-------
          2 |    23
(1 row)
```

失败场景二：库存不足：

```sql
CALL shop.plp_checkout(2, 100, 2);
SELECT product_id, stock FROM shop.plp_products WHERE product_id = 2;
SELECT count(*) AS stock_log_rows FROM shop.plp_stock_log;
```

```text
ERROR:  insufficient stock: have 23, need 100
CONTEXT:  PL/pgSQL function plp_checkout(integer,integer,integer) line 27 at RAISE
 product_id | stock 
------------+-------
          2 |    23
(1 row)

 stock_log_rows 
----------------
              2
(1 row)
```

分析：

- **原子性**：过程没有显式 `COMMIT`，整个 `CALL` 在一个事务中；任何检查失败都会回滚所有修改；
- **锁顺序**：先锁商品行，再锁账户行；如果多个过程都按“商品 → 账户”的顺序加锁，可以减少死锁；如果业务同时存在“账户 → 商品”的流程，需要统一顺序或使用 `SELECT ... FOR UPDATE` 的排序策略；
- **`FOR UPDATE`**：锁定读取行，防止并发超卖/透支；在 `READ COMMITTED` 下，等待锁后会重新检查行；
- **检查与约束双保险**：过程检查库存/余额，表上的 `CHECK` 约束也提供最后一道防线；
- **触发器**：`UPDATE plp_products` 会触发审计触发器，写入 `plp_audit`；这是业务事务的一部分；
- **异常**：`RAISE EXCEPTION` 中止当前事务，应用层根据 SQLSTATE 和错误消息提示用户；
- **性能**：如果一次结算多件商品，可以在一次查询中锁定多行并按固定顺序处理；避免在循环中逐行 `COMMIT`，除非确实需要分批提交。

---

## 18.11 小结

- PL/pgSQL 适合需要变量、流程控制、异常处理和动态 SQL 的服务器端逻辑；简单表达式优先用 SQL 函数或视图；
- 函数返回值/结果集，过程用 `CALL` 调用并可在顶层执行事务控制；事务控制不能在函数中执行；
- 变量声明、`SELECT INTO`、`PERFORM`、`FOUND`、`GET DIAGNOSTICS` 是 PL/pgSQL 的基本工具；`EXECUTE` 后要用 `ROW_COUNT`，不要依赖 `FOUND`；
- 游标适合逐行处理，但要优先考虑集合 SQL；`FOR ... IN SELECT` 是隐式游标，显式游标要记得关闭；
- `EXCEPTION` 块是子事务：块内修改回滚，序列不回滚；`RAISE` 使用明确的 SQLSTATE 和 `USING` 选项；`ASSERT` 用于内部不变量；
- 动态 SQL 用 `format('%I')` 处理标识符、`USING` 绑定值；不要拼接用户输入，`SECURITY DEFINER` 函数要固定 `search_path` 并撤销 `PUBLIC` 权限；
- 触发器适合审计、自动更新字段和一致性检查；控制复杂度，注意触发顺序、权限、递归和性能；
- 所有数据库端代码都应有测试、迁移脚本和回滚/清理方案；在生产环境先用 `EXPLAIN`、`pg_stat_statements` 和并发测试验证。

---

## 18.12 练习

1. 编写一个 SQL 函数 `shop.plp_exercise_account_count(p_min numeric) RETURNS bigint`，返回余额不低于 `p_min` 的账户数量，并查询余额不低于 800 的账户数。
2. 说明函数和存储过程的三点区别，以及什么情况下应该使用存储过程。
3. 编写一个 PL/pgSQL 函数 `shop.plp_exercise_safe_int(p_text text) RETURNS int`，把字符串转换为整数；如果格式非法，捕获 `invalid_text_representation` 并返回 `NULL`。测试 `'42'` 和 `'abc'`。
4. 比较游标逐行更新和一条 `UPDATE ... WHERE` 的性能与适用场景。
5. `BEFORE` 行触发器和 `AFTER` 行触发器的返回值分别有什么作用？语句级触发器能修改 `NEW` 吗？
6. 在动态 SQL 中，`%I`、`%L` 和 `USING` 分别用于什么？为什么不能把用户输入直接拼进 SQL 字符串？

### 参考答案

**1.** 可以使用 `LANGUAGE sql` 或 PL/pgSQL。这里用 SQL 函数：

```sql
CREATE FUNCTION shop.plp_exercise_account_count(p_min numeric) RETURNS bigint
LANGUAGE sql STABLE AS $$
    SELECT count(*) FROM shop.plp_accounts WHERE balance >= p_min
$$;

SELECT shop.plp_exercise_account_count(800) AS accounts_ge_800;
```

```text
 accounts_ge_800 
-----------------
               2
(1 row)
```

**2.** 主要区别：

- 函数必须有返回值（标量、行或集合），可以在 `SELECT`、`FROM`、表达式中使用；过程没有返回值（可用 `OUT` 参数），通过 `CALL` 调用，不能用于 SQL 表达式；
- 函数不能执行事务控制（`COMMIT`/`ROLLBACK`）；过程在顶层 `CALL` 中可以控制事务；
- 函数通常用于计算、查询封装；过程适合批处理、数据迁移、需要分段提交的运维任务。

需要显式事务控制、批量提交或过程式编排时使用存储过程；需要返回结果集或在查询中组合时使用函数。

**3.** 捕获 `invalid_text_representation`：

```sql
CREATE FUNCTION shop.plp_exercise_safe_int(p_text text) RETURNS int
LANGUAGE plpgsql IMMUTABLE AS $$
BEGIN
    RETURN p_text::int;
EXCEPTION
    WHEN invalid_text_representation THEN
        RETURN NULL;
END;
$$;

SELECT shop.plp_exercise_safe_int('42') AS valid_int,
       shop.plp_exercise_safe_int('abc') AS invalid_int;
```

```text
 valid_int | invalid_int 
-----------+-------------
        42 |            
(1 row)
```

**4.** 如果只是按条件更新一批行，一条 `UPDATE ... WHERE` 通常更快、更简洁，优化器可以选择批量执行计划，锁和 WAL 开销也更可控。游标逐行更新适合每行需要复杂过程逻辑、调用其他函数或逐行处理顺序有严格要求的场景；但要注意逐行开销、锁持有时间和事务大小。能用集合 SQL 表达的，优先集合 SQL。

**5.** `BEFORE` 行触发器返回 `NEW` 时，返回修改后的行并继续执行；返回 `NULL` 时跳过该行的 INSERT/UPDATE/DELETE（DELETE 返回 `OLD` 可跳过删除）。`AFTER` 行触发器的返回值被忽略，不能通过修改 `NEW` 改变已经写入的行。语句级触发器没有 `OLD`/`NEW`，返回值也被忽略。

**6.** `%I` 用于安全引用 SQL 标识符（表名、列名、schema 名）；`%L` 用于安全引用 SQL 字面量（字符串值）；`USING` 用于把值作为参数绑定到 `EXECUTE` 的占位符（`$1`、`$2`）。用户输入直接拼接会改变 SQL 结构，造成 SQL 注入；值应使用 `USING`，无法参数化的标识符应使用白名单或 `regclass`/`format('%I')` 并严格校验。

---

## 18.13 清理

练习完成后，删除本章创建的表、函数和过程，并验证没有残留的 `plp_` 对象：

```sql
DROP TABLE IF EXISTS shop.plp_audit, shop.plp_stock_log, shop.plp_ledger, shop.plp_products, shop.plp_accounts CASCADE;

DROP FUNCTION IF EXISTS
    shop.plp_add(int, int),
    shop.plp_add_plpgsql(int, int),
    shop.plp_apply_discount(numeric, numeric),
    shop.plp_variadic_sum(VARIADIC int[]),
    shop.plp_accounts_above(numeric),
    shop.plp_account_summary(int, OUT text, OUT numeric),
    shop.plp_product_label(int),
    shop.plp_update_stock(int, int),
    shop.plp_control_demo(int),
    shop.plp_cursor_demo(numeric),
    shop.plp_cursor_bound(numeric),
    shop.plp_for_query(numeric),
    shop.plp_cursor_update(int, int),
    shop.plp_safe_divide(numeric, numeric),
    shop.plp_error_info(),
    shop.plp_raise_demo(int),
    shop.plp_exception_subxact(),
    shop.plp_assert_demo(int),
    shop.plp_count_table(regclass),
    shop.plp_products_between(numeric, numeric),
    shop.plp_dynamic_update_price(regclass, int, numeric),
    shop.plp_audit_fn(),
    shop.plp_products_before_update(),
    shop.plp_get_balance(int),
    shop.plp_exercise_account_count(numeric),
    shop.plp_exercise_safe_int(text)
CASCADE;

DROP PROCEDURE IF EXISTS
    shop.plp_transfer(int, int, numeric),
    shop.plp_batch_insert(int),
    shop.plp_sell(int, int),
    shop.plp_checkout(int, int, int)
CASCADE;

SELECT count(*) AS remaining_routines
FROM pg_proc
WHERE pronamespace = 'shop'::regnamespace
  AND proname LIKE 'plp\_%' ESCAPE '\';

SELECT count(*) AS remaining_tables
FROM pg_class
WHERE relnamespace = 'shop'::regnamespace
  AND relname LIKE 'plp\_%';
```

```text
 remaining_routines 
--------------------
                  0
(1 row)

 remaining_tables 
------------------
                0
(1 row)
```
