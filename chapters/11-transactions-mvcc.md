# 第 11 章 事务、MVCC 与并发控制

数据库不是“一次只服务一个用户”的程序。即使只有一条 `UPDATE` 语句，生产环境里也可能同时有几十个连接在读写同一张表。事务、MVCC 和锁共同回答三个问题：

1. 一组 SQL 如何作为一个不可分割的整体执行？
2. 一个事务看到的是哪个时刻的数据？
3. 当多个事务写同一行、同一张表，或者读写相互依赖时，数据库如何保证结果仍然正确？

本章从最基础的事务控制讲起，逐步深入到 MVCC 快照、四种隔离级别、丢失更新、显式锁、死锁、应用层重试、VACUUM 与事务 ID 回卷。每一条可执行示例都在 PostgreSQL 19.0 上实际运行过；并发示例需要两个 `psql` 会话，书中用“会话 A / 会话 B”标注。

> **版本说明**
>
> - 本章以 PostgreSQL 19.0 为准，所有可执行示例均在 PG19.0 上验证。
> - `xid8` 以及 `pg_current_xact_id()`、`pg_current_snapshot()` 自 PostgreSQL 13 起支持；PG12 及更早版本可使用 `txid_current()`、`txid_current_snapshot()`。
> - `transaction_timeout` 自 PostgreSQL 17 起支持；旧版本没有这个参数。
> - `REPACK` 和 `pg_stat_progress_repack` 自 PostgreSQL 19 起支持；PG18 及更早版本执行 `REPACK` 会报语法错误。
> - `pg_stat_progress_vacuum` 的列、autovacuum 的默认值在不同大版本间可能有差异，使用旧版本时请以对应版本文档为准。

本章继续使用 `shop` 模式。为了不与其他章节互相干扰，所有演示对象都使用 `tx_` 前缀。请先确认已经按第 1 章创建了 `shop` 模式：

```sql
CREATE SCHEMA IF NOT EXISTS shop;
```

---

## 11.1 事务基础

### 11.1.1 为什么需要事务：一个转账例子

假设账户 1 要向账户 2 转账 100 元，业务上至少需要两条 SQL：

```sql
UPDATE shop.tx_accounts SET balance = balance - 100 WHERE account_id = 1;
UPDATE shop.tx_accounts SET balance = balance + 100 WHERE account_id = 2;
```

如果第一条执行成功，第二条因为连接断开、约束冲突或服务器重启而没有执行，账户 1 就凭空少了 100 元。如果两条都执行，但在两条之间查询账户总额，会看到一个“钱变少了”的中间状态。事务把这两条语句（以及可能存在的流水记录）打包成一个原子单元：要么全部提交，要么全部回滚。

事务的四个经典性质通常称为 ACID：

| 性质 | 含义 | 在转账例子中的体现 |
|------|------|--------------------|
| 原子性（Atomicity） | 事务中的操作要么全部生效，要么全部不生效 | 扣款和入账不会只成功一半 |
| 一致性（Consistency） | 事务把数据库从一个合法状态带到另一个合法状态 | 账户余额不能为负、外键必须有效 |
| 隔离性（Isolation） | 并发事务之间互不干扰到隔离级别要求的程度 | 另一个事务不会看到未提交的扣款 |
| 持久性（Durability） | 一旦提交，即使随后崩溃，结果也不会丢失 | `COMMIT` 返回后数据已写入 WAL 并刷盘 |

PostgreSQL 的 ACID 实现有几个值得记住的特点：

- **一致性不全是数据库的责任**。`CHECK`、`NOT NULL`、`UNIQUE`、外键和触发器能拦住一部分非法状态；“同一时刻至少一名医生值班”“库存不能超卖”这类跨行、跨表的不变量，需要应用配合锁、约束或 `SERIALIZABLE` 隔离级别。
- **PostgreSQL 支持事务性 DDL**。`CREATE TABLE`、`ALTER TABLE`、`DROP TABLE`、`TRUNCATE` 都可以放在事务里回滚。这是 PostgreSQL 相对一些数据库的重要优势，迁移脚本因此可以更安全地测试和回滚。但 DDL 往往会取重量级锁，长事务中的 DDL 可能阻塞大量读写。
- **持久性受 `synchronous_commit` 等配置影响**。默认 `synchronous_commit = on`，提交会等待 WAL 刷盘；把它关掉可以换取吞吐，但崩溃时可能丢失最近提交的事务。生产环境不要在没有评估的情况下修改它。

### 11.1.2 事务控制语句与演示表

PostgreSQL 的事务控制语句如下：

| 语句 | 作用 |
|------|------|
| `BEGIN [WORK \| TRANSACTION]`、`START TRANSACTION` | 开始一个显式事务 |
| `COMMIT [WORK \| TRANSACTION]`、`END` | 提交当前事务 |
| `ROLLBACK [WORK \| TRANSACTION]`、`ABORT` | 回滚当前事务 |
| `SAVEPOINT name` | 在当前事务中设置保存点 |
| `RELEASE [SAVEPOINT] name` | 释放保存点及其后的保存点，但保留之前的工作 |
| `ROLLBACK TO [SAVEPOINT] name` | 回滚到保存点，保留该保存点本身 |
| `SET TRANSACTION ...` | 设置当前事务的隔离级别、只读/读写、可延迟性 |
| `SET CONSTRAINTS ...` | 设置当前事务中约束的检查时机 |

`BEGIN` 还可以直接带事务特征，例如：

```sql
BEGIN ISOLATION LEVEL REPEATABLE READ READ ONLY;
-- ...
COMMIT;
```

在 `psql` 中，如果没有显式执行 `BEGIN`，每条 SQL 语句默认单独构成一个事务并自动提交。`BEGIN` 之后，后续语句一直属于同一个事务，直到 `COMMIT` 或 `ROLLBACK`。

先创建本章的演示表并插入初始数据。下面这段脚本会删除并重建所有 `tx_` 演示表，因此可以反复执行来恢复初始状态：

```sql
DROP TABLE IF EXISTS
    shop.tx_payment_requests,
    shop.tx_transfers,
    shop.tx_accounts,
    shop.tx_doctors,
    shop.tx_counters,
    shop.tx_jobs,
    shop.tx_versioned,
    shop.tx_constraint_demo,
    shop.tx_vacuum_demo
CASCADE;

CREATE TABLE shop.tx_accounts (
    account_id integer PRIMARY KEY,
    owner      text NOT NULL,
    balance    numeric(12,2) NOT NULL CHECK (balance >= 0)
);

INSERT INTO shop.tx_accounts VALUES
    (1, 'Alice', 1000.00),
    (2, 'Bob',   1000.00),
    (3, 'Carol',  500.00);

CREATE TABLE shop.tx_transfers (
    transfer_id bigserial PRIMARY KEY,
    from_account integer NOT NULL REFERENCES shop.tx_accounts(account_id),
    to_account   integer NOT NULL REFERENCES shop.tx_accounts(account_id),
    amount       numeric(12,2) NOT NULL CHECK (amount > 0),
    created_at   timestamptz NOT NULL DEFAULT now(),
    CHECK (from_account <> to_account)
);

CREATE TABLE shop.tx_doctors (
    doctor_id integer PRIMARY KEY,
    name      text NOT NULL,
    on_call   boolean NOT NULL
);

INSERT INTO shop.tx_doctors VALUES
    (1, '张医生', true),
    (2, '李医生', true);

CREATE TABLE shop.tx_counters (
    id integer PRIMARY KEY,
    n  integer NOT NULL
);

INSERT INTO shop.tx_counters VALUES (1, 0);

CREATE TABLE shop.tx_jobs (
    job_id     integer PRIMARY KEY,
    status     text NOT NULL CHECK (status IN ('queued', 'running', 'done')),
    worker     text,
    updated_at timestamptz NOT NULL DEFAULT now()
);

INSERT INTO shop.tx_jobs (job_id, status) VALUES
    (1, 'queued'), (2, 'queued'), (3, 'queued');

CREATE TABLE shop.tx_versioned (
    doc_id  integer PRIMARY KEY,
    title   text NOT NULL,
    version integer NOT NULL DEFAULT 1
);

INSERT INTO shop.tx_versioned VALUES (1, '并发编程', 1);

CREATE TABLE shop.tx_constraint_demo (
    id integer PRIMARY KEY,
    code text UNIQUE DEFERRABLE INITIALLY IMMEDIATE
);

INSERT INTO shop.tx_constraint_demo VALUES (1, 'A'), (2, 'B');

CREATE TABLE shop.tx_payment_requests (
    request_id text PRIMARY KEY,
    account_id integer NOT NULL REFERENCES shop.tx_accounts(account_id),
    amount     numeric(12,2) NOT NULL CHECK (amount > 0),
    created_at timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE shop.tx_vacuum_demo (
    id integer PRIMARY KEY,
    payload text
) WITH (autovacuum_enabled = false);

INSERT INTO shop.tx_vacuum_demo
SELECT g, repeat('x', 200) FROM generate_series(1, 5000) AS g;

DELETE FROM shop.tx_vacuum_demo WHERE id % 2 = 0;
ANALYZE shop.tx_vacuum_demo;
```

这些表在后面的章节中各司其职：

| 表 | 用途 |
|----|------|
| `tx_accounts` | 转账、余额检查、并发读写 |
| `tx_transfers` | 转账流水，`bigserial` 主键也用于演示序列不回滚 |
| `tx_doctors` | 写偏斜（write skew）与 Serializable 示例 |
| `tx_counters` | 丢失更新与原子自增 |
| `tx_jobs` | 行锁、`SKIP LOCKED` 与任务队列 |
| `tx_versioned` | 乐观锁 |
| `tx_constraint_demo` | 可延迟唯一约束 |
| `tx_payment_requests` | 幂等请求 |
| `tx_vacuum_demo` | VACUUM、死元组与自动清理 |

`tx_vacuum_demo` 特意关闭了 autovacuum，插入了 5000 行，再删除其中 2500 行。此时表里既有 2500 个活元组，也有 2500 个死元组，方便在第 11.8 节观察 VACUUM 的效果。

#### 保存点示例

保存点允许在一个事务内部部分回滚。执行：

```sql
BEGIN;
UPDATE shop.tx_accounts SET balance = balance - 100 WHERE account_id = 1;
SAVEPOINT after_debit;
UPDATE shop.tx_accounts SET balance = balance - 100 WHERE account_id = 2;
ROLLBACK TO SAVEPOINT after_debit;
SELECT account_id, balance
FROM shop.tx_accounts
WHERE account_id IN (1, 2)
ORDER BY account_id;
COMMIT;
```

输出：

```text
BEGIN
UPDATE 1
SAVEPOINT
UPDATE 1
ROLLBACK
 account_id | balance
------------+---------
          1 |  900.00
          2 | 1000.00
(2 rows)

COMMIT
```

`ROLLBACK TO SAVEPOINT after_debit` 只撤销保存点之后对账户 2 的扣款，账户 1 的扣款仍然保留，随后 `COMMIT` 把它持久化。为了不影响后续示例，立即把账户 1 恢复为 1000：

```sql
UPDATE shop.tx_accounts SET balance = 1000 WHERE account_id = 1;
```

输出：

```text
UPDATE 1
```

保存点的几个细节：

- 保存点名称在同一个事务中后设置的同名保存点会覆盖先前的同名保存点。
- `ROLLBACK TO SAVEPOINT s` 会保留保存点 `s`，之后还可以再次回滚到它；`RELEASE SAVEPOINT s` 会销毁它，之后再回滚到 `s` 会报错。
- 保存点不是“嵌套事务”。外层事务提交时，内层保存点中保留的修改才会一起提交；外层回滚时，所有保存点中的修改都会消失。
- 保存点本身也有开销；不要在循环里创建成千上万个保存点。

### 11.1.3 错误、aborted 状态与 DDL 的事务性

事务中的一条语句报错后，PostgreSQL 不会自动忽略错误继续执行，而是把当前事务标记为 aborted。此时除了 `ROLLBACK`、`ROLLBACK TO SAVEPOINT` 等少数语句，其他命令都会被拒绝：

```sql
BEGIN;
SELECT 1 / 0;
SELECT 1;
ROLLBACK;
```

输出：

```text
BEGIN
ERROR:  division by zero
ERROR:  current transaction is aborted, commands ignored until end of transaction block
ROLLBACK
```

错误 `current transaction is aborted, commands ignored until end of transaction block` 的 SQLSTATE 是 `25P02`。此时即使执行 `COMMIT`，PostgreSQL 也只会回滚并返回 `ROLLBACK`，不会提交已经执行的部分。应用遇到 `25P02` 时应当回滚整个事务，而不是继续发送 SQL。

如果使用了保存点，可以只回滚到出错前的保存点，然后继续事务：

```sql
BEGIN;
SAVEPOINT s1;
SELECT 1 / 0;
ROLLBACK TO SAVEPOINT s1;
SELECT 'recovered' AS status;
COMMIT;
```

输出：

```text
BEGIN
SAVEPOINT
ERROR:  division by zero
ROLLBACK
 status
-----------
 recovered
(1 row)

COMMIT
```

`psql` 的 `ON_ERROR_ROLLBACK` 变量可以模拟这种自动保存点行为：`\set ON_ERROR_ROLLBACK on` 后，每条语句前会自动设置保存点，语句失败时回滚到该保存点。但这只影响 `psql` 客户端，不是数据库服务端的事务语义；应用代码不能依赖它。

PostgreSQL 的 DDL 可以回滚：

```sql
BEGIN;
CREATE TABLE shop.tx_ddl_demo (id integer PRIMARY KEY);
INSERT INTO shop.tx_ddl_demo VALUES (1);
ROLLBACK;

SELECT to_regclass('shop.tx_ddl_demo') AS table_exists;
```

输出：

```text
BEGIN
CREATE TABLE
INSERT 0 1
ROLLBACK
 table_exists
--------------

(1 row)
```

`to_regclass` 返回 `NULL`，说明表在回滚后不存在。`TRUNCATE` 同样可以回滚：

```sql
BEGIN;
TRUNCATE TABLE shop.tx_jobs;
SELECT count(*) AS jobs_inside_tx FROM shop.tx_jobs;
ROLLBACK;
SELECT count(*) AS jobs_after_rollback FROM shop.tx_jobs;
```

输出：

```text
BEGIN
TRUNCATE TABLE
 jobs_inside_tx
----------------
              0
(1 row)

ROLLBACK
 jobs_after_rollback
---------------------
                   3
(1 row)
```

并非所有命令都能在事务块中执行。例如：

```sql
BEGIN;
VACUUM shop.tx_jobs;
ROLLBACK;
```

输出：

```text
BEGIN
ERROR:  VACUUM cannot run inside a transaction block
ROLLBACK
```

`CREATE INDEX CONCURRENTLY` 也有同样的限制：

```sql
BEGIN;
CREATE INDEX CONCURRENTLY tx_jobs_status_idx ON shop.tx_jobs (status);
ROLLBACK;
```

输出：

```text
BEGIN
ERROR:  CREATE INDEX CONCURRENTLY cannot run inside a transaction block
ROLLBACK
```

`CREATE DATABASE`、`DROP DATABASE`、`REINDEX ... CONCURRENTLY` 等命令也不能在事务块中执行。完整列表以官方文档中每条命令的“是否可在事务块中运行”说明为准。一个常见的坑是：在 `psql` 里用单个 `-c` 参数一次发送多条语句，例如 `psql -c "VACUUM shop.tx_jobs; SELECT count(*) FROM shop.tx_jobs;"`。`psql` 会把整个字符串当作一个隐式事务块，于是 `VACUUM` 报错；需要把 `VACUUM` 单独放在一个 `-c` 或交互式会话中执行。

### 11.1.4 只读事务、隔离级别设置与延迟约束

#### 只读事务

`BEGIN READ ONLY` 或 `SET TRANSACTION READ ONLY` 声明事务只读。它适合报表、备份校验、防止误写：

```sql
BEGIN READ ONLY;
UPDATE shop.tx_accounts SET balance = balance - 1 WHERE account_id = 1;
ROLLBACK;
```

输出：

```text
BEGIN
ERROR:  cannot execute UPDATE in a read-only transaction
ROLLBACK
```

只读事务中，`INSERT`、`UPDATE`、`DELETE`、`MERGE`、`TRUNCATE`、`CREATE`、`ALTER`、`DROP` 等写操作都会被拒绝。`nextval()` 这类会修改序列状态的函数也不行：

```sql
BEGIN READ ONLY;
SELECT nextval('shop.tx_transfers_transfer_id_seq');
ROLLBACK;
```

输出：

```text
BEGIN
ERROR:  cannot execute nextval() in a read-only transaction
ROLLBACK
```

只读事务仍然可以读取序列当前值（`currval()`、`lastval()` 的行为取决于会话是否调用过 `nextval`），也可以使用临时表；但不要依赖只读事务来防御所有副作用，函数内部的写操作同样受只读限制约束。

#### 查看和设置隔离级别

查看当前会话默认隔离级别和当前事务隔离级别：

```sql
SHOW default_transaction_isolation;
SHOW transaction_isolation;
```

输出：

```text
 default_transaction_isolation
-------------------------------
 read committed
(1 row)

 transaction_isolation
-----------------------
 read committed
(1 row)

```

在事务开始时指定隔离级别：

```sql
BEGIN ISOLATION LEVEL REPEATABLE READ;
SHOW transaction_isolation;
COMMIT;
```

输出：

```text
BEGIN
 transaction_isolation
-----------------------
 repeatable read
(1 row)

COMMIT
```

也可以用 `SET TRANSACTION` 在事务内设置，但必须在第一条查询之前执行：

```sql
BEGIN;
SET TRANSACTION ISOLATION LEVEL SERIALIZABLE;
SHOW transaction_isolation;
COMMIT;
```

输出：

```text
BEGIN
SET
 transaction_isolation
-----------------------
 serializable
(1 row)

COMMIT
```

如果事务中已经执行过查询，再设置隔离级别会失败：

```sql
BEGIN;
SELECT 1;
SET TRANSACTION ISOLATION LEVEL SERIALIZABLE;
ROLLBACK;
```

输出：

```text
BEGIN
 ?column?
----------
        1
(1 row)

ERROR:  SET TRANSACTION ISOLATION LEVEL must be called before any query
ROLLBACK
```

`SET SESSION CHARACTERISTICS AS TRANSACTION ISOLATION LEVEL ...` 可以修改当前会话后续事务的默认隔离级别：

```sql
SET SESSION CHARACTERISTICS AS TRANSACTION ISOLATION LEVEL REPEATABLE READ;
SHOW transaction_isolation;
BEGIN;
SHOW transaction_isolation;
COMMIT;
```

输出：

```text
SET
 transaction_isolation
-----------------------
 repeatable read
(1 row)

BEGIN
 transaction_isolation
-----------------------
 repeatable read
(1 row)

COMMIT
```

注意 `SHOW transaction_isolation` 在事务外显示的是会话默认值；进入事务后显示该事务实际使用的级别。要恢复默认值，执行：

```sql
SET SESSION CHARACTERISTICS AS TRANSACTION ISOLATION LEVEL READ COMMITTED;
```

没有 `RESET SESSION CHARACTERISTICS` 这种写法；`RESET` 只能重置单个配置参数，例如 `RESET default_transaction_isolation`。数据库级默认值可以用 `ALTER DATABASE ... SET default_transaction_isolation = ...` 设置，角色级可以用 `ALTER ROLE ... SET`；生产环境通常保持默认的 `read committed`，只在特定事务中显式提升隔离级别。

#### 延迟约束

`DEFERRABLE` 约束可以推迟到事务提交时再检查。创建表时 `INITIALLY IMMEDIATE` 表示默认立即检查，但仍可在事务中用 `SET CONSTRAINTS` 推迟：

```sql
UPDATE shop.tx_constraint_demo SET code = 'B' WHERE id = 1;
```

输出：

```text
ERROR:  duplicate key value violates unique constraint "tx_constraint_demo_code_key"
DETAIL:  Key (code)=(B) already exists.
```

如果希望交换两行的唯一值，直接逐条更新会撞上唯一约束；把约束延迟到提交时，交换就可以完成：

```sql
BEGIN;
SET CONSTRAINTS ALL DEFERRED;
UPDATE shop.tx_constraint_demo SET code = 'B' WHERE id = 1;
UPDATE shop.tx_constraint_demo SET code = 'A' WHERE id = 2;
COMMIT;
SELECT * FROM shop.tx_constraint_demo ORDER BY id;
```

输出：

```text
BEGIN
SET CONSTRAINTS
UPDATE 1
UPDATE 1
COMMIT
 id | code
----+------
  1 | B
  2 | A
(2 rows)
```

延迟约束的规则：

- 只有声明为 `DEFERRABLE` 的约束才能延迟；`CHECK` 和 `NOT NULL` 不是可延迟约束，`UNIQUE`、`PRIMARY KEY`、`FOREIGN KEY`、`EXCLUDE` 可以是可延迟的。
- `SET CONSTRAINTS ALL DEFERRED` 只影响当前事务；`SET CONSTRAINTS ALL IMMEDIATE` 可以把已延迟的约束立即检查。
- 如果创建约束时写成 `DEFERRABLE INITIALLY DEFERRED`，那么事务中默认就是延迟的，直到提交才检查。
- 延迟检查并不意味着约束可以永久违反；提交时仍然必须满足，否则整个事务回滚。
- 延迟约束适合“交换唯一值”“批量导入临时重复键”等场景；不要用它来掩盖真正的数据错误。

### 11.1.5 事务边界与自动提交

在 PostgreSQL 中，事务边界由客户端驱动和 SQL 共同决定：

- 在 `psql` 中，默认 autocommit 开启，每条语句自动提交；`BEGIN` 开启显式事务后，直到 `COMMIT`/`ROLLBACK` 才结束。
- 许多驱动（如 JDBC、psycopg）默认关闭 autocommit，第一条语句隐式开启事务；需要显式 `commit()` 或 `rollback()`。也有驱动支持 autocommit 模式。
- `psql` 的单个 `-c "stmt1; stmt2"` 会作为一个简单查询字符串发送，服务端将其视为一个隐式事务块；这也是一些命令（如 `VACUUM`）在 `-c` 中失败的原因。
- `BEGIN` 不能在已经处于事务中时嵌套开启新事务；PostgreSQL 只会给出警告并保持当前事务。需要嵌套语义时使用保存点。

一个实用的习惯是：**让事务尽可能短**。事务从 `BEGIN` 开始就持有快照、可能持有行锁和表锁，并阻止 VACUUM 清理旧版本。不要在事务中等待用户输入、调用外部 HTTP 接口或做长时间计算；这些操作会让锁等待、死锁和表膨胀的风险成倍增加。

---

## 11.2 MVCC 与快照

### 11.2.1 多版本并发控制：读不阻塞写

PostgreSQL 使用多版本并发控制（Multiversion Concurrency Control，MVCC）来处理读写并发。核心思想是：**更新一行不会原地覆盖旧数据，而是生成一个新版本；删除一行也不会立刻擦除，而是把旧版本标记为不可见。** 每个事务根据自己看到的快照判断哪个版本可见。

因此：

- 普通 `SELECT` 不会给行加锁，也不会阻塞 `UPDATE`/`DELETE`；
- `UPDATE`/`DELETE` 不会阻塞普通 `SELECT`，因为查询可以读取旧版本；
- 两个事务修改同一行时，后写者需要等待先写者提交或回滚；这是写-写冲突，由行锁解决；
- 旧版本不会立即消失，需要 VACUUM 清理。

下面用两个会话观察“读不阻塞写、写不阻塞读”。会话 A 修改账户 1 但不提交：

```sql
-- 会话 A
BEGIN;
UPDATE shop.tx_accounts SET balance = balance + 100 WHERE account_id = 1;
SELECT balance FROM shop.tx_accounts WHERE account_id = 1;
```

会话 A 输出：

```text
BEGIN
UPDATE 1
 balance
---------
 1100.00
(1 row)
```

在会话 A 提交前，会话 B 查询同一行：

```sql
-- 会话 B
SELECT balance FROM shop.tx_accounts WHERE account_id = 1;
```

会话 B 输出：

```text
 balance
---------
 1000.00
(1 row)
```

会话 B 没有阻塞，也没有看到会话 A 未提交的 1100，而是读到了旧版本 1000。随后会话 A 回滚：

```sql
-- 会话 A
ROLLBACK;
```

会话 B 再次查询仍然是 1000。这就是 MVCC 的“读不阻塞写、写不阻塞读”：读操作看到的是快照中的版本，不需要等待写事务结束。

注意，`UPDATE` 同一行时后写者会阻塞。例如会话 A 持有账户 1 的行锁，会话 B 执行 `UPDATE ... WHERE account_id = 1` 会等待 A 提交或回滚。行锁与 MVCC 是配合关系：MVCC 解决读-写并发，行锁解决写-写冲突。

### 11.2.2 系统列 xmin、xmax 与 ctid

PostgreSQL 的每个表都隐藏着几个系统列。最常用的是 `xmin`、`xmax` 和 `ctid`：

| 系统列 | 类型 | 含义 | 注意事项 |
|--------|------|------|----------|
| `xmin` | `xid` | 插入该行版本的事务 ID | 不是提交时间，也不能用来判断事务先后顺序 |
| `xmax` | `xid` | 删除或更新该行版本的事务 ID；没有则为 0 | 非零不一定代表行已删除；删除事务可能回滚 |
| `ctid` | `tid` | 行版本的物理位置 `(块号, 行偏移)` | 更新、VACUUM FULL、CLUSTER 后都会变化，不能当主键 |
| `tableoid` | `oid` | 行所属表的 OID | 在分区表/继承查询中可用来判断来源表 |

观察一次更新前后的系统列：

```sql
BEGIN;
SELECT account_id, balance, xmin, xmax, ctid
FROM shop.tx_accounts
WHERE account_id = 1;

UPDATE shop.tx_accounts SET balance = balance + 1 WHERE account_id = 1;

SELECT account_id, balance, xmin, xmax, ctid
FROM shop.tx_accounts
WHERE account_id = 1;

ROLLBACK;

SELECT account_id, balance, xmin, xmax, ctid
FROM shop.tx_accounts
WHERE account_id = 1;
```

一次运行的输出（`xmin`、`xmax`、`ctid` 的具体数值会随执行历史变化）：

```text
BEGIN
 account_id | balance | xmin | xmax | ctid
------------+---------+------+------+-------
          1 | 1000.00 | 1008 |    0 | (0,25)
(1 row)

UPDATE 1
 account_id | balance | xmin | xmax | ctid
------------+---------+------+------+-------
          1 | 1001.00 | 1009 |    0 | (0,26)
(1 row)

ROLLBACK
 account_id | balance | xmin | xmax | ctid
------------+---------+------+------+-------
          1 | 1000.00 | 1008 | 1009 | (0,25)
(1 row)
```

这个例子包含三个重要现象：

1. 更新前，行版本由事务 1008 插入，`xmin = 1008`，`xmax = 0`，位置是 `(0,25)`。
2. `UPDATE` 生成了新版本：`xmin = 1009`，`ctid = (0,26)`，旧版本被标记为 `xmax = 1009`。虽然事务 1009 尚未提交，`SELECT` 在同一个事务内能看到自己的新版本。
3. `ROLLBACK` 后，新版本不可见，旧版本重新可见。此时旧版本的 `xmax` 仍然是 1009，但 1009 是回滚的事务，所以这一行并没有被删除。**不能用“`xmax != 0`”来判断行是否已删除**；可见性必须结合事务状态和快照判断。

`ctid` 适合用于诊断和内部操作，例如查看死元组位置、理解 HOT 更新。不要把它暴露为业务主键：一次 `UPDATE`、`VACUUM FULL`、`CLUSTER` 或 `REPACK` 都可能改变行的物理位置。`xmin`/`xmax` 也不适合写业务逻辑，因为事务 ID 会回卷，而且事务 ID 的数值顺序不等于提交顺序。

### 11.2.3 快照与可见性

事务看到的数据库状态由**快照（snapshot）**决定。快照记录了三类信息：

- `xmin`：所有小于该值的事务都已经结束（提交或回滚），其结果可见性已经确定；
- `xmax`：所有大于等于该值的事务在快照产生时都还没有结束（或者尚未开始）；
- `xip_list`：在 `xmin` 和 `xmax` 之间、快照产生时仍在进行中的事务 ID 列表。

在 PostgreSQL 中可以用 `pg_current_snapshot()` 查看当前快照。`pg_current_xact_id()` 返回当前事务的 `xid8`；如果事务尚未分配事务 ID，可以用 `pg_current_xact_id_if_assigned()` 得到 `NULL`。

```sql
BEGIN ISOLATION LEVEL REPEATABLE READ;
SELECT pg_current_xact_id() AS xid,
       pg_current_snapshot() AS snapshot;
SELECT pg_snapshot_xmin(pg_current_snapshot()) AS snap_xmin,
       pg_snapshot_xmax(pg_current_snapshot()) AS snap_xmax;
COMMIT;
```

输出示例（没有其他并发事务时，`xip_list` 为空）：

```text
BEGIN
   xid | snapshot
-------+----------
  1010 | 1010:1010:
(1 row)

 snap_xmin | snap_xmax
-----------+-----------
      1010 |      1010
(1 row)

COMMIT
```

`pg_current_snapshot()` 的文本格式是 `xmin:xmax:xip_list`。上面 `1010:1010:` 表示：`xmin = 1010`、`xmax = 1010`、`xip_list` 为空。注意当前事务自己的 XID 不在快照的 `xip_list` 中；当前事务自己的修改通过“命令 ID（command ID）”单独判断可见性。

简化的可见性规则如下：

- 行版本由事务 T 插入：如果 T 在快照中已经提交，则可见；如果 T 未提交、已回滚或是在快照之后才开始，则不可见。
- 行版本被事务 T 删除或更新：如果 T 在快照中已经提交，则旧版本不可见；如果 T 未提交、已回滚或是在快照之后才开始，则旧版本仍然可见。
- 当前事务自己做的修改总是可见（即使还没有提交）；其他事务只有在其提交之后，并且快照包含该提交时才可见。
- 未提交的修改永远不会被其他事务看到，因此 PostgreSQL 不会出现脏读。

`xid8` 是 64 位事务 ID，严格单调递增且不会回卷，适合在 SQL 中记录“事务顺序”或做调试；但把 `xid8` 当业务 ID 仍然不推荐，因为它不是跨库/跨系统稳定的业务标识。

### 11.2.4 更新、HOT 与索引

理解 MVCC 后，再看 `UPDATE` 对索引的影响：

- 如果 `UPDATE` 修改了被索引引用的列，PostgreSQL 需要为新版本在相关索引中插入新条目，旧索引条目会在 VACUUM 时清理。
- 如果没有修改任何被索引的列，并且新版本可以放在同一个堆页的空闲空间里，PostgreSQL 可能使用 **HOT（Heap-Only Tuple）** 更新：新版本不新增索引条目，索引仍然指向该页，通过页内的链找到新版本。HOT 可以显著减少索引膨胀和写入开销。
- 普通 `SELECT` 的可见性判断依赖堆页中的提示位和事务状态；索引只扫描（Index-Only Scan）还需要页在 visibility map 中被标记为 all-visible。VACUUM 会更新 visibility map，因此大量更新/删除后，索引只扫描的性能与 VACUUM 状态有关。

这也是为什么 `VACUUM` 不只是“清理垃圾”，还影响查询性能和事务 ID 回卷。第 11.8 节会详细讨论。

### 11.2.5 事务 ID 与回卷

PostgreSQL 的事务 ID 传统上是 32 位无符号整数，大约 40 亿个。事务不断进行时，XID 会回卷；如果数据库中有非常老的行版本没有被冻结（freeze），回卷后这些行可能突然“变成未来”而不可见，造成数据损坏。PostgreSQL 通过 VACUUM 把旧行版本标记为冻结来防止这个问题，并在接近回卷阈值时发出警告甚至停止分配新 XID。

普通应用不需要自己实现冻结，但需要避免让长事务、预备事务（prepared transaction）或复制槽长期阻止 VACUUM 推进 `relfrozenxid`。第 11.8.4 节会给出监控和处理方法。

另外要记住：**序列（sequence）不是事务性的**。`nextval()` 一旦取值，即使事务回滚，值也不会退回。这会导致主键出现空洞，但能保证并发下不重复。第 11.10 节的转账流水会演示这一点。

---

## 11.3 隔离级别与并发异常

### 11.3.1 四种隔离级别与并发异常

SQL 标准定义了四种隔离级别。PostgreSQL 支持前三种中的全部，并把 `READ UNCOMMITTED` 当作 `READ COMMITTED` 处理：

| 隔离级别 | 脏读 | 不可重复读 | 幻读 | 序列化异常 | PostgreSQL 中的实际行为 |
|----------|------|------------|------|------------|--------------------------|
| `READ UNCOMMITTED` | 标准允许 | 可能 | 可能 | 可能 | 等同 `READ COMMITTED`，不会脏读 |
| `READ COMMITTED` | 不可能 | 可能 | 可能 | 可能 | 默认级别；每条语句取新快照 |
| `REPEATABLE READ` | 不可能 | 不可能 | 不可能 | 可能 | 快照隔离；写冲突可能报 `40001` |
| `SERIALIZABLE` | 不可能 | 不可能 | 不可能 | 不可能 | 快照隔离 + SSI；可能报 `40001` 要求重试 |

几个术语：

- **脏读（dirty read）**：读到另一个事务尚未提交的数据。PostgreSQL 的所有隔离级别都不会发生脏读。
- **不可重复读（nonrepeatable read）**：同一事务中两次读取同一行，结果不同（另一个事务修改并提交了它）。
- **幻读（phantom read）**：同一事务中两次执行同一查询，结果集的行数或成员不同（另一个事务插入或删除了满足条件的行）。PostgreSQL 的 `REPEATABLE READ` 使用快照，因此不会出现幻读；标准允许 `REPEATABLE READ` 出现幻读，PostgreSQL 的行为比标准更强。
- **序列化异常（serialization anomaly）**：一组并发事务的最终结果，无法用这些事务的某个串行执行顺序解释。典型例子是写偏斜（write skew）和丢失更新（lost update）。
- **丢失更新（lost update）**：两个事务读取同一行，各自计算后写回，后写者覆盖先写者的结果。它属于并发写异常，在 `READ COMMITTED` 下可能发生。

在 PostgreSQL 中设置隔离级别：

```sql
BEGIN ISOLATION LEVEL READ COMMITTED;
-- ...
COMMIT;

BEGIN ISOLATION LEVEL REPEATABLE READ;
-- ...
COMMIT;

BEGIN ISOLATION LEVEL SERIALIZABLE;
-- ...
COMMIT;
```

也可以在 `BEGIN` 之后、第一条查询之前使用 `SET TRANSACTION ISOLATION LEVEL ...`。事务开始后，隔离级别在整个事务中固定，不能中途切换。

### 11.3.2 Read Committed

`READ COMMITTED` 是 PostgreSQL 的默认隔离级别。它的核心规则是：**每条语句在开始执行时取一个新快照**。因此：

- 同一个事务中，两条 `SELECT` 之间如果有其他事务提交，第二条 `SELECT` 能看到新提交的数据；
- 每条语句只能看到该语句开始时已经提交的数据，看不到语句执行期间才提交的数据；
- `UPDATE`/`DELETE` 在等待其他事务释放行锁后，会重新检查 `WHERE` 条件（对更新后的行版本），因此不会在旧版本上盲目修改。

#### 不可重复读示例

将会话 A 的账户 1 重置为 1000，然后开启 `READ COMMITTED` 事务：

```sql
-- 准备
UPDATE shop.tx_accounts SET balance = 1000 WHERE account_id = 1;

-- 会话 A
BEGIN ISOLATION LEVEL READ COMMITTED;
SELECT balance FROM shop.tx_accounts WHERE account_id = 1;
SELECT pg_sleep(2);
SELECT balance FROM shop.tx_accounts WHERE account_id = 1;
COMMIT;
```

在会话 A 的 `pg_sleep(2)` 期间，会话 B 执行并提交：

```sql
-- 会话 B
UPDATE shop.tx_accounts SET balance = balance + 100 WHERE account_id = 1;
```

会话 A 的输出（省略 `pg_sleep` 返回的空结果行）：

```text
BEGIN
 balance
---------
 1000.00
(1 row)

 balance
---------
 1100.00
(1 row)

COMMIT
```

会话 A 在同一个事务里看到了两个不同的余额，这就是不可重复读。原因不是 PostgreSQL “读错了”，而是 `READ COMMITTED` 下每条 `SELECT` 都取新快照：第二条 `SELECT` 开始时，会话 B 已经提交。

#### 原子自增为什么不会丢失更新

同样在 `READ COMMITTED` 下，单条 `UPDATE ... SET n = n + 1` 却是安全的。把计数器重置为 0：

```sql
-- 准备
UPDATE shop.tx_counters SET n = 0 WHERE id = 1;

-- 会话 A
BEGIN;
UPDATE shop.tx_counters SET n = n + 1 WHERE id = 1;
SELECT pg_sleep(2);
COMMIT;
```

会话 A 的 `UPDATE` 持有行锁并睡眠。此时会话 B 执行：

```sql
-- 会话 B
UPDATE shop.tx_counters SET n = n + 1 WHERE id = 1;
```

会话 B 会阻塞，直到会话 A 提交。随后 PostgreSQL 在最新行版本上重新计算 `n = n + 1`，最终计数为 2：

```sql
SELECT n FROM shop.tx_counters WHERE id = 1;
```

输出：

```text
 n
---
 2
(1 row)
```

这与“先 `SELECT n`，在应用里加 1，再 `UPDATE SET n = 计算值`”完全不同。后者跨了两条语句，属于读-改-写，在 `READ COMMITTED` 下可能丢失更新，见第 11.4.1 节。

#### Read Committed 下需要小心的不一致读

由于每条语句取独立快照，一个事务中的两条聚合查询可能看到不同时间点的数据。例如：

```sql
-- 不要在一个事务里假定这两条语句看到同一个瞬间
SELECT count(*) FROM shop.tx_accounts;
SELECT sum(balance) FROM shop.tx_accounts;
```

如果在两条语句之间有转账提交，第一条和第二条可能分别反映转账前后的状态。需要跨语句一致快照时，应使用 `REPEATABLE READ` 或 `SERIALIZABLE`。

### 11.3.3 Repeatable Read

`REPEATABLE READ` 在事务的**第一条非事务控制语句**执行时取一个快照，整个事务都使用这个快照（自己的修改当然可见）。因此：

- 同一事务中的多次查询看到同一组已提交数据，不会出现不可重复读或幻读；
- 其他事务在快照之后提交的修改对本事务不可见；
- 如果本事务试图更新/删除一行，而该行已被另一个事务在快照之后修改并提交，PostgreSQL 会报序列化失败 `40001`，而不会静默覆盖；
- `REPEATABLE READ` 不检测写偏斜；两个事务读写不同行、但破坏跨行不变量时，可能都提交。

#### 稳定快照示例

重置账户 1 为 1000，会话 A 开启 `REPEATABLE READ`：

```sql
-- 准备
UPDATE shop.tx_accounts SET balance = 1000 WHERE account_id = 1;

-- 会话 A
BEGIN ISOLATION LEVEL REPEATABLE READ;
SELECT balance FROM shop.tx_accounts WHERE account_id = 1;
SELECT pg_sleep(2);
SELECT balance FROM shop.tx_accounts WHERE account_id = 1;
COMMIT;
```

会话 B 在睡眠期间执行并提交：

```sql
-- 会话 B
UPDATE shop.tx_accounts SET balance = balance + 100 WHERE account_id = 1;
```

会话 A 的两次查询都返回 1000（省略 `pg_sleep` 的空结果行）：

```text
BEGIN
 balance
---------
 1000.00
(1 row)

 balance
---------
 1000.00
(1 row)

COMMIT
```

会话 B 的 `UPDATE` 输出 `UPDATE 1`。会话 A 的快照在第一条 `SELECT` 时已经确定，因此看不到会话 B 后来提交的 1100。

#### 并发更新冲突

`REPEATABLE READ` 不会让两个事务都成功修改同一行。重置账户 1 为 1000，会话 A：

```sql
-- 准备
UPDATE shop.tx_accounts SET balance = 1000 WHERE account_id = 1;

-- 会话 A
BEGIN ISOLATION LEVEL REPEATABLE READ;
SELECT balance FROM shop.tx_accounts WHERE account_id = 1;
SELECT pg_sleep(2);
UPDATE shop.tx_accounts SET balance = balance + 10 WHERE account_id = 1;
COMMIT;
```

会话 B 在睡眠期间执行并提交：

```sql
-- 会话 B
UPDATE shop.tx_accounts SET balance = balance + 100 WHERE account_id = 1;
```

会话 A 在 `UPDATE` 时收到错误：

```text
BEGIN
 balance
---------
 1000.00
(1 row)

ERROR:  could not serialize access due to concurrent update
ROLLBACK
```

这里的 `ROLLBACK` 是 `COMMIT` 在 aborted 事务中的实际结果（也可以显式写 `ROLLBACK`）。最终余额是 1100，即会话 B 的修改；会话 A 的 `+10` 没有生效。应用应当捕获 SQLSTATE `40001`，回滚后重新读取最新值并重试整个事务。

这个行为是 `REPEATABLE READ` 防止丢失更新的关键：它不会让后写者基于旧快照覆盖先写者的提交，而是让后写者失败重试。

### 11.3.4 Serializable

`SERIALIZABLE` 在快照隔离之上增加了**可串行化快照隔离（Serializable Snapshot Isolation，SSI）**。它保证并发事务的结果等价于某个串行执行顺序；如果检测到可能导致不可串行化的读写依赖环，PostgreSQL 会中止其中一个事务，并报 SQLSTATE `40001`：

```text
ERROR:  could not serialize access due to read/write dependencies among transactions
DETAIL:  Reason code: Canceled on identification as a pivot, during write.
HINT:  The transaction might succeed if retried.
```

SSI 不会像显式锁那样让普通读等待；它通过谓词锁（predicate lock，内部称为 SIReadLock）记录事务读过的行、索引范围或表，然后检测危险结构。为了减少误判和内存开销，PostgreSQL 可能在页级或关系级合并谓词锁。相关参数包括 `max_pred_locks_per_transaction`、`max_pred_locks_per_relation`、`max_pred_locks_per_page`。

#### 写偏斜：两个事务都“遵守规则”，结果却违反规则

假设业务规则是“至少一名医生值班”。初始两名医生都在值班。两个事务各自先检查当前值班人数为 2，然后各自让一名医生下班：

```sql
-- 准备：恢复两名医生值班
UPDATE shop.tx_doctors SET on_call = true;
```

先在 `REPEATABLE READ` 下执行。会话 A：

```sql
-- 会话 A
BEGIN ISOLATION LEVEL REPEATABLE READ;
SELECT count(*) FILTER (WHERE on_call) AS on_call_count
FROM shop.tx_doctors;
SELECT pg_sleep(2);
UPDATE shop.tx_doctors SET on_call = false WHERE doctor_id = 1;
COMMIT;
```

会话 B 在睡眠期间执行：

```sql
-- 会话 B
BEGIN ISOLATION LEVEL REPEATABLE READ;
SELECT count(*) FILTER (WHERE on_call) AS on_call_count
FROM shop.tx_doctors;
UPDATE shop.tx_doctors SET on_call = false WHERE doctor_id = 2;
COMMIT;
```

两个事务都看到 `on_call_count = 2`，都认为“还有另一个人值班”，于是都成功提交。最终：

```sql
SELECT count(*) FILTER (WHERE on_call) AS on_call_count FROM shop.tx_doctors;
```

输出：

```text
 on_call_count
---------------
             0
(1 row)
```

这就是写偏斜：两个事务修改的是不同的行（医生 1 和医生 2），所以没有写-写冲突；但它们读的是同一组行（值班人数），并且基于同一个旧快照做出决定。快照隔离无法发现这种跨行不变量被破坏，`REPEATABLE READ` 因此不够。

改用 `SERIALIZABLE`。先恢复两名医生值班：

```sql
UPDATE shop.tx_doctors SET on_call = true;
```

会话 A：

```sql
-- 会话 A
BEGIN ISOLATION LEVEL SERIALIZABLE;
SELECT count(*) FILTER (WHERE on_call) AS on_call_count
FROM shop.tx_doctors;
SELECT pg_sleep(2);
UPDATE shop.tx_doctors SET on_call = false WHERE doctor_id = 1;
COMMIT;
```

会话 B 在睡眠期间执行：

```sql
-- 会话 B
BEGIN ISOLATION LEVEL SERIALIZABLE;
SELECT count(*) FILTER (WHERE on_call) AS on_call_count
FROM shop.tx_doctors;
UPDATE shop.tx_doctors SET on_call = false WHERE doctor_id = 2;
COMMIT;
```

会话 B 先提交；会话 A 醒来后尝试更新医生 1，收到序列化失败：

```text
ERROR:  could not serialize access due to read/write dependencies among transactions
DETAIL:  Reason code: Canceled on identification as a pivot, during write.
HINT:  The transaction might succeed if retried.
```

会话 A 的事务被回滚，最终只有医生 2 变成 `false`，医生 1 仍为 `true`，值班人数为 1，不变量没有被破坏。谁被中止并不固定，取决于两个事务的提交时序和 SSI 检测结果；应用必须对 `40001` 做重试，而不能假设“总是后提交的那个失败”。

#### 可延迟的只读 Serializable 事务

对于长时间只读报表，可以使用 `SERIALIZABLE READ ONLY DEFERRABLE`：

```sql
BEGIN ISOLATION LEVEL SERIALIZABLE READ ONLY DEFERRABLE;
SELECT count(*) AS accounts FROM shop.tx_accounts;
COMMIT;
```

输出：

```text
BEGIN
 accounts
----------
        3
(1 row)

COMMIT
```

`DEFERRABLE` 只对 `SERIALIZABLE READ ONLY` 有意义。它允许 PostgreSQL 等待一个“安全快照”，确保这个只读事务不会与并发写事务产生序列化冲突；代价是 `BEGIN` 后第一条查询可能等待。普通读写事务加 `DEFERRABLE` 没有意义，也不应依赖它来避免重试。

另外，PostgreSQL 的物理流复制热备（hot standby）最高支持 `REPEATABLE READ`，不支持 `SERIALIZABLE`；在热备上设置 `SERIALIZABLE` 会报错。需要在只读节点做可串行化分析时，要评估这一限制。

### 11.3.5 如何选择隔离级别

| 场景 | 建议 | 原因 |
|------|------|------|
| 普通 OLTP，单行或少量行操作 | `READ COMMITTED`（默认） | 并发度高；配合原子 `UPDATE`、行锁、唯一约束即可处理大多数冲突 |
| 同一事务中多条查询需要一致快照 | `REPEATABLE READ` | 避免不可重复读/幻读；写冲突会报 `40001`，需重试 |
| 跨行/跨表业务不变量，且不愿显式加锁 | `SERIALIZABLE` | SSI 检测写偏斜等异常；必须实现重试循环 |
| 长时间只读报表 | `REPEATABLE READ` 或 `SERIALIZABLE READ ONLY DEFERRABLE` | 一致快照；后者避免与写事务的序列化冲突 |
| 需要“读未提交” | 不需要特别设置 | PostgreSQL 的 `READ UNCOMMITTED` 等同 `READ COMMITTED`，没有脏读 |

选择隔离级别时，要记住：

- 提高隔离级别不等于“没有并发问题”，而是把一部分冲突转化为 `40001` 错误，应用必须重试；
- 即使使用 `SERIALIZABLE`，也仍然需要 `UNIQUE`、外键、`CHECK` 等约束来保证基本的数据合法性；
- `READ COMMITTED` 下，单条原子 `UPDATE`、`INSERT ... ON CONFLICT`、`SELECT ... FOR UPDATE` 和唯一约束可以解决大部分并发问题；
- 不要为了“性能”随意把 `SERIALIZABLE` 用在长事务上；长事务会持有快照、阻止 VACUUM，并增加冲突概率。

---

## 11.4 丢失更新与并发写模式

### 11.4.1 读-改-写与丢失更新

丢失更新（lost update）是 `READ COMMITTED` 下最容易被忽略的并发问题。它通常发生在应用代码里：

1. 事务 A 读取一行 `n = 0`；
2. 事务 B 读取同一行 `n = 0`；
3. 事务 A 计算 `0 + 1 = 1`，写回 `n = 1` 并提交；
4. 事务 B 计算 `0 + 1 = 1`，写回 `n = 1` 并提交；
5. 两次自增只留下一次结果，最终 `n = 1`。

用两个会话复现。先重置计数器：

```sql
UPDATE shop.tx_counters SET n = 0 WHERE id = 1;
```

会话 A：

```sql
-- 会话 A
BEGIN;
SELECT n FROM shop.tx_counters WHERE id = 1;
SELECT pg_sleep(2);
UPDATE shop.tx_counters SET n = 1 WHERE id = 1;
COMMIT;
```

会话 B 在会话 A 睡眠期间执行：

```sql
-- 会话 B
BEGIN;
SELECT n FROM shop.tx_counters WHERE id = 1;
UPDATE shop.tx_counters SET n = 1 WHERE id = 1;
COMMIT;
```

两个事务都先读到 `n = 0`，随后都写入 `n = 1`。最终查询：

```sql
SELECT n FROM shop.tx_counters WHERE id = 1;
```

输出：

```text
 n
---
 1
(1 row)
```

两次更新都提交成功，但业务上期望的 2 丢失了。原因是 `UPDATE ... SET n = 1` 是一个固定值赋值，不依赖数据库里的当前值；第二个事务的 `UPDATE` 虽然会等待行锁，但等待结束后写入的仍然是它之前算好的 1。

修复方法有几种：

1. **单条原子更新**：把计算交给数据库，`UPDATE ... SET n = n + 1`。这是最简单、最常用的方式。
2. **悲观锁**：先 `SELECT ... FOR UPDATE` 锁住行，再读取、计算、更新，整个过程中其他事务不能修改该行。
3. **乐观锁**：用版本号或条件更新，例如 `WHERE version = ?`，更新影响 0 行时重试。
4. **提高隔离级别**：`REPEATABLE READ` 下，后写者会遇到 `40001`；`SERIALIZABLE` 下也可能被中止。但应用仍然要处理重试。

原子自增示例。重置计数器后，会话 A：

```sql
-- 准备
UPDATE shop.tx_counters SET n = 0 WHERE id = 1;

-- 会话 A
BEGIN;
UPDATE shop.tx_counters SET n = n + 1 WHERE id = 1;
SELECT pg_sleep(2);
COMMIT;
```

会话 B 在 A 提交前执行：

```sql
-- 会话 B
UPDATE shop.tx_counters SET n = n + 1 WHERE id = 1;
```

会话 B 会等待 A 的行锁；A 提交后，B 在最新版本上执行 `n = n + 1`。最终：

```sql
SELECT n FROM shop.tx_counters WHERE id = 1;
```

输出：

```text
 n
---
 2
(1 row)
```

在一条 `UPDATE` 中做自增、扣减、条件更新，通常比“读出来再写回去”更安全，也更短。需要返回更新后的值时，使用 `RETURNING`：

```sql
UPDATE shop.tx_counters SET n = n + 1 WHERE id = 1 RETURNING n;
```

`RETURNING` 返回的是这条 `UPDATE` 实际写入的新值，不需要再发一条 `SELECT`。

### 11.4.2 乐观锁

乐观锁假设冲突不常发生：读取时记下版本号，更新时要求版本号没有变化；如果被其他事务改过，更新影响 0 行，应用重新读取并重试。它不需要在读取和更新之间持有数据库锁，适合低冲突、跨请求的编辑场景。

`tx_versioned` 表有一个 `version` 列。先重置：

```sql
UPDATE shop.tx_versioned SET title = '并发编程', version = 1 WHERE doc_id = 1;
```

第一次更新（版本 1 → 2）：

```sql
UPDATE shop.tx_versioned
SET title = '并发编程（第2版）', version = version + 1
WHERE doc_id = 1 AND version = 1
RETURNING doc_id, title, version;
```

输出：

```text
 doc_id |        title        | version
--------+---------------------+---------
      1 | 并发编程（第2版）   |       2
(1 row)

UPDATE 1
```

另一个事务拿着旧版本号 1 来更新：

```sql
UPDATE shop.tx_versioned
SET title = '并发编程（旧编辑）', version = version + 1
WHERE doc_id = 1 AND version = 1
RETURNING doc_id, title, version;
```

输出：

```text
 doc_id | title | version
--------+-------+---------
(0 rows)

UPDATE 0
```

影响 0 行表示“在我读取之后有人改过”。应用应当重新读取最新版本（此时 version = 2），重新应用修改，再用版本 2 更新：

```sql
UPDATE shop.tx_versioned
SET title = '并发编程（旧编辑）', version = version + 1
WHERE doc_id = 1 AND version = 2
RETURNING doc_id, title, version;
```

输出：

```text
 doc_id |          title           | version
--------+--------------------------+---------
      1 | 并发编程（旧编辑）       |       3
(1 row)

UPDATE 1
```

乐观锁的应用代码通常长这样：

```text
-- 伪代码
for attempt in 1..max_attempts:
    row = SELECT doc_id, title, version FROM tx_versioned WHERE doc_id = ?
    new_title = compute_new_title(row)
    updated = UPDATE tx_versioned
              SET title = ?, version = version + 1
              WHERE doc_id = ? AND version = ?
              RETURNING version
    if updated:
        break
    if attempt == max_attempts:
        raise conflict_error
    sleep_with_jitter(attempt)
```

注意事项：

- 版本号列用 `bigint` 或足够大的整数，并让每次修改都递增；不要手动回退版本号，否则可能引入 ABA 问题。
- 更新影响 0 行可能表示“记录不存在”，也可能表示“版本冲突”，应用要区分；可以在更新前读取或通过额外查询确认。
- 乐观锁只保护单行或明确带版本条件的更新；如果一次业务操作涉及多行，仍需事务、行锁或 `SERIALIZABLE` 来保证整体一致性。
- 乐观锁不阻塞读，但在高冲突场景会频繁重试；此时悲观锁可能更合适。

### 11.4.3 悲观锁

悲观锁假设冲突可能发生：在读取时就锁住要修改的行，其他事务必须等待。PostgreSQL 用 `SELECT ... FOR UPDATE` 等锁定子句实现行级悲观锁：

```sql
BEGIN;
SELECT balance FROM shop.tx_accounts WHERE account_id = 1 FOR UPDATE;
-- 应用计算、校验余额
UPDATE shop.tx_accounts SET balance = balance - 100 WHERE account_id = 1;
COMMIT;
```

`FOR UPDATE` 锁住账户 1 的行，直到事务结束。另一个事务如果也执行 `SELECT ... FOR UPDATE` 或 `UPDATE` 同一行，就会等待。普通 `SELECT` 仍然可以读取旧快照，不会被阻塞。

使用悲观锁的要点：

- **事务要短**：拿到锁之后尽快完成修改和提交，不要在锁持有期间调用外部服务或等待用户输入。
- **按固定顺序加锁**：多行更新时按主键排序加锁，可以显著降低死锁概率。第 11.10 节的转账会演示。
- **设置锁超时**：`lock_timeout` 可以避免无限等待；`NOWAIT` 可以让冲突立即失败；`SKIP LOCKED` 适合队列场景（见第 11.5 节）。
- **理解隔离级别差异**：`READ COMMITTED` 下，`SELECT ... FOR UPDATE` 等待后返回最新提交的行；`REPEATABLE READ`/`SERIALIZABLE` 下，如果等待期间行被修改，可能直接报 `40001`。
- **不是所有更新都需要 `FOR UPDATE`**：单条 `UPDATE ... SET balance = balance - 100 WHERE ...` 本身就会锁行，并且原子执行；先 `SELECT ... FOR UPDATE` 再 `UPDATE` 适合需要先在应用层读取、计算或做多步检查的场景。

行级锁的四种模式、冲突矩阵和 `NOWAIT`/`SKIP LOCKED` 的细节在 11.5.2 节展开。

### 11.4.4 幂等与唯一约束

网络超时、客户端重试、消息队列重复投递都会导致同一个请求被执行多次。幂等（idempotency）的目标是：**同一个请求无论收到多少次，业务效果只发生一次。**

实现幂等最常见的方式是使用一个唯一键（请求 ID）和唯一约束。`tx_payment_requests` 以 `request_id` 为主键。先重置账户 1 和请求表：

```sql
UPDATE shop.tx_accounts SET balance = 1000 WHERE account_id = 1;
TRUNCATE TABLE shop.tx_payment_requests;
```

第一次请求执行：

```sql
WITH new_request AS (
    INSERT INTO shop.tx_payment_requests (request_id, account_id, amount)
    VALUES ('pay-001', 1, 100.00)
    ON CONFLICT (request_id) DO NOTHING
    RETURNING request_id
)
UPDATE shop.tx_accounts
SET balance = balance - 100.00
WHERE account_id = 1
  AND balance >= 100.00
  AND EXISTS (SELECT 1 FROM new_request)
RETURNING account_id, balance;
```

输出：

```text
 account_id | balance
------------+---------
          1 |  900.00
(1 row)

UPDATE 1
```

重试同一个请求：

```sql
WITH new_request AS (
    INSERT INTO shop.tx_payment_requests (request_id, account_id, amount)
    VALUES ('pay-001', 1, 100.00)
    ON CONFLICT (request_id) DO NOTHING
    RETURNING request_id
)
UPDATE shop.tx_accounts
SET balance = balance - 100.00
WHERE account_id = 1
  AND balance >= 100.00
  AND EXISTS (SELECT 1 FROM new_request)
RETURNING account_id, balance;
```

输出：

```text
 account_id | balance
------------+---------
(0 rows)

UPDATE 0
```

`INSERT ... ON CONFLICT (request_id) DO NOTHING` 在第二次执行时没有返回行，`EXISTS (SELECT 1 FROM new_request)` 为假，所以扣款没有再次发生。请求表只有一行，余额仍然是 900：

```sql
SELECT request_id, account_id, amount FROM shop.tx_payment_requests;
SELECT account_id, balance FROM shop.tx_accounts WHERE account_id = 1;
```

输出：

```text
 request_id | account_id | amount
------------+------------+--------
 pay-001    |          1 | 100.00
(1 row)

 account_id | balance
------------+---------
          1 |  900.00
(1 row)
```

这个单语句示例假设余额充足，并且只处理一个请求。如果余额不足，CTE 中的 `INSERT` 仍可能成功，而外层 `UPDATE` 影响 0 行，导致“请求已记录但扣款未发生”，后续重试又会因为冲突而不再扣款。生产代码必须检查 `UPDATE` 影响的行数：如果为 0 且不是重复请求，应回滚整个事务，或者先锁定账户并校验余额，再决定是否插入请求。更完整的模式是：

```sql
BEGIN;

-- 先锁住账户，避免并发扣款基于旧余额
SELECT balance FROM shop.tx_accounts WHERE account_id = 1 FOR UPDATE;

-- 如果请求已存在，直接返回原结果（应用层检查）
-- 如果余额不足，ROLLBACK 并返回失败

INSERT INTO shop.tx_payment_requests (request_id, account_id, amount)
VALUES ('pay-002', 1, 100.00)
ON CONFLICT (request_id) DO NOTHING;

UPDATE shop.tx_accounts
SET balance = balance - 100.00
WHERE account_id = 1 AND balance >= 100.00;

-- 检查 UPDATE 影响行数；如果为 0，ROLLBACK
COMMIT;
```

幂等的边界：

- 数据库唯一约束保证“同一请求 ID 只有一条请求记录”，但外部副作用（发邮件、调用支付网关）不在数据库事务内。需要把“业务状态变更”和“待发送消息”写入同一个本地事务（outbox 模式），再由后台任务可靠投递。
- `ON CONFLICT DO NOTHING` 只对唯一约束/排他约束冲突生效；如果冲突目标是部分索引，必须写对应的 `WHERE` 条件；如果表没有合适的唯一约束，它不会阻止重复。
- 序列值不参与事务回滚，重试可能在主键上留下空洞；这不是幂等失败，只是 ID 不连续。
- 如果请求处理失败并回滚，请求记录也会回滚，下一次重试可以重新插入并处理；这通常是期望行为。

---

## 11.5 显式锁：表锁、行锁与 Advisory Lock

MVCC 让普通读不阻塞写，但写写冲突、外键检查、DDL 和任务队列仍然需要锁。PostgreSQL 把锁分成几个层次：表级锁、行级锁、页级锁和 advisory lock。理解这些锁的关键不是背函数名，而是回答四个问题：锁什么对象、持有多久、阻塞谁、什么时候释放。

### 11.5.1 表级锁

`LOCK TABLE` 在事务中显式获取表级锁，语法如下：

```sql
LOCK [ TABLE ] [ ONLY ] name [ * ] [, ...] IN lockmode MODE [ NOWAIT ];
```

`lockmode` 有 8 种。下表用缩写表示：AS = `ACCESS SHARE`，RS = `ROW SHARE`，RE = `ROW EXCLUSIVE`，SUE = `SHARE UPDATE EXCLUSIVE`，S = `SHARE`，SRE = `SHARE ROW EXCLUSIVE`，E = `EXCLUSIVE`，AE = `ACCESS EXCLUSIVE`。

| 模式 | 典型命令 | 与之冲突的模式 |
|------|----------|----------------|
| AS（`ACCESS SHARE`） | 普通 `SELECT` | AE |
| RS（`ROW SHARE`） | `SELECT ... FOR UPDATE` 等锁定子句 | E、AE |
| RE（`ROW EXCLUSIVE`） | `INSERT`、`UPDATE`、`DELETE`、`MERGE` | S、SRE、E、AE |
| SUE（`SHARE UPDATE EXCLUSIVE`） | `VACUUM`（非 `FULL`）、`ANALYZE`、`CREATE INDEX CONCURRENTLY`、`CREATE STATISTICS`、`COMMENT ON`、`REINDEX CONCURRENTLY`、部分 `ALTER INDEX`/`ALTER TABLE` | SUE、S、SRE、E、AE |
| S（`SHARE`） | `CREATE INDEX`（非 `CONCURRENTLY`） | RE、SUE、SRE、E、AE |
| SRE（`SHARE ROW EXCLUSIVE`） | `CREATE TRIGGER`、部分 `ALTER TABLE` | RE、SUE、S、SRE、E、AE |
| E（`EXCLUSIVE`） | `REFRESH MATERIALIZED VIEW CONCURRENTLY` | RS、RE、SUE、S、SRE、E、AE |
| AE（`ACCESS EXCLUSIVE`） | `DROP TABLE`、`TRUNCATE`、`REINDEX`、`CLUSTER`、`VACUUM FULL`、非并发的 `REFRESH MATERIALIZED VIEW`、`REPACK`、许多 `ALTER TABLE`/`ALTER INDEX` | 全部 8 种模式 |

这张表有几个非常实用的推论：

- 普通 `SELECT` 只拿 `ACCESS SHARE`，它只与 `ACCESS EXCLUSIVE` 冲突。因此 `INSERT`/`UPDATE`/`DELETE`（拿 `ROW EXCLUSIVE`）不会被普通查询阻塞，普通查询也不会被它们阻塞。
- 只有 `ACCESS EXCLUSIVE` 会阻塞普通 `SELECT`。`TRUNCATE`、`DROP TABLE`、`VACUUM FULL` 以及许多 `ALTER TABLE` 都会拿 `ACCESS EXCLUSIVE`，所以 DDL 在生产环境可能造成“整张表的读写都排队”。
- `SHARE` 与 `ROW EXCLUSIVE` 冲突：非并发的 `CREATE INDEX` 会阻止写入，但允许读取。`CREATE INDEX CONCURRENTLY` 只拿 `SHARE UPDATE EXCLUSIVE`，允许并发读写，代价是耗时更长、需要额外扫描，失败时可能留下无效索引。
- `SHARE UPDATE EXCLUSIVE` 不会阻塞普通读写，但会阻止 `VACUUM`、`ANALYZE` 和另一个 `CREATE INDEX CONCURRENTLY`。这也是为什么不要在长事务里反复启动 `CREATE INDEX CONCURRENTLY`。
- `LOCK TABLE` 不写模式时默认使用 `ACCESS EXCLUSIVE`，这是最强的表锁；如果只是要阻止其他写者，通常应该用更弱的模式。
- 表锁通常持有到事务结束；在保存点之后获取的表锁，在回滚到该保存点时会被释放。PL/pgSQL 的 `EXCEPTION` 块使用子事务，异常回滚时同样会释放块内取得的锁。事务不会与自己已经持有的锁冲突。

显式表锁的基本用法：

```sql
BEGIN;
LOCK TABLE shop.tx_accounts IN SHARE MODE;
-- 允许其他事务读取，但阻止 INSERT/UPDATE/DELETE 等写操作
SELECT account_id, balance FROM shop.tx_accounts ORDER BY account_id;
COMMIT;
```

`NOWAIT` 表示拿不到锁立刻报错，不排队等待。下面的实验让会话 A 用普通 `SELECT` 持有 `ACCESS SHARE` 锁，会话 B 尝试用 `ACCESS EXCLUSIVE` 锁表：

```sql
-- 会话 A
BEGIN;
SELECT count(*) FROM shop.tx_accounts;
SELECT pg_sleep(3);
COMMIT;
```

```sql
-- 会话 B：在 A 尚未提交时执行
BEGIN;
LOCK TABLE shop.tx_accounts IN ACCESS EXCLUSIVE MODE NOWAIT;
COMMIT;
```

会话 B 的输出：

```text
BEGIN
ERROR:  could not obtain lock on relation "shop.tx_accounts"
ROLLBACK
```

`LOCK TABLE` 只能在事务块中使用。在自动提交模式下单独执行：

```sql
LOCK TABLE shop.tx_accounts IN ACCESS EXCLUSIVE MODE;
```

会得到：

```text
ERROR:  LOCK TABLE can only be used in transaction blocks
```

不加 `NOWAIT` 时，会话 B 会一直等待，直到会话 A 提交、取消或触发 `lock_timeout`/死锁检测。显式表锁适合“整张表短暂独占”的场景，例如迁移前阻止写入；日常并发控制应优先使用行锁、唯一约束或 advisory lock，因为表锁会无差别地阻塞所有会话。

### 11.5.2 行级锁

行级锁通过 `SELECT` 的锁定子句获取：

```sql
SELECT ... FROM table_name
WHERE ...
FOR UPDATE [ OF table_name [, ...] ] [ NOWAIT | SKIP LOCKED ];

SELECT ... FROM table_name
WHERE ...
FOR NO KEY UPDATE [ OF table_name [, ...] ] [ NOWAIT | SKIP LOCKED ];

SELECT ... FROM table_name
WHERE ...
FOR SHARE [ OF table_name [, ...] ] [ NOWAIT | SKIP LOCKED ];

SELECT ... FROM table_name
WHERE ...
FOR KEY SHARE [ OF table_name [, ...] ] [ NOWAIT | SKIP LOCKED ];
```

`OF` 用来指定只锁定哪些表（多表查询时有用）；`NOWAIT` 和 `SKIP LOCKED` 互斥。四种行锁的冲突关系如下，行表示“请求的锁”，列出的模式是“与之冲突的现有锁”：

| 请求模式 | 与哪些现有模式冲突 | 典型用途 |
|----------|--------------------|----------|
| `FOR UPDATE` | `FOR KEY SHARE`、`FOR SHARE`、`FOR NO KEY UPDATE`、`FOR UPDATE` | 明确要修改或删除这一行；阻止其他事务锁定或修改它 |
| `FOR NO KEY UPDATE` | `FOR SHARE`、`FOR NO KEY UPDATE`、`FOR UPDATE` | 修改非键列；不阻止外键检查所需的 `FOR KEY SHARE` |
| `FOR SHARE` | `FOR NO KEY UPDATE`、`FOR UPDATE` | 读取后要求该行在事务结束前不被修改，但允许其他共享锁 |
| `FOR KEY SHARE` | `FOR UPDATE` | 外键检查：确保被引用行的主键/唯一键不被删除或修改 |

几个容易混淆的点：

- 行锁只阻塞写者和加锁者，不阻塞普通 `SELECT`。会话 A 对某行加了 `FOR UPDATE`，会话 B 的普通 `SELECT` 仍然能读到该行。
- `DELETE` 会自动获取被删除行的 `FOR UPDATE` 锁；`UPDATE` 在修改的列可能被外键引用（例如修改主键或唯一键列）时获取 `FOR UPDATE`，否则获取 `FOR NO KEY UPDATE`。所以即使你没有写 `FOR UPDATE`，`UPDATE`/`DELETE` 也会参与行锁等待。
- 外键检查会在被引用行上获取 `FOR KEY SHARE`。这就是为什么删除父表行时，如果子表还有引用，会被外键检查阻塞或拒绝；也是 `FOR NO KEY UPDATE` 比 `FOR UPDATE` 更“温和”的原因。
- 在 `READ COMMITTED` 下，`SELECT ... FOR UPDATE` 如果遇到并发更新，会等待该事务结束，然后锁定并返回更新后的行；如果该行已被删除，则返回 0 行。在 `REPEATABLE READ` 或 `SERIALIZABLE` 下，如果行在事务开始后已被修改，会报错 `could not serialize access due to concurrent update`，需要重试整个事务。
- 锁定子句不能用在无法把结果行映射回具体表行的上下文中。例如 `SELECT count(*) FROM shop.tx_jobs FOR UPDATE` 会报错：

```text
ERROR:  FOR UPDATE is not allowed with aggregate functions
```

- 在自动提交模式下执行 `SELECT ... FOR UPDATE`，锁只持续到该语句结束，下一条语句开始前就已经释放，起不到“先锁住、再处理”的作用。要跨多条语句持有锁，必须显式 `BEGIN`，最后 `COMMIT` 或 `ROLLBACK`。
- 行锁通常持有到事务结束；保存点回滚会释放该保存点之后取得的行锁。`SELECT ... FOR UPDATE` 可能修改行的系统字段（例如 `xmax`），因此即使没有实际更新数据，也可能产生磁盘写入和 WAL。

下面的实验演示 `NOWAIT`。会话 A 锁定 `tx_jobs` 中 `job_id = 1` 的行并保持 3 秒：

```sql
-- 会话 A
BEGIN;
SELECT job_id, status FROM shop.tx_jobs WHERE job_id = 1 FOR UPDATE;
SELECT pg_sleep(3);
COMMIT;
```

会话 B 在 A 持有锁期间执行：

```sql
-- 会话 B
SELECT job_id FROM shop.tx_jobs WHERE job_id = 1 FOR UPDATE NOWAIT;
```

会话 B 立即得到：

```text
ERROR:  could not obtain lock on row in relation "tx_jobs"
```

把 `NOWAIT` 换成 `SKIP LOCKED`，B 不会等待，而是跳过被锁住的行。假设 `job_id = 1` 被 A 锁住，另外两行仍是 `queued`：

```sql
-- 会话 B，A 持有 job_id = 1 的锁时执行
SELECT job_id, status
FROM shop.tx_jobs
WHERE status = 'queued'
ORDER BY job_id
FOR UPDATE SKIP LOCKED;
```

输出：

```text
 job_id | status
--------+--------
      2 | queued
      3 | queued
(2 rows)
```

如果所有候选行都被其他事务锁住，`SKIP LOCKED` 返回 0 行。它不会等待，也不会报错。

关于 `LIMIT`/`OFFSET` 与锁定子句的组合，不要假设“只有最终返回的行会被锁”。需要精确控制时，先在子查询或 CTE 中确定主键，再对明确的主键加锁，或者使用下面要讲的 `SKIP LOCKED` 队列模式。对一致性要求高的报表、对账查询，也不应该使用 `SKIP LOCKED`：它会返回一个“跳过被锁行”的不完整视图。

### 11.5.3 `SKIP LOCKED` 与任务队列

`SKIP LOCKED` 最典型的用途是数据库任务队列：多个 worker 并发领取任务，每个 worker 只拿自己能锁到的任务，不互相等待。下面用 `tx_jobs` 表模拟一次“领取一个待处理任务并标记为运行中”：

```sql
WITH next_job AS (
    SELECT job_id
    FROM shop.tx_jobs
    WHERE status = 'queued'
    ORDER BY job_id
    LIMIT 1
    FOR UPDATE SKIP LOCKED
)
UPDATE shop.tx_jobs AS j
SET status = 'running',
    worker = 'worker-1',
    updated_at = now()
FROM next_job
WHERE j.job_id = next_job.job_id
RETURNING j.job_id, j.status, j.worker;
```

在 `job_id = 1` 为 `queued` 的初始状态下，输出：

```text
 job_id | status  |  worker
--------+---------+----------
      1 | running | worker-1
(1 row)
UPDATE 1
```

这条语句在一个原子操作中完成了“选一行、锁住它、改状态”。多个 worker 同时执行时，行锁保证同一行不会被两个 worker 同时选中；被其他 worker 锁住的行会被跳过，因此 worker 可以继续领取下一行，而不是排队等待。

但要注意“领取”与“处理”的边界：

- 如果 worker 需要在同一个事务里完成处理并提交结果，那么可以保持事务打开；此时 `SKIP LOCKED` 锁会一直持有到提交，其他 worker 不会拿到同一任务。
- 如果处理过程很长（调用外部服务、等待用户输入），不要一直开着事务。更常见的做法是：用一个短事务把状态改成 `running` 并提交，然后处理任务，完成后再改成 `done`。此时需要额外的租约/心跳/超时回收机制，否则 worker 崩溃后任务会永远停在 `running`。
- `SKIP LOCKED` 只解决“领取时的并发”，不自动提供“恰好一次”执行。外部副作用仍然需要幂等键、重试和去重（见 11.4.4 节和 11.6.4 节）。
- 如果所有候选任务都被锁住，查询返回 0 行；worker 应该稍后重试，而不是把“0 行”当成“没有任务”永久退出。
- 为了减少扫描，可以为队列表建立部分索引，例如：

```sql
CREATE INDEX tx_jobs_queued_idx
ON shop.tx_jobs (job_id)
WHERE status = 'queued';
```

任务领取后 `status` 不再是 `queued`，该索引只覆盖待处理任务，体积通常比全表索引小。

### 11.5.4 死锁

死锁是指两个或多个事务各自持有一些锁，又都在等待对方释放锁，形成循环等待。PostgreSQL 会定期检测死锁；检测到后，它会中止其中一个事务（称为 victim），让其他事务继续。被中止的事务会收到 `40P01`（`deadlock_detected`）错误。哪个事务成为 victim 不可预测，应用不能依赖“总是后启动的事务被杀”。

下面用两个账户互相转账构造死锁。先把演示数据恢复为两个账户各 1000：

```sql
UPDATE shop.tx_accounts
SET balance = 1000.00
WHERE account_id IN (1, 2);
```

会话 A 从账户 1 转到账户 2：

```sql
-- 会话 A
BEGIN;
UPDATE shop.tx_accounts SET balance = balance - 10 WHERE account_id = 1;
SELECT pg_sleep(2);
UPDATE shop.tx_accounts SET balance = balance + 10 WHERE account_id = 2;
COMMIT;
```

会话 B 反过来，从账户 2 转到账户 1：

```sql
-- 会话 B：与 A 同时开始
BEGIN;
UPDATE shop.tx_accounts SET balance = balance - 10 WHERE account_id = 2;
SELECT pg_sleep(2);
UPDATE shop.tx_accounts SET balance = balance + 10 WHERE account_id = 1;
COMMIT;
```

两个事务各自先锁住一行，然后都等待对方持有的行锁。PostgreSQL 检测到循环等待后中止其中一个。会话 B 可能得到如下输出（进程号、事务号和 tuple 位置每次运行都可能不同）：

```text
BEGIN
ERROR:  deadlock detected
DETAIL:  Process 12345 waits for ShareLock on transaction 1001; blocked by process 12346.
Process 12346 waits for ShareLock on transaction 1002; blocked by process 12345.
HINT:  See server log for query details.
CONTEXT:  while updating tuple (0,13) in relation "tx_accounts"
```

会话 A 的转账则正常提交。最终余额是账户 1 为 990、账户 2 为 1010：

```sql
SELECT account_id, balance
FROM shop.tx_accounts
WHERE account_id IN (1, 2)
ORDER BY account_id;
```

```text
 account_id | balance
------------+---------
          1 |  990.00
          2 | 1010.00
(2 rows)
```

如果被中止的是 A 而不是 B，结果会是账户 1 为 1010、账户 2 为 990；无论谁被中止，总余额不变，但失败事务的调用方必须知道需要重试。

死锁的预防和处置：

1. **按固定顺序获取锁。** 如果所有转账都先锁 `account_id` 较小的行，再锁较大的行，就不会形成环。例如：

```sql
BEGIN;
SELECT account_id
FROM shop.tx_accounts
WHERE account_id IN (1, 2)
ORDER BY account_id
FOR UPDATE;
UPDATE shop.tx_accounts SET balance = balance - 10 WHERE account_id = 1;
UPDATE shop.tx_accounts SET balance = balance + 10 WHERE account_id = 2;
COMMIT;
```

注意，加锁顺序最终取决于执行计划和锁的获取过程；`ORDER BY ... FOR UPDATE` 是常用写法，但复杂查询仍应通过实际测试确认加锁顺序。

2. **缩短事务。** 不要在事务中等待用户输入、调用慢速外部服务或做大量无关计算。锁持有时间越短，形成循环等待的概率越低。
3. **使用 `lock_timeout`。** 给锁等待设置上限，超时后快速失败并重试，避免无限期挂起。
4. **对 `40P01` 和 `40001` 做有限次重试。** 重试时要有退避和抖动，并确保事务可安全重放。
5. **不要在事务中先做大量写入再等待锁。** 死锁被中止时，整个事务回滚，前面的写入也会丢失。
6. **观察日志和监控。** 打开 `log_lock_waits` 和合适的 `deadlock_timeout`，定期查看 `pg_stat_database.deadlocks`。

`deadlock_timeout` 默认是 `1s`。它既决定 PostgreSQL 等待多久后开始检测死锁，也影响 `log_lock_waits` 的日志记录：一个查询等待锁超过 `deadlock_timeout` 时，如果 `log_lock_waits = on`，日志中会记录它等待了什么锁、被哪个进程阻塞。不要把这个值设得太小，否则正常的长查询会频繁触发检测和日志。

### 11.5.5 Advisory Lock

Advisory lock（咨询锁）是 PostgreSQL 提供的一类“应用自定义锁”：它不锁表、不锁行，而是锁一个由应用自己约定的整数标识符。PostgreSQL 只负责保证同一个标识符上的锁互斥或共享，至于这个标识符代表“某个用户”“某个定时任务”还是“某个迁移脚本”，完全由应用决定。

Advisory lock 有会话级和事务级两套 API：

| 函数 | 作用域 | 释放方式 | 说明 |
|------|--------|----------|------|
| `pg_advisory_lock(key bigint)` | 会话级 | `pg_advisory_unlock` 或会话结束 | 独占锁，阻塞等待 |
| `pg_advisory_lock(key1 int, key2 int)` | 会话级 | `pg_advisory_unlock(key1, key2)` 或会话结束 | 两个 32 位键组成一个标识符 |
| `pg_try_advisory_lock(...)` | 会话级 | 同上 | 不等待，立即返回 `boolean` |
| `pg_advisory_lock_shared(...)` | 会话级 | `pg_advisory_unlock_shared(...)` 或会话结束 | 共享锁，可与共享锁共存 |
| `pg_try_advisory_lock_shared(...)` | 会话级 | 同上 | 不等待的共享锁 |
| `pg_advisory_xact_lock(...)` | 事务级 | 事务提交或回滚时自动释放 | 没有显式 unlock 函数 |
| `pg_advisory_xact_lock_shared(...)` | 事务级 | 事务提交或回滚时自动释放 | 共享事务级锁 |
| `pg_try_advisory_xact_lock(...)` | 事务级 | 事务提交或回滚时自动释放 | 不等待的版本 |
| `pg_advisory_unlock_all()` | 会话级 | 立即释放当前会话持有的所有会话级 advisory lock | 返回 `void` |

会话级锁的关键特性：

- 它绑定到数据库连接，而不是事务。`ROLLBACK` 不会释放会话级 advisory lock；只有显式 `pg_advisory_unlock`、`pg_advisory_unlock_all()` 或连接断开才会释放。
- 同一个会话可以多次获取同一个 advisory lock；每次获取都需要一次对应的解锁，锁才真正释放。这意味着会话级锁是可重入的，但也容易因为漏解锁而泄漏。
- 事务级锁在事务结束时自动释放，包括 `COMMIT` 和 `ROLLBACK`，更适合“事务内只允许一个操作”的临界区。
- 共享锁之间不冲突；共享锁与独占锁冲突。所有使用该标识符的会话必须遵循同一套约定，否则 advisory lock 不会保护任何东西。

会话级锁的演示。会话 A 获取键 `42` 并保持 3 秒：

```sql
-- 会话 A
SELECT pg_advisory_lock(42);
SELECT pg_sleep(3);
SELECT pg_advisory_unlock(42);
```

会话 B 在 A 持有期间尝试非阻塞获取：

```sql
-- 会话 B
SELECT pg_try_advisory_lock(42) AS acquired;
```

输出：

```text
 acquired
----------
 f
(1 row)
```

A 解锁之后，B 再次尝试会得到 `t`：

```sql
SELECT pg_try_advisory_lock(42) AS acquired;
```

```text
 acquired
----------
 t
(1 row)
```

B 取得锁后必须负责释放：

```sql
SELECT pg_advisory_unlock(42);
```

事务级锁的演示。先开启事务并获取键 `43`，然后回滚：

```sql
BEGIN;
SELECT pg_advisory_xact_lock(43);
ROLLBACK;
```

回滚后，同一个会话立即尝试获取会话级锁：

```sql
SELECT pg_try_advisory_lock(43) AS acquired;
```

输出为 `t`，说明事务级锁已经随着 `ROLLBACK` 释放。注意这条语句本身获取的是会话级锁，演示结束后应再执行一次解锁：

```sql
SELECT pg_advisory_unlock(43);
```

Advisory lock 在 `pg_locks` 中可见。持有键 `4242` 时：

```sql
SELECT locktype, database, classid, objid, objsubid, mode, granted, pid
FROM pg_locks
WHERE locktype = 'advisory';
```

输出示例（`database` 和 `pid` 因实例和连接而异）：

```text
 locktype | database | classid | objid | objsubid |     mode      | granted |  pid
----------+----------+---------+-------+----------+---------------+---------+-------
 advisory |    16385 |       0 |  4242 |        1 | ExclusiveLock | t       | 78811
(1 row)
```

单键 `bigint` 形式使用 `classid = 键的高 32 位`、`objid = 键的低 32 位`、`objsubid = 1`；双键形式使用 `classid = key1`、`objid = key2`、`objsubid = 2`。排查时直接按 `locktype = 'advisory'` 和 `objid` 过滤即可。

Advisory lock 的典型用途：

- 防止同一个定时任务被多个实例同时执行：任务开始时 `pg_try_advisory_lock(任务编号)`，拿到锁的实例执行，其他实例跳过。
- 迁移脚本串行化：`BEGIN; SELECT pg_advisory_xact_lock(迁移编号); ... COMMIT;`，事务结束自动释放。
- 保护无法用行锁表达的“全局单例”操作，例如全量重建缓存、清理某个目录。注意它只提供互斥，不提供数据一致性检查；真正的业务约束仍应使用唯一约束、外键和事务。

Advisory lock 的坑：

- **连接池泄漏。** 会话级锁属于连接。应用从池里拿连接获取锁后忘记释放，连接归还池中，锁仍然存在；下一个请求可能复用该连接并意外持有锁。使用事务级锁，或在归还连接前显式 `pg_advisory_unlock_all()`，并确保异常路径也执行清理。
- **锁数量限制。** Advisory lock 也占用锁表空间，受 `max_locks_per_transaction` 和 `max_connections` 影响。不要用几万个细粒度 advisory lock 模拟行锁。
- **`LIMIT` 与函数求值顺序。** 下面这种写法可能锁住比预期更多的行，因为 PostgreSQL 不保证先执行 `LIMIT` 再对每一行调用函数：

```sql
-- 不要依赖这种写法只锁 2 行
SELECT pg_advisory_lock(job_id)
FROM shop.tx_jobs
LIMIT 2;
```

需要精确控制时，先把键选出来，再逐把加锁：

```sql
SELECT pg_advisory_lock(job_id)
FROM (
    SELECT job_id
    FROM shop.tx_jobs
    ORDER BY job_id
    LIMIT 2
) AS t;
```

- **不能替代约束。** Advisory lock 只对遵守约定的代码有效；另一个不获取锁的会话仍然可以修改数据。不要把“应用记得加锁”当成数据库完整性保障。

### 11.5.6 锁等待、超时与快速失败

等待锁可能让请求无限期挂起，尤其是在 DDL、批量任务或异常长事务存在时。PostgreSQL 提供几种超时参数，它们的区别如下：

| 参数 | 作用范围 | 默认值 | 超时后的 SQLSTATE / 行为 | 典型用途 |
|------|----------|--------|--------------------------|----------|
| `lock_timeout` | 单次锁等待 | `0`（不限制） | `55P03`，语句被取消；事务进入 aborted 状态 | DDL、迁移、在线任务避免长时间排队 |
| `statement_timeout` | 单条语句执行时间 | `0`（不限制） | `57014`，语句被取消；事务可能进入 aborted 状态 | 防止慢查询、误写的笛卡尔积拖垮连接 |
| `idle_in_transaction_session_timeout` | 事务中空闲（`idle in transaction`）时间 | `0`（不限制） | `25P03`，连接被终止 | 清理连接池泄漏、忘记提交的事务 |
| `transaction_timeout` | 整个事务从开始到结束的总时长（PG17+） | `0`（不限制） | `25P04`，连接被终止 | 防止跨多条语句的长事务长期占用资源 |

`lock_timeout` 的演示。会话 A 锁住 `tx_accounts` 中的一行并保持 3 秒：

```sql
-- 会话 A
BEGIN;
SELECT account_id, balance FROM shop.tx_accounts WHERE account_id = 1 FOR UPDATE;
SELECT pg_sleep(3);
COMMIT;
```

会话 B 在 A 持有锁期间设置 500 毫秒锁超时并尝试锁定同一行：

```sql
-- 会话 B
SET lock_timeout = '500ms';
BEGIN;
SELECT account_id, balance FROM shop.tx_accounts WHERE account_id = 1 FOR UPDATE;
```

约 500 毫秒后，B 得到：

```text
ERROR:  canceling statement due to lock timeout
```

此时 B 的事务处于 aborted 状态，需要 `ROLLBACK` 后才能继续。`lock_timeout` 只限制“等待锁”的时间，不限制语句拿到锁之后的执行时间；语句拿到锁后如果执行很久，仍由 `statement_timeout` 管理。

`statement_timeout` 的演示：

```sql
SET statement_timeout = '500ms';
SELECT pg_sleep(2);
```

输出：

```text
ERROR:  canceling statement due to statement timeout
```

`statement_timeout` 按单条语句计算，`SET` 之后只影响当前会话；可以随时用 `RESET statement_timeout;` 恢复。它不等于“整个请求超时”，一个请求包含多条语句时，每条语句都可能各自用满超时时间。

`idle_in_transaction_session_timeout` 的演示：

```sql
SET idle_in_transaction_session_timeout = '500ms';
BEGIN;
SELECT 1;
-- 然后等待约 1 秒，再尝试 COMMIT
```

超过 500 毫秒后，连接会被服务器终止：

```text
FATAL:  terminating connection due to idle-in-transaction timeout
```

此时连接已经断开，必须重新连接。这个参数专门处理“事务开着但什么也不做”的会话，是连接池场景中非常重要的保护措施。

`transaction_timeout` 是 PostgreSQL 17 引入的参数（`PG17+`），它限制整个事务从 `BEGIN` 到 `COMMIT`/`ROLLBACK` 的总时长，而不仅是单条语句或空闲时间。例如：

```sql
SET transaction_timeout = '1s';
BEGIN;
SELECT pg_sleep(2);
```

会得到：

```text
FATAL:  terminating connection due to transaction timeout
```

这个参数同样会终止连接，而不只是取消当前语句；它适合限制“不断执行短语句但事务一直不结束”的长事务。旧版本没有 `transaction_timeout`，需要依靠 `statement_timeout`、`idle_in_transaction_session_timeout` 和应用层事务超时来实现类似保护。

超时参数可以在多个层级设置：

```sql
-- 当前会话
SET statement_timeout = '30s';
SET lock_timeout = '2s';
SET idle_in_transaction_session_timeout = '5min';

-- 某个角色（对之后新建的连接生效；假设已有应用角色 app_user）
ALTER ROLE app_user SET statement_timeout = '30s';
ALTER ROLE app_user SET lock_timeout = '2s';

-- 整个数据库（对之后新建的连接生效）
ALTER DATABASE pgbook SET idle_in_transaction_session_timeout = '5min';

-- 只对当前事务生效，事务结束后恢复
BEGIN;
SET LOCAL lock_timeout = '500ms';
-- ...
COMMIT;
```

对于迁移脚本，推荐设置 `lock_timeout` 而不是无限等待：如果拿不到 `ACCESS EXCLUSIVE`，让迁移快速失败、稍后重试，比把整张表的读写都堵住更安全。对于在线服务，`statement_timeout` 和 `idle_in_transaction_session_timeout` 通常应作为默认配置，而不是等到故障后再手动设置。

需要中止或终止会话时，可以使用：

```sql
-- 取消当前查询，事务可能继续处于 aborted 状态
SELECT pg_cancel_backend(12345);

-- 终止整个连接，事务自动回滚，锁被释放
SELECT pg_terminate_backend(12345);
```

这两个函数需要相应权限（超级用户、会话所有者，或拥有 `pg_signal_backend` 角色）。执行前先用 11.7 节的方法确认 PID、阻塞链和会话状态，不要凭猜测批量终止连接。`pg_terminate_backend` 会让该连接上的事务回滚，未提交的写入全部丢失；对于执行关键任务的会话，应优先联系业务方或等待其自然结束。

## 11.6 应用层一致性、序列化失败与重试

数据库事务提供原子性和隔离级别，但应用代码仍然需要处理并发冲突。尤其是 `READ COMMITTED` 下“先查后改”的竞态、`REPEATABLE READ`/`SERIALIZABLE` 下的序列化失败，以及重试带来的幂等问题，都是生产系统中最常见的并发缺陷来源。

### 11.6.1 检查后写入的竞态

考虑一个排班约束：任何时刻至少有一名医生在岗。`tx_doctors` 表有两名医生，初始都在岗。应用代码可能会这样写：

```sql
-- 应用层逻辑（错误示例）
SELECT count(*) FROM shop.tx_doctors WHERE on_call;
-- 如果 count > 1，则执行：
UPDATE shop.tx_doctors SET on_call = false WHERE doctor_id = 1;
```

两个并发请求都读到 `count = 2`，于是都认为“可以下线一人”，分别把医生 1 和医生 2 设为 `false`，最终没有任何医生在岗。这就是“检查后写入”（check-then-act）竞态：检查语句和更新语句之间没有原子性，`READ COMMITTED` 也不会阻止两个事务基于同一个旧快照做决定。

这类问题不能靠“把两条 SQL 放进一个事务”解决，因为默认的 `READ COMMITTED` 不会让两个事务的普通 `SELECT` 互相阻塞。常见解决方案如下：

| 方案 | 做法 | 适用场景 | 代价与注意 |
|------|------|----------|------------|
| 行锁串行化 | 用 `SELECT ... FOR UPDATE` 锁住所有相关行，再做检查和更新 | 相关行数量少、能确定锁定范围 | 锁范围要一致，否则仍可能死锁；在 RR/SERIALIZABLE 下可能需重试 |
| 唯一/排他约束 | 用唯一索引、部分唯一索引或排他约束直接禁止冲突状态 | 约束能用索引表达 | 约束表达能力强，但复杂聚合条件（如“至少一人”）难以直接表达 |
| 可串行化隔离 | 使用 `SERIALIZABLE`，冲突时重试 | 复杂读写依赖、写偏斜 | 需要应用层重试；吞吐量可能下降 |
| Advisory lock | 对“排班”这类全局资源使用统一键加锁 | 全局单例、跨表协调 | 所有写路径都必须遵守约定；连接池注意释放 |
| 表锁 | `LOCK TABLE ... IN SHARE ROW EXCLUSIVE MODE` 等 | 极少数需要整表串行化的管理操作 | 阻塞范围大，不适合高并发 OLTP |

用行锁实现“至少一名医生在岗”的示例：

```sql
BEGIN;

-- 按固定顺序锁定所有相关行，防止两个事务同时检查后修改
SELECT doctor_id, on_call
FROM shop.tx_doctors
ORDER BY doctor_id
FOR UPDATE;

-- 应用检查：SELECT count(*) FROM shop.tx_doctors WHERE on_call;
-- 如果只剩一名在岗，则拒绝将当前医生设为下线；否则执行：
UPDATE shop.tx_doctors
SET on_call = false
WHERE doctor_id = 1;

COMMIT;
```

关键点：

- 两个事务都必须先锁定**同一组行**，并且按相同顺序锁定；否则可能一个锁医生 1、另一个锁医生 2，形成死锁。
- 第二个事务的 `SELECT ... FOR UPDATE` 会等待第一个事务提交；在 `READ COMMITTED` 下，等待结束后它会看到第一个事务提交后的最新行版本（返回更新后的行），因此应用检查能看到“只剩一名在岗”，从而拒绝第二次下线。
- 如果使用 `REPEATABLE READ` 或 `SERIALIZABLE`，等待后可能直接收到 `40001`，此时应回滚并重试整个事务，而不是继续使用旧快照。
- 行锁只锁住“当前存在的医生行”；如果允许并发插入新医生或删除医生，还要考虑插入/删除带来的幻读问题。此时唯一约束、`SERIALIZABLE` 或锁住一个固定的“排班锁”行（或使用 advisory lock）更可靠。

能用约束表达的规则优先用约束。例如“同一医生同一时段只能有一个已预约号源”：

```sql
CREATE TABLE IF NOT EXISTS shop.tx_appointments (
    appointment_id integer GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    doctor_id integer NOT NULL REFERENCES shop.tx_doctors(doctor_id),
    slot text NOT NULL,
    status text NOT NULL CHECK (status IN ('booked', 'cancelled'))
);

CREATE UNIQUE INDEX tx_appointments_doctor_slot_booked_idx
ON shop.tx_appointments (doctor_id, slot)
WHERE status = 'booked';
```

两个并发插入都试图创建同一医生同一时段的 `booked` 记录时，唯一索引会让其中一个失败，应用捕获唯一冲突（`23505`）并返回“已被预约”，不需要先查询再插入。部分唯一索引的 `WHERE` 条件必须与业务状态一致；如果状态会变化（例如从 `booked` 变成 `cancelled`），更新状态时也要考虑索引冲突。

### 11.6.2 可重试错误与重试边界

并发事务可能返回多种错误。应用不应该把所有数据库错误都当成“重试一次就好”，而应该区分：

| SQLSTATE | 条件名 | 典型场景 | 是否重试 |
|----------|--------|----------|----------|
| `40001` | `serialization_failure` | `REPEATABLE READ` 下并发更新同一行；`SERIALIZABLE` 下读写依赖冲突 | 重试整个事务（有限次、带退避） |
| `40P01` | `deadlock_detected` | 两个事务循环等待锁 | 重试整个事务 |
| `55P03` | `lock_not_available` | `NOWAIT` 拿不到锁，或 `lock_timeout` 超时 | 可重试，但应带退避；也可能应该快速失败 |
| `57014` | `query_canceled` | `statement_timeout` 超时，或用户/管理员取消 | 视业务而定；如果事务被取消，通常回滚后重试；用户主动取消则不要重试 |
| `25P02` | `in_failed_sql_transaction` | 事务已经进入 aborted 状态，还继续执行语句 | 不能重试当前语句；必须先 `ROLLBACK`，再决定是否重试整个事务 |
| `25P03` | `idle_in_transaction_session_timeout` | 事务中空闲过久，连接被终止 | 重新连接后重试（如果操作可重放） |
| `25P04` | `transaction_timeout` | 事务总时长超限，连接被终止（PG17+） | 重新连接后重试或拆小事务 |
| `23505` | `unique_violation` | 唯一约束冲突 | 通常不是“重试同一语句”；应查询现有记录或返回业务错误 |
| `40002` | `transaction_integrity_constraint_violation` | 延迟约束在提交时失败 | 修复数据后重试；不要盲目重试 |

几个重要原则：

1. **重试单位是整个事务，不是失败的那条 SQL。** 在 `SERIALIZABLE` 下，一条 `SELECT` 可能返回 `40001`；在 `REPEATABLE READ` 下，`UPDATE` 可能返回 `40001`；延迟约束可能在 `COMMIT` 时才返回 `40001`。无论哪种情况，事务的状态和已执行的写入都可能不完整，必须回滚并从 `BEGIN` 重新执行业务逻辑。
2. **`COMMIT` 也可能失败。** 例如 `DEFERRABLE INITIALLY DEFERRED` 约束在提交时检查失败，或者可串行化事务在提交阶段发现冲突。应用不能只捕获 `BEGIN`/`SELECT`/`UPDATE` 阶段的错误，还要把 `COMMIT` 放进重试范围。
3. **不要在事务内部做外部副作用。** 发邮件、调用支付网关、写 Redis 等操作无法随数据库事务一起回滚。重试事务可能导致副作用重复执行。正确做法是把“待发送消息”写入 outbox 表，与业务写入同事务提交，再由后台 worker 投递（见 11.6.4 节）。
4. **区分“可重试”和“不可重试”。** 唯一约束冲突、检查约束失败、语法错误、权限错误通常不应重试；序列化失败、死锁、锁超时可以考虑重试。重试要有最大次数、退避和抖动，不能无限循环。
5. **事务必须可安全重放。** 重试会重新读取数据、重新计算并重新写入。应用不能在事务外缓存“已经检查过”的结论；每次重试都应重新执行完整逻辑。

### 11.6.3 重试伪代码

下面是一个与具体语言无关的重试模板。假设业务函数 `do_business()` 负责在一个事务内完成所有数据库操作：

```text
function run_with_retry(max_attempts):
    attempt = 0
    while true:
        attempt = attempt + 1
        try:
            BEGIN
            result = do_business()   -- 所有读、写都在同一个事务内
            COMMIT
            return result
        catch error:
            ROLLBACK
            code = sqlstate(error)
            if code in ('40001', '40P01', '55P03'):
                if attempt >= max_attempts:
                    raise error
                sleep(backoff(attempt) + random_jitter())
                continue
            if code == '57014':
                -- statement_timeout 或管理员取消：只有业务允许重试时才重试
                if attempt >= max_attempts or is_user_cancel(error):
                    raise error
                sleep(backoff(attempt) + random_jitter())
                continue
            raise error   -- 其他错误直接抛出，不要盲目重试
```

实现时需要注意：

- `BEGIN`、`COMMIT`、`ROLLBACK` 由数据库驱动或连接池管理时，要确保异常路径不会把连接留在 aborted 状态。很多连接池在归还连接前会执行 `ROLLBACK`，但应用仍应显式结束事务。
- `backoff` 可以是指数退避，例如 100ms、200ms、400ms、800ms，并设置上限（如 5 秒）；`random_jitter()` 用来避免大量客户端在同一时刻重试，造成“惊群”。
- 重试次数不宜过多。对实时请求，通常 3–5 次；对后台任务，可以更多，但要有总超时和告警。
- `statement_timeout` 触发的 `57014` 不一定适合自动重试：如果查询本身很慢，重试只会再次超时；如果是因为偶发锁等待，重试可能成功。应结合业务语义和指标决定。
- 在 `READ COMMITTED` 下，死锁和锁超时也会让事务进入 aborted 状态（如果发生在事务块中），因此同样需要回滚后重试整个事务。
- 重试日志应记录 SQLSTATE、尝试次数、业务键、耗时和最终结果；监控 `40001`/`40P01` 的速率可以提前发现热点行和锁顺序问题。

### 11.6.4 幂等与重试安全

11.4.4 节已经介绍了幂等键和唯一约束的基本原理；这里从“重试安全”的角度补充几个实践要点。

**场景：请求已提交，但响应丢失。** 客户端调用“支付 50 元”接口，数据库事务已经提交，但网络在返回响应前断开。客户端重试同一个请求。如果服务端只是再次执行“扣款”，就会扣两次。解决办法是让每个请求带一个唯一的 `request_id`，并在数据库中建立唯一约束：

```sql
CREATE TABLE IF NOT EXISTS shop.tx_payment_requests (
    request_id text PRIMARY KEY,
    account_id integer NOT NULL REFERENCES shop.tx_accounts(account_id),
    amount numeric(12,2) NOT NULL CHECK (amount > 0),
    created_at timestamptz NOT NULL DEFAULT now()
);
```

处理逻辑：

```sql
BEGIN;

-- 首次请求：插入成功，返回一行；重复请求：冲突，不返回行
INSERT INTO shop.tx_payment_requests (request_id, account_id, amount)
VALUES ('req-1001', 1, 50.00)
ON CONFLICT (request_id) DO NOTHING
RETURNING request_id, account_id, amount;

-- 应用判断：
-- 如果 RETURNING 返回一行，说明这是首次处理，继续在同一事务中扣款；
-- 如果没有返回行，说明请求已处理过，跳过扣款，查询已有结果返回。
UPDATE shop.tx_accounts
SET balance = balance - 50.00
WHERE account_id = 1;

COMMIT;
```

这段逻辑的原子性来自“插入请求记录”和“扣款”在同一个事务中：如果扣款失败（例如余额不足、检查约束失败），事务回滚，请求记录也会被删除，客户端重试时可以重新处理；如果事务提交成功，请求记录和扣款同时生效，重试时 `ON CONFLICT DO NOTHING` 不会返回行，应用跳过扣款。并发重试时，唯一索引会让后到的插入等待先到的事务结束：先到提交则后到冲突跳过，先到回滚则后到插入成功。

实际系统通常还需要保存请求状态和响应内容（例如 `status`、`result`），并在重复请求时直接返回已保存的结果；上面的最小示例只演示幂等键和事务边界。

**Outbox 模式。** 如果业务事务还需要通知外部系统（发消息、发邮件、调用第三方），不要在事务内直接调用外部接口，而是把“待发送事件”写入同一数据库中的 outbox 表：


```sql
CREATE TABLE IF NOT EXISTS shop.tx_outbox (
    event_id text PRIMARY KEY,
    event_type text NOT NULL,
    payload jsonb NOT NULL,
    sent_at timestamptz
);
```
```sql
BEGIN;

UPDATE shop.tx_accounts
SET balance = balance - 50.00
WHERE account_id = 1;

INSERT INTO shop.tx_outbox (event_id, event_type, payload)
VALUES ('evt-1001', 'payment_completed', '{"request_id":"req-1001","amount":50.00}');

COMMIT;
```

后台 worker 读取未发送的 outbox 记录，发送成功后标记为已发送；如果 worker 崩溃，可以重试发送。外部系统必须能够按 `event_id` 去重，因为 outbox 通常提供“至少一次”投递，而不是“恰好一次”。这正是分布式系统中的现实：数据库事务无法覆盖外部服务，应用只能用幂等键和去重表把“至少一次”变成业务上的安全重试。

**唯一约束与 `ON CONFLICT` 的注意事项：**

- `ON CONFLICT DO NOTHING` 只对唯一约束或排他约束冲突生效；如果冲突目标是部分唯一索引，必须写出对应的 `WHERE` 条件，否则 PostgreSQL 可能找不到匹配的仲裁索引。
- `ON CONFLICT DO UPDATE` 在冲突时会执行更新并返回行，即使数据没有变化；它适合 upsert，不适合用来判断“是否首次插入”。如果需要区分首次插入和更新，可以先用 `ON CONFLICT DO NOTHING` 插入，再根据返回行数决定是否执行更新。
- `ON CONFLICT` 不能保证“业务逻辑只执行一次”，它只保证约束层面的冲突处理；如果后续还有外部副作用，仍需要幂等键。
- 序列值不参与事务回滚，重试可能让自增主键出现空洞；这不是幂等失败，只是 ID 不连续，不应为此拒绝重试。
- 如果请求处理失败并回滚，请求记录也会回滚，下一次重试可以重新插入并处理；这通常是期望行为。

## 11.7 并发监控与故障排查

并发问题的现场往往转瞬即逝。PostgreSQL 提供了 `pg_stat_activity`、`pg_locks`、`pg_stat_database` 等视图，以及锁等待日志，帮助回答三个问题：谁在运行、谁在等待、谁阻塞了谁。

### 11.7.1 `pg_stat_activity`：会话与等待事件

`pg_stat_activity` 每个后端连接一行，常用列包括：

| 列 | 含义 |
|----|------|
| `pid` | 后端进程 ID；终止/取消会话时使用 |
| `datname` | 数据库名 |
| `usename` | 用户名 |
| `application_name` | 客户端设置的应用程序名 |
| `client_addr` | 客户端 IP；本地连接可能为空 |
| `backend_start` | 连接建立时间 |
| `xact_start` | 当前事务开始时间；不在事务中则为空 |
| `query_start` | 当前语句开始时间 |
| `state_change` | 最近一次状态变化时间 |
| `wait_event_type` | 等待事件大类，如 `Lock`、`LWLock`、`IO`、`Client`、`Timeout`、`Activity` |
| `wait_event` | 具体等待事件，如 `transactionid`、`relation`、`tuple`、`ClientRead` |
| `state` | 会话状态：`active`、`idle`、`idle in transaction`、`idle in transaction (aborted)` 等 |
| `backend_xid` | 当前事务的 xid；只读事务可能为空 |
| `backend_xmin` | 当前事务持有的 xmin 快照边界，影响 VACUUM 清理 |
| `query` | 最近执行的 SQL 文本（可能被截断） |

查看当前数据库的所有会话：

```sql
SELECT pid,
       usename,
       application_name,
       state,
       wait_event_type,
       wait_event,
       now() - xact_start AS xact_age,
       left(query, 80) AS query
FROM pg_stat_activity
WHERE datname = current_database()
ORDER BY xact_start NULLS LAST;
```

状态为 `idle in transaction` 的会话表示事务已经开启但当前没有执行语句；这可能是应用在等待用户输入、网络调用或连接池泄漏。状态为 `idle in transaction (aborted)` 表示事务中发生了错误但应用还没有执行 `ROLLBACK`。这两种状态都会持有事务期间取得的锁和快照，是长事务和锁等待的常见根源。

查找被阻塞的会话：

```sql
SELECT a.pid,
       a.usename,
       a.state,
       a.wait_event_type,
       a.wait_event,
       pg_blocking_pids(a.pid) AS blocked_by,
       left(a.query, 80) AS query
FROM pg_stat_activity AS a
WHERE a.datname = current_database()
  AND cardinality(pg_blocking_pids(a.pid)) > 0;
```

在一个会话 A 锁定 `tx_jobs` 的 `job_id = 1`、会话 B 等待该行锁的实验中，输出类似：

```text
  pid  | usename | state  | wait_event_type |  wait_event   | blocked_by |                           query
-------+---------+--------+-----------------+---------------+------------+------------------------------------------------------------
 79112 | root    | active | Lock            | transactionid | {79109}    | SELECT job_id FROM shop.tx_jobs WHERE job_id=1 FOR UPDATE;
(1 row)
```

`wait_event_type = 'Lock'`、`wait_event = 'transactionid'` 表示正在等待一个事务级锁（通常是行锁对应的事务 ID）；`blocked_by = {79109}` 表示阻塞者的 PID。如果存在多级阻塞，可以用递归 CTE 展开阻塞链：

```sql
WITH RECURSIVE wait_tree AS (
    SELECT a.pid,
           a.usename,
           a.state,
           a.wait_event_type,
           a.wait_event,
           pg_blocking_pids(a.pid) AS blocked_by,
           1 AS depth
    FROM pg_stat_activity AS a
    WHERE a.datname = current_database()
      AND cardinality(pg_blocking_pids(a.pid)) > 0

    UNION ALL

    SELECT b.pid,
           b.usename,
           b.state,
           b.wait_event_type,
           b.wait_event,
           pg_blocking_pids(b.pid),
           wt.depth + 1
    FROM wait_tree AS wt
    JOIN pg_stat_activity AS b ON b.pid = ANY (wt.blocked_by)
    WHERE wt.depth < 5
)
SELECT * FROM wait_tree
ORDER BY depth, pid;
```

没有阻塞时该查询返回 0 行；存在阻塞时，`depth` 越小的行越靠近最初的等待者，`blocked_by` 指向更上游的阻塞者。`pg_blocking_pids` 是排查锁等待最直接的工具，通常比手工解析 `pg_locks` 更快。

### 11.7.2 `pg_locks`：锁的明细

`pg_locks` 每个被持有的锁或正在等待的锁一行，常用列包括 `locktype`、`database`、`relation`、`page`、`tuple`、`virtualxid`、`transactionid`、`classid`、`objid`、`objsubid`、`pid`、`mode`、`granted`、`fastpath`、`waitstart`。`granted = false` 表示该会话正在等待这把锁。

查看当前未被授予的锁：

```sql
SELECT pid,
       locktype,
       relation::regclass AS relation,
       mode,
       granted
FROM pg_locks
WHERE NOT granted;
```

在上面的阻塞实验中，输出为：

```text
  pid  |   locktype    | relation |   mode    | granted
-------+---------------+----------+-----------+---------
 79112 | transactionid |          | ShareLock | f
(1 row)
```

这里 `locktype = 'transactionid'` 表示等待某个事务 ID 上的 `ShareLock`，这是行级写锁等待的常见表现；`relation` 为空是因为锁对象不是表。表级锁等待会显示 `locktype = 'relation'` 和具体的 `relation` 名称。Advisory lock 等待显示 `locktype = 'advisory'`。

`pg_locks` 只展示锁本身，不直接告诉你“谁在等谁”；结合 `pg_blocking_pids` 和 `pg_stat_activity` 才能还原阻塞链。常见的排查顺序是：

1. 用 `pg_stat_activity` 找到 `state = 'active'` 且 `wait_event_type = 'Lock'` 的会话。
2. 用 `pg_blocking_pids(pid)` 找到阻塞者 PID。
3. 用 `pg_stat_activity` 查看阻塞者的 `state`、`xact_start`、`query`：它是在执行长查询、空闲事务中，还是也在等待别人？
4. 必要时用 `pg_locks` 确认锁类型和模式（表锁、行锁、advisory lock）。
5. 决定等待、取消当前查询，还是终止阻塞会话。

### 11.7.3 死锁与锁等待日志

PostgreSQL 的日志是排查偶发死锁和锁等待的重要证据。相关参数：

- `deadlock_timeout`：默认 `1s`。锁等待超过这个时间后，PostgreSQL 会启动死锁检测，并在开启 `log_lock_waits` 时记录等待日志。
- `log_lock_waits`：设为 `on` 后，查询等待锁超过 `deadlock_timeout` 会记录日志。默认关闭。
- `log_line_prefix`：日志行前缀，建议包含时间、PID、用户、数据库和客户端地址，便于关联会话。
- `log_min_messages` / `log_min_error_statement`：控制错误语句是否记录；生产环境通常至少记录 `error`。

锁等待日志通常包含等待的锁类型、阻塞者 PID、等待队列和当前语句。例如（前缀取决于 `log_line_prefix` 配置）：

```text
LOG:  process 12345 still waiting for ShareLock on transaction 1001 after 1000.123 ms
DETAIL:  Process holding the lock: 12346. Wait queue: 12345.
CONTEXT:  while updating tuple (0,13) in relation "tx_accounts"
STATEMENT:  UPDATE shop.tx_accounts SET balance = balance - 10 WHERE account_id = 2;
```

死锁发生时，日志中会出现 `deadlock detected`，并列出两个（或多个）进程互相等待的详情。psql 端看到的是 `ERROR: deadlock detected`，完整的 `DETAIL` 和 `CONTEXT` 在服务器日志中更可靠；如果日志被截断，优先检查 `log_line_prefix` 和日志级别。

需要注意：

- 死锁日志中的进程号和事务号是动态的，不要把某个具体数字写进告警规则；应按错误码 `40P01` 和日志模式匹配。
- `deadlock_timeout` 不是“死锁发生后的检测延迟”这么简单：它也是锁等待日志的阈值。把它调小会增加检测频率和日志量；调大则死锁被发现得更晚。
- 如果应用经常遇到 `40001` 但没有死锁，日志中不一定会出现 `deadlock detected`；应通过应用指标和 `log_min_error_statement` 观察序列化失败。
- 生产环境建议记录慢查询和锁等待，但不要记录所有语句的完整参数，以免日志泄露敏感数据或膨胀。

### 11.7.4 常见并发故障与处置

**1. 大量会话卡在同一个 `ACCESS EXCLUSIVE` 锁上。** 通常是 DDL、`TRUNCATE`、`VACUUM FULL` 或迁移脚本在等待表锁，而它后面的普通查询又被 `ACCESS EXCLUSIVE` 排队阻塞。处置：

- 用 `pg_blocking_pids` 找到持锁者和等待者；确认持锁者是在执行长事务还是空闲事务。
- 如果持锁者是 `idle in transaction`，联系应用回滚或终止连接；如果是迁移，评估是否等待。
- 对迁移脚本设置 `lock_timeout`，让它在拿不到锁时快速失败，避免阻塞后续所有查询。
- 不要在没有确认的情况下 `pg_terminate_backend` 关键业务会话；优先 `pg_cancel_backend` 取消当前查询。

**2. 死锁频繁发生。** 检查应用是否以不同顺序更新同一组行；检查是否有事务在持有锁后等待外部资源；检查是否在一个事务中做了太多不相关操作。修复锁顺序、缩短事务，并对 `40P01` 重试。监控 `pg_stat_database.deadlocks`：

```sql
SELECT datname, xact_commit, xact_rollback, deadlocks, blks_hit, blks_read
FROM pg_stat_database
WHERE datname = current_database();
```

`deadlocks` 是累计值，重启或统计重置后清零；应看增长速率而不是绝对值。`blks_hit / (blks_hit + blks_read)` 可以作为缓存命中率的粗略指标，但它不能替代对具体查询的分析。

**3. 大量 `idle in transaction` 会话。** 通常是连接池配置不当、应用忘记提交/回滚、或者在事务中等待用户输入。这些会话会持有锁和旧快照，阻止 VACUUM 清理死元组。处置：

- 设置 `idle_in_transaction_session_timeout` 和 `transaction_timeout`（PG17+）。
- 检查应用代码是否在事务中调用外部 HTTP 服务、发送消息或等待用户操作。
- 在连接池归还连接时确保执行 `ROLLBACK`；对泄漏的连接设置最大生命周期。
- 用 `pg_stat_activity` 查看 `backend_xmin` 和 `xact_start`，定位最早的长事务。

**4. 序列化失败率升高。** `40001` 不是数据库故障，而是隔离级别在保护一致性。检查热点行、热点范围查询和事务持续时间；减少事务内的读写范围；对可重试事务实现退避重试；如果业务允许，评估是否降低隔离级别（但不要用降低隔离级别来掩盖写偏斜）。`SERIALIZABLE` 下所有事务都应准备好重试，不能只在“偶尔出错”时补一个 try/catch。

**5. 锁内存或连接数耗尽。** 每个事务持有的锁数量受 `max_locks_per_transaction` 限制；大量 advisory lock、批量更新或分区表操作可能耗尽锁表空间。监控 `pg_locks` 行数、`max_locks_per_transaction` 和 `max_connections`；不要用大量会话级 advisory lock 模拟行锁；批量操作要分批提交。

**6. 长事务导致 VACUUM 无法清理。** 一个长时间运行的事务或复制槽会持有旧快照，使 `VACUUM` 无法删除对该快照仍可见的死元组，导致表膨胀。监控 `pg_stat_activity.backend_xmin`、复制槽 `xmin`、`pg_stat_activity.xact_start`；为长事务设置超时；不要在业务高峰执行长时间只读事务或 `pg_dump` 全库导出。

并发问题没有“银弹”。最可靠的策略是：用约束表达数据规则，用短事务减少锁持有时间，用一致的锁顺序和有限重试处理冲突，用监控和日志定位热点，并在设计阶段就考虑隔离级别和幂等性。


## 11.8 VACUUM、MVCC 清理与事务 ID 冻结

前面几节讨论的是“事务正在运行时”的可见性与锁。但 MVCC 还有一个必须面对的后续问题：事务提交以后，旧行版本、被删除的行、被覆盖的索引项并不会立刻从磁盘上消失。PostgreSQL 把这些清理工作交给 `VACUUM` 和自动清理进程 `autovacuum`。理解它们，才能解释为什么表会膨胀、为什么长事务会拖慢整个库、为什么 `n_dead_tup` 有时不可信，以及为什么数据库会突然因为事务 ID 回绕风险而变得紧张。

```mermaid
flowchart LR
    A["UPDATE / DELETE<br/>产生新版本或标记删除"] --> B["旧行版本成为<br/>dead tuple"]
    B --> C{"还有旧快照<br/>需要看到它吗？"}
    C -- "是" --> D["VACUUM 暂时保留<br/>dead but not yet removable"]
    C -- "否" --> E["VACUUM 回收空间<br/>供后续复用"]
    E --> F["表文件通常不缩小<br/>只回收页内空间"]
    F --> G["VACUUM FULL / REPACK<br/>重写表"]
    G --> H["磁盘空间返还操作系统"]
```

### 11.8.1 死元组、HOT 更新与表膨胀

在 MVCC 中，`UPDATE` 不是原地修改行，而是写入一个新版本，并把旧版本标记为不可见；`DELETE` 也不会立刻抹掉行，而是把行标记为已删除。旧版本就是**死元组（dead tuple）**。只要还有某个事务的快照可能看到旧版本，VACUUM 就不能删除它。

用第 11 章开头的 `shop.tx_versioned` 观察一下物理位置的变化：

```sql
SELECT ctid, doc_id, title, version
FROM shop.tx_versioned
WHERE doc_id = 1;

UPDATE shop.tx_versioned
SET version = version + 1
WHERE doc_id = 1;

SELECT ctid, doc_id, title, version
FROM shop.tx_versioned
WHERE doc_id = 1;
```

```text
 ctid  | doc_id |  title   | version
-------+--------+----------+---------
 (0,1) |      1 | 并发编程 |       1
(1 row)

UPDATE 1
 ctid  | doc_id |  title   | version
-------+--------+----------+---------
 (0,2) |      1 | 并发编程 |       2
(1 row)
```

`ctid` 是行在页面中的物理位置 `(页号, 行指针号)`。更新后，查询看到的是 `(0,2)` 的新版本，`(0,1)` 的旧版本仍然留在页面上，只是对当前快照不可见。再执行 `VACUUM` 后，旧版本会被清理，但当前版本不会被搬到 `(0,1)`，所以 `ctid` 仍然是 `(0,2)`。这也是为什么**不能把 `ctid` 当成业务主键**：它会在更新、`VACUUM FULL`、`REPACK` 等操作后变化。

如果更新不涉及任何被索引的列，并且页面上还有足够空间，PostgreSQL 可以把新版本放在同一个页面中，复用原来的行指针，这种优化叫 **HOT（Heap-Only Tuple）更新**。HOT 更新不需要向索引插入新条目，可以显著降低索引膨胀和写入成本；但它仍然会产生死元组，仍然需要 VACUUM 清理。表上的 `fillfactor` 存储参数可以预留页面空间，提高 HOT 更新的机会，例如：

```sql
ALTER TABLE shop.tx_jobs SET (fillfactor = 80);
```

`fillfactor` 不是越低越好：预留空间越多，表占用的页面越多，顺序扫描需要读取的页也越多。默认堆表 `fillfactor=100`，对更新频繁且索引列不常变化的表，可以按实际更新模式适度调低，并通过 `pg_stat_user_tables` 观察 HOT 更新比例：

```sql
SELECT relname,
       n_tup_upd,
       n_tup_hot_upd,
       round(100.0 * n_tup_hot_upd / NULLIF(n_tup_upd, 0), 1) AS hot_pct
FROM pg_stat_user_tables
WHERE schemaname = 'shop'
  AND relname = 'tx_versioned';
```

注意，`pg_stat_user_tables` 中的计数是统计信息，更新有延迟。刚执行完一条 `UPDATE` 立刻查询，可能看到 `n_tup_upd = 0`；不要用一次即时查询判断 HOT 比例，应在统计刷新后观察一段时间的趋势。

死元组、页内空闲空间、索引中的旧条目以及行迁移共同造成**表膨胀（bloat）**。膨胀的直接后果是表和索引占用更多页面，缓存命中率下降，顺序扫描和索引扫描都要读更多数据；对更新/删除频繁的表，这种影响会逐渐累积。`pg_stat_user_tables` 的 `n_live_tup`、`n_dead_tup` 只是估计值，适合做趋势监控，不适合作为精确审计。需要精确了解表的死元组比例时，可以使用 `pgstattuple` 扩展（它会实际扫描表，属于较重的诊断操作，不要在业务高峰频繁执行）：

```sql
CREATE EXTENSION IF NOT EXISTS pgstattuple;

SELECT table_len,
       tuple_count,
       dead_tuple_count,
       dead_tuple_percent,
       free_percent
FROM pgstattuple('shop.tx_vacuum_demo');
```

在下面 `tx_vacuum_demo` 的演示数据上，输出为：

```text
 table_len | tuple_count | dead_tuple_count | dead_tuple_percent | free_percent
-----------+-------------+------------------+--------------------+--------------
   1212416 |        2500 |             2500 |              47.84 |         2.38
(1 row)
```

`table_len` 是表文件字节数，约 1184 kB；2500 行活元组和 2500 行死元组各占约 48%。注意 `free_percent` 只统计页面内的空闲空间，不等于“死元组占用的空间”：死元组占用的空间只有在 VACUUM 回收后才会变成可复用空间。

### 11.8.2 VACUUM 做什么、不做什么

`VACUUM` 的主要工作包括：

- 扫描表页面，清理对所有事务快照都不可见的死元组，并把行指针标记为可复用；
- 清理索引中的死条目，减少索引扫描需要跳过的无效项；
- 更新可见性映射（visibility map），标记全可见页面和全冻结页面，为 index-only scan 和后续 VACUUM 跳过页面创造条件；
- 在需要时冻结足够老的事务 ID 和多事务 ID；
- 更新空闲空间映射（FSM），让后续插入可以复用已回收的空间；
- 默认会截断表末尾完全为空的页面（可用 `TRUNCATE` 选项控制），但**不会**把表中间的空闲空间返还操作系统；
- 不更新优化器统计信息，除非同时指定 `ANALYZE`，或者由 autovacuum 同时执行分析。

`VACUUM` 也**不**做这些事：它不重写仍然存活的行，不保证缩小表文件，不删除仍然可能被旧快照看到的死元组，也不替代 `ANALYZE`、约束或备份。

下面创建一个关闭了 autovacuum 的演示表，制造一批死元组并分析统计信息：

```sql
DROP TABLE IF EXISTS shop.tx_vacuum_demo;

CREATE TABLE shop.tx_vacuum_demo (
    id integer PRIMARY KEY,
    payload text
) WITH (autovacuum_enabled = false);

INSERT INTO shop.tx_vacuum_demo
SELECT g, repeat('x', 200)
FROM generate_series(1, 5000) AS g;

DELETE FROM shop.tx_vacuum_demo WHERE id % 2 = 0;

ANALYZE shop.tx_vacuum_demo;
```

这里关闭 `autovacuum_enabled` 只是为了让演示结果稳定、可重复；生产环境不应为了“方便观察”而随意关闭 autovacuum。执行后查看统计信息：

```sql
SELECT relname, n_live_tup, n_dead_tup,
       last_vacuum, last_autovacuum, last_analyze
FROM pg_stat_user_tables
WHERE schemaname = 'shop'
  AND relname = 'tx_vacuum_demo';

SELECT pg_size_pretty(pg_relation_size('shop.tx_vacuum_demo')) AS size_before;
SELECT count(*) AS rows_now FROM shop.tx_vacuum_demo;
```

```text
    relname     | n_live_tup | n_dead_tup | last_vacuum | last_autovacuum |         last_analyze
----------------+------------+------------+-------------+-----------------+-------------------------------
 tx_vacuum_demo |       2500 |          0 |             |                 | 2026-12-18 10:03:09.337092+08
(1 row)

 size_before
-------------
 1184 kB
(1 row)

 rows_now
----------
     2500
(1 row)
```

这里有一个很容易误导人的现象：表里明明有 2500 个死元组，`n_dead_tup` 却显示 0。原因是统计信息中的死元组计数由 VACUUM/ANALYZE 更新，并不是对表文件的实时精确计数；`ANALYZE` 只更新优化器统计，并不清理死元组。因此，判断是否真的存在死元组，不能只看 `n_dead_tup`，应结合 `pgstattuple`、`VACUUM (VERBOSE)` 或业务层面的写入模式。

执行 `VACUUM (VERBOSE)`，可以看到清理过程的关键信息：

```sql
VACUUM (VERBOSE) shop.tx_vacuum_demo;
```

输出很长（还包括 TOAST 表的信息），节选关键行：

```text
INFO:  vacuuming "pgbook.shop.tx_vacuum_demo"
INFO:  finished vacuuming "pgbook.shop.tx_vacuum_demo": index scans: 1
pages: 0 removed, 148 remain, 148 scanned (100.00% of total), 0 eagerly scanned
tuples: 2500 removed, 2500 remain, 0 are dead but not yet removable
...
visibility map: 148 pages set all-visible, 0 pages set all-frozen (0 were all-visible)
index scan needed: 148 pages from table (100.00% of total) had 2500 dead item identifiers removed
...
VACUUM
```

`pages: 0 removed, 148 remain` 说明 VACUUM 没有删除页面，只是回收了页面内的死元组空间；因为活行分布在所有页面上，不能简单地把末尾页面截断。`tuples: 2500 removed, 2500 remain` 表示清理了 2500 个死元组、保留了 2500 个活元组。`visibility map` 行表示 148 个页面被标记为 all-visible，这对 index-only scan 很重要。

再查一次统计信息和表大小：

```sql
SELECT relname, n_live_tup, n_dead_tup, last_vacuum, last_autovacuum
FROM pg_stat_user_tables
WHERE schemaname = 'shop'
  AND relname = 'tx_vacuum_demo';

SELECT pg_size_pretty(pg_relation_size('shop.tx_vacuum_demo')) AS size_after_vacuum;
```

```text
    relname     | n_live_tup | n_dead_tup |         last_vacuum          | last_autovacuum
----------------+------------+------------+------------------------------+-----------------
 tx_vacuum_demo |       2500 |          0 | 2026-12-18 10:03:09.34042+08 | 
(1 row)

 size_after_vacuum
-------------------
 1184 kB
(1 row)
```

`last_vacuum` 被更新，表大小仍然是 1184 kB。VACUUM 回收的空间留在文件内部供后续 INSERT/UPDATE 复用；如果业务表之后不再增长，这部分空间会一直占着磁盘。

要真正把空间还给操作系统，需要重写表。最传统的方法是 `VACUUM FULL`：

```sql
VACUUM FULL shop.tx_vacuum_demo;
SELECT pg_size_pretty(pg_relation_size('shop.tx_vacuum_demo')) AS size_after_vacuum_full;
```

```text
VACUUM
 size_after_vacuum_full
------------------------
 592 kB
(1 row)
```

`VACUUM FULL` 会新建表文件、把活行复制过去并重建索引，因此能显著缩小文件；代价是持有 `ACCESS EXCLUSIVE` 锁，阻塞所有读写和 DDL，需要额外的磁盘空间，执行时间也远长于普通 VACUUM。它不会自动更新优化器统计信息，必要时应在之后执行 `ANALYZE`。生产环境应把 `VACUUM FULL` 安排在维护窗口，或者使用下面介绍的 `REPACK`。

**VACUUM 不能在事务块内执行。** 这是常见错误：

```sql
BEGIN;
VACUUM shop.tx_vacuum_demo;
ROLLBACK;
```

```text
BEGIN
ERROR:  VACUUM cannot run inside a transaction block
ROLLBACK
```

原因是 VACUUM 需要管理自己的快照和清理边界，不能成为用户事务的一部分。`VACUUM FULL` 同样不能在事务块内执行。批处理脚本如果要调用 VACUUM，应使用自动提交连接，或使用 `vacuumdb` 工具。

`VACUUM` 的常用选项：

| 选项 | 作用 | 典型场景 |
|---|---|---|
| `FULL` | 重写表并重建索引，返还磁盘空间 | 维护窗口、严重膨胀 |
| `FREEZE` | 积极冻结旧元组，等价于把冻结年龄阈值设为 0 | 冻结维护、回绕风险排查 |
| `VERBOSE` | 输出每张表的详细清理信息 | 诊断“为什么没清理掉” |
| `ANALYZE` | 清理后同时执行 ANALYZE | 批量导入/大量更新后 |
| `SKIP_LOCKED` | 拿不到锁就跳过该表，不等待 | 在线维护脚本，避免被 DDL 卡住 |
| `INDEX_CLEANUP { AUTO \| ON \| OFF }` | 控制是否清理索引死条目；`OFF` 用于回绕紧急情况 | 紧急降低 VACUUM 时间，不用于日常 |
| `TRUNCATE` | 是否截断末尾空页，默认开启 | 大量删除后释放文件尾部空间 |
| `PARALLEL integer` | 并行清理索引 | 大表、多索引、I/O 充足 |
| `BUFFER_USAGE_LIMIT size` | 限制 VACUUM 使用的缓冲区 | 控制对共享缓冲区的冲击 |
| `DISABLE_PAGE_SKIPPING` | 不跳过已知全可见页面 | 诊断或特殊冻结场景 |

`VACUUM` 与 `VACUUM FULL` 的对比：

| 特性 | `VACUUM` | `VACUUM FULL` |
|---|---|---|
| 是否重写表 | 否，只清理页面内死元组 | 是，复制活行到新文件 |
| 主要锁 | `SHARE UPDATE EXCLUSIVE` | `ACCESS EXCLUSIVE` |
| 是否阻塞普通 SELECT/INSERT/UPDATE/DELETE | 通常不阻塞 | 全部阻塞 |
| 是否返还磁盘空间 | 只截断末尾空页，通常文件不缩小 | 是，文件明显缩小 |
| 额外磁盘空间 | 很小 | 需要约等于表+索引的空间 |
| 是否能在事务块内执行 | 不能 | 不能 |
| 典型用途 | 日常清理、防止膨胀和回绕 | 严重膨胀、维护窗口 |

### 11.8.3 自动清理（autovacuum）与参数

生产环境不应该依赖人工定时执行 VACUUM。PostgreSQL 的 autovacuum 守护进程会启动若干 worker，自动执行 VACUUM 和 ANALYZE。默认参数如下（以本机 PostgreSQL 19 为例）：

| 参数 | 默认值 | 说明 |
|---|---:|---|
| `autovacuum` | `on` | 是否启用自动清理 |
| `autovacuum_naptime` | `60s` | launcher 两次检查之间的间隔 |
| `autovacuum_max_workers` | `3` | 同时运行的 autovacuum worker 上限 |
| `autovacuum_vacuum_threshold` | `50` | 触发 VACUUM 的死元组基础阈值 |
| `autovacuum_vacuum_scale_factor` | `0.2` | 触发 VACUUM 的死元组比例阈值 |
| `autovacuum_analyze_threshold` | `50` | 触发 ANALYZE 的变更行数基础阈值 |
| `autovacuum_analyze_scale_factor` | `0.1` | 触发 ANALYZE 的变更比例阈值 |
| `autovacuum_vacuum_insert_threshold` | `1000` | 触发插入后 VACUUM 的基础阈值 |
| `autovacuum_vacuum_insert_scale_factor` | `0.2` | 触发插入后 VACUUM 的比例阈值 |
| `autovacuum_vacuum_cost_delay` | `2ms` | autovacuum 成本限流后的休眠时间 |
| `autovacuum_vacuum_cost_limit` | `-1` | 成本上限；`-1` 表示继承 `vacuum_cost_limit`（默认 200） |
| `vacuum_cost_page_hit` | `1` | 命中缓冲区的页面成本 |
| `vacuum_cost_page_miss` | `2` | 未命中缓冲区的页面成本 |
| `vacuum_cost_page_dirty` | `20` | 弄脏页面的成本 |
| `maintenance_work_mem` | `64MB` | 维护操作可用内存 |
| `autovacuum_freeze_max_age` | `200000000` | 触发防回绕 autovacuum 的事务年龄 |
| `autovacuum_multixact_freeze_max_age` | `400000000` | 触发防回绕 autovacuum 的多事务年龄 |

触发条件可以近似写成：

```text
VACUUM 触发：dead_tuples > autovacuum_vacuum_threshold
                              + autovacuum_vacuum_scale_factor * reltuples
ANALYZE 触发：changed_tuples > autovacuum_analyze_threshold
                               + autovacuum_analyze_scale_factor * reltuples
插入后 VACUUM 触发：inserted_tuples > autovacuum_vacuum_insert_threshold
                                    + autovacuum_vacuum_insert_scale_factor * reltuples
```

这意味着对大表来说，默认 20% 的比例阈值可能太宽松。例如一张 1000 万行的表，默认要积累约 200 万个死元组才会触发 VACUUM；在此之前，表和索引可能已经明显膨胀。对于更新/删除频繁的大表，可以只对该表调整存储参数：

```sql
ALTER TABLE shop.tx_jobs SET (
    autovacuum_vacuum_scale_factor = 0.02,
    autovacuum_vacuum_threshold = 100,
    autovacuum_analyze_scale_factor = 0.05,
    autovacuum_vacuum_cost_limit = 1000
);
```

这些表级参数只影响 `shop.tx_jobs`，不会改变全局默认值。调整成本限制会加快 autovacuum，但也会增加 I/O 压力，应结合磁盘和延迟监控逐步调整。反过来，`autovacuum_enabled = false` 只应在受控的批量导入等短时间场景使用，导入结束后应恢复并手动执行 `VACUUM (ANALYZE)`；长期关闭 autovacuum 会导致膨胀、统计信息过期和事务 ID 回绕风险。

监控 autovacuum 的常用方式：

```sql
-- 当前正在运行的 autovacuum worker
SELECT pid, state, wait_event_type, wait_event, query
FROM pg_stat_activity
WHERE query LIKE 'autovacuum:%';

-- 正在进行的 VACUUM 进度
SELECT pid, phase, heap_blks_total, heap_blks_scanned,
       heap_blks_vacuumed, index_vacuum_count, num_dead_tuples
FROM pg_stat_progress_vacuum;

-- 最近一次自动清理/分析时间
SELECT relname, last_vacuum, last_autovacuum, last_analyze,
       n_live_tup, n_dead_tup, n_mod_since_analyze
FROM pg_stat_user_tables
WHERE schemaname = 'shop'
ORDER BY n_dead_tup DESC;
```

`pg_stat_progress_vacuum` 只在 VACUUM 正在运行时显示行；`heap_blks_total`、`heap_blks_scanned`、`heap_blks_vacuumed` 可以用来估算进度，`index_vacuum_count` 表示索引清理轮次。`log_autovacuum_min_duration` 默认是 `10min`（600000 ms），超过该时长的 autovacuum 会写入服务器日志；如果发现 autovacuum 经常超时或长时间运行，可以结合日志和 `pg_stat_activity` 分析。

命令行工具 `vacuumdb` 适合运维脚本：

```bash
# 只清理并分析一张表，输出详细信息
vacuumdb -h 127.0.0.1 -p 5433 -U root -d pgbook -t shop.tx_jobs --analyze --verbose

# 清理整个数据库并分析（不要与业务高峰的 VACUUM FULL 混淆）
vacuumdb -h 127.0.0.1 -p 5433 -U root -d pgbook --analyze

# 冻结整个数据库（用于维护窗口，执行前评估 I/O 影响）
vacuumdb -h 127.0.0.1 -p 5433 -U root -d pgbook --freeze --verbose
```

### 11.8.4 事务 ID 冻结、回绕与多事务 ID

PostgreSQL 的事务 ID（XID）是 32 位无符号整数，空间约为 42 亿。如果一直递增而不回收，最终会回绕到旧值，导致旧行版本被误认为来自“未来事务”，破坏可见性。PostgreSQL 用**冻结（freeze）**解决这个问题：当一个元组的插入事务已经足够老，VACUUM 会把它的 `xmin` 标记为特殊的冻结事务 ID，表示“对所有事务都可见，不需要再比较 XID”。每个表在 `pg_class.relfrozenxid` 中记录该表最老的未冻结 XID，每个数据库在 `pg_database.datfrozenxid` 中记录数据库级别的最老 XID。`age()` 函数返回某个 XID 距离当前事务 ID 的年龄，年龄越大越接近回绕风险。

相关参数（PostgreSQL 19 默认值）：

| 参数 | 默认值 | 含义 |
|---|---:|---|
| `vacuum_freeze_min_age` | `50000000` | 元组 XID 至少多老才值得冻结 |
| `vacuum_freeze_table_age` | `150000000` | 表年龄超过该值时，VACUUM 执行更积极的整表冻结扫描 |
| `autovacuum_freeze_max_age` | `200000000` | 表年龄达到该值时触发防回绕 autovacuum |
| `vacuum_failsafe_age` | `1600000000` | 接近回绕时的紧急保护阈值，VACUUM 会跳过索引清理以尽快完成 |
| `vacuum_multixact_freeze_min_age` | `5000000` | MultiXact 的最小冻结年龄 |
| `vacuum_multixact_freeze_table_age` | `150000000` | MultiXact 的表级积极冻结阈值 |
| `autovacuum_multixact_freeze_max_age` | `400000000` | MultiXact 的防回绕 autovacuum 阈值 |
| `vacuum_multixact_failsafe_age` | `1600000000` | MultiXact 的紧急保护阈值 |

监控数据库和表的年龄：

```sql
-- 当前数据库的事务 ID 年龄
SELECT datname, datfrozenxid, age(datfrozenxid) AS xid_age,
       datminmxid, mxid_age(datminmxid) AS mxid_age
FROM pg_database
WHERE datname = current_database();

-- 年龄最大的表（按 relfrozenxid 排序）
SELECT relname,
       age(relfrozenxid) AS xid_age,
       mxid_age(relminmxid) AS mxid_age
FROM pg_class
WHERE relkind IN ('r', 'm', 't')
ORDER BY age(relfrozenxid) DESC
LIMIT 10;
```

示例输出（数值随实例变化）：

```text
 datname | datfrozenxid | xid_age | datminmxid | mxid_age
---------+--------------+---------+------------+----------
 pgbook  |          654 |     543 |          1 |        3
(1 row)

    relname     | xid_age | mxid_age
----------------+---------+----------
 pg_toast_2604  |     543 |        3
 ...
```

这里 `xid_age` 只有几百，远低于 `autovacuum_freeze_max_age`，说明数据库还很“年轻”。生产库应持续监控该值，而不是等到日志出现回绕警告才处理。`VACUUM (FREEZE)` 可以强制积极冻结：

```sql
VACUUM (FREEZE, VERBOSE) shop.tx_vacuum_demo;
```

`VACUUM (FREEZE)` 不是日常清理的替代品：它会让 VACUUM 扫描整张表并尽可能冻结所有足够老的元组，I/O 和 WAL 成本更高。日常应该让 autovacuum 按阈值逐步冻结；只有在排查回绕、刚完成大批量数据导入/迁移或维护窗口需要时，才手动执行 `VACUUM (FREEZE)`。`vacuumdb --freeze` 也提供同样的能力。

当年龄接近 `vacuum_failsafe_age` 时，PostgreSQL 会进入**防回绕紧急模式**：VACUUM 可能跳过索引清理以尽快推进 `relfrozenxid`，避免数据库因为无法分配新 XID 而停止服务。这不是正常状态，而是最后的安全网；一旦看到相关日志，应尽快安排维护，检查长事务、复制槽和 autovacuum 是否被阻塞。`VACUUM (INDEX_CLEANUP OFF)` 可以手动触发类似的“先冻结、后清索引”策略，但同样只应用于紧急情况。

除了事务 ID，行级共享锁还会产生 **MultiXact ID**。例如多个事务同时对同一行执行 `FOR SHARE` 或 `FOR KEY SHARE`，PostgreSQL 会用 MultiXact 记录这些锁持有者。MultiXact ID 也会回绕，因此有 `relminmxid`、`datminmxid`、`mxid_age()` 和对应的冻结参数。日常监控中，如果 `mxid_age` 持续增长，应检查是否有大量共享行锁、长事务或复制槽阻止清理。

### 11.8.5 谁阻止了 VACUUM 清理？

VACUUM 只能删除“对所有可能看到它的事务都不可见”的元组。只要还有一个活跃事务持有旧快照，VACUUM 就必须保留该快照可能看到的死元组。这个最老的快照通常称为 `OldestXmin`。下面的实验用两个会话演示长事务如何阻止清理。

为了演示，先准备一张 1000 行的表：

```sql
DROP TABLE IF EXISTS shop.tx_long_vac;

CREATE TABLE shop.tx_long_vac (
    id integer PRIMARY KEY,
    payload text
);

INSERT INTO shop.tx_long_vac
SELECT g, repeat('z', 100)
FROM generate_series(1, 1000) AS g;
```

会话 A 开启事务并保持快照 4 秒：

```sql
BEGIN;
SELECT count(*) FROM shop.tx_long_vac;
SELECT pg_sleep(4);
COMMIT;
```

会话 B 在 A 尚未结束时删除一半数据并执行 VACUUM：

```sql
DELETE FROM shop.tx_long_vac WHERE id <= 500;
VACUUM (VERBOSE) shop.tx_long_vac;
```

会话 B 的 VACUUM 输出中会出现：

```text
INFO:  vacuuming "pgbook.shop.tx_long_vac"
INFO:  finished vacuuming "pgbook.shop.tx_long_vac": index scans: 0
pages: 0 removed, 18 remain, 18 scanned (100.00% of total), 0 eagerly scanned
tuples: 0 removed, 1000 remain, 500 are dead but not yet removable
```

`500 are dead but not yet removable` 明确说明：有 500 个死元组因为旧快照而不能清理。等会话 A 提交后，再执行同样的 VACUUM：

```text
INFO:  vacuuming "pgbook.shop.tx_long_vac"
INFO:  finished vacuuming "pgbook.shop.tx_long_vac": index scans: 1
pages: 0 removed, 18 remain, 18 scanned (100.00% of total), 0 eagerly scanned
tuples: 500 removed, 500 remain, 0 are dead but not yet removable
```

旧快照结束后，500 个死元组被清理。这个现象在生产中非常常见，但“长事务”不一定表现为一条运行很久的 SQL；以下情况都可能持有旧快照或阻止清理：

1. **长时间运行的查询或事务**：报表查询、`pg_dump`、批量任务、交互式事务。
2. **`idle in transaction` 会话**：应用开启事务后等待用户输入、调用外部 HTTP 服务或忘记提交。
3. **复制槽（replication slot）**：逻辑复制槽或物理复制槽的 `xmin`/`catalog_xmin` 可能阻止删除，尤其是失活的逻辑复制槽。
4. **预备事务（prepared transaction）**：两阶段提交中已经 `PREPARE` 但尚未 `COMMIT PREPARED`/`ROLLBACK PREPARED` 的事务会持有锁和 XID。
5. **逻辑解码/CDC**：逻辑复制槽需要保留旧行版本以解码变更。

排查持有旧快照的会话：

```sql
SELECT pid, usename, application_name, state,
       xact_start, now() - xact_start AS xact_age,
       backend_xmin, age(backend_xmin) AS xmin_age,
       query
FROM pg_stat_activity
WHERE backend_xmin IS NOT NULL
  AND pid <> pg_backend_pid()
ORDER BY age(backend_xmin) DESC;
```

`backend_xmin` 表示该会话当前快照的最老 XID，`age(backend_xmin)` 越大，对 VACUUM 的阻碍越严重。`state = 'idle in transaction'` 且 `backend_xmin` 很老，是典型的“忘记提交”或“事务中等待外部资源”的信号。不要仅凭 `state` 判断：正在执行的只读查询也可能持有旧快照。

复制槽：

```sql
SELECT slot_name, plugin, slot_type, database, active,
       xmin, catalog_xmin,
       age(xmin) AS xmin_age,
       age(catalog_xmin) AS catalog_xmin_age
FROM pg_replication_slots
ORDER BY age(xmin) DESC NULLS LAST;
```

如果发现失活的逻辑复制槽导致 `xmin_age` 持续增长，应确认订阅端状态，必要时删除或重建复制槽；不要长期保留不再使用的槽。预备事务：

```sql
SELECT gid, prepared, owner, database, transaction
FROM pg_prepared_xacts;
```

`max_prepared_transactions` 默认是 0，即默认禁用预备事务；如果应用或中间件启用了两阶段提交，必须监控 `pg_prepared_xacts`，及时提交或回滚遗留事务。

处理原则：

- 给应用设置 `idle_in_transaction_session_timeout` 和 `transaction_timeout`（PG17+）；
- 不要在一个事务里调用外部 HTTP/RPC、发送消息或等待用户输入；
- 监控 `backend_xmin`、复制槽年龄、`pg_prepared_xacts`；
- 对确实需要长时间运行的只读报表，考虑使用只读副本或专用分析库，避免阻塞主库清理；
- 不要用频繁的 `VACUUM FULL` 来“解决”长事务导致的清理问题；应先消除旧快照。

### 11.8.6 REPACK：PostgreSQL 19 的表重写与在线整理

> **版本说明**：`REPACK` 是 PostgreSQL 19 新增的 SQL 命令。PostgreSQL 18 及更早版本没有该语句（执行会得到 `ERROR: syntax error at or near "REPACK"`）；在旧版本中可以使用 `VACUUM FULL`、`CLUSTER`，或安装 `pg_repack` 扩展。

`REPACK` 通过把表重写到一个新文件来回收死元组占用的空间，并可以把空间返还操作系统。与 `VACUUM FULL` 相比，它提供了 `CONCURRENTLY` 在线模式和 `USING INDEX` 聚类能力。基本语法：

```sql
REPACK [ ( option [, ...] ) ] [ table_name [ ( column_name [, ...] ) ] [ USING INDEX [ index_name ] ] ];
REPACK [ ( option [, ...] ) ] USING INDEX;
```

选项包括 `VERBOSE`、`ANALYZE`、`CONCURRENTLY`。一个普通重写示例：

```sql
CREATE TABLE shop.tx_repack_demo (
    id integer PRIMARY KEY,
    payload text
);

INSERT INTO shop.tx_repack_demo
SELECT g, repeat('y', 200)
FROM generate_series(1, 5000) AS g;

DELETE FROM shop.tx_repack_demo WHERE id % 2 = 0;

SELECT pg_size_pretty(pg_relation_size('shop.tx_repack_demo')) AS size_before;

REPACK (VERBOSE, ANALYZE) shop.tx_repack_demo;

SELECT pg_size_pretty(pg_relation_size('shop.tx_repack_demo')) AS size_after_repack;
```

```text
 size_before
-------------
 1184 kB
(1 row)

INFO:  repacking "shop.tx_repack_demo" in physical order
...
INFO:  analyzing "shop.tx_repack_demo"
INFO:  "tx_repack_demo": scanned 74 of 74 pages, containing 2500 live rows and 0 dead rows; ...
INFO:  finished analyzing table "pgbook.shop.tx_repack_demo"
...
REPACK

 size_after_repack
-------------------
 592 kB
(1 row)
```

表从 1184 kB 缩小到 592 kB，`REPACK (ANALYZE)` 同时完成了分析。注意：`REPACK` 的 `VERBOSE` 输出是诊断信息，不同版本/数据分布下具体数字可能变化，但核心行为是重写表并回收空间。

`REPACK` 的关键行为和限制：

- 默认对目标表加 `ACCESS EXCLUSIVE` 锁，阻塞所有读写；`CONCURRENTLY` 在大部分阶段使用 `SHARE UPDATE EXCLUSIVE`，最后交换文件时短暂获取 `ACCESS EXCLUSIVE`。
- `REPACK (CONCURRENTLY)` **不是 MVCC 安全的**：在重写开始前已经取得快照的并发事务，在 REPACK 提交后可能看到表为空。它适合没有长事务/旧快照的在线维护场景，不适合与长报表或旧快照共存。
- `CONCURRENTLY` 需要表有主键或可用的索引 replica identity；不能用于物化视图、UNLOGGED 表、分区表、系统表/TOAST 表、非 heap 表等；并发期间执行 DDL 可能导致失败；并发修改量过大也可能失败。
- `USING INDEX` 会按指定索引的物理顺序重写表（聚类）；不指定索引时按物理顺序重写。索引聚类是一次性的，后续更新不会自动保持顺序。
- `REPACK (ANALYZE)` 目前只支持单个非分区表，且不能在事务块、函数、过程或 `DO` 块中执行；`CONCURRENTLY` 也不能在事务块中执行。普通带表名的 `REPACK` 可以在事务块内执行，但分区表的 `REPACK` 不允许在事务块内执行。
- 需要 `MAINTAIN` 权限（PostgreSQL 19 的权限模型）；表上存在无效索引时 `REPACK` 会拒绝执行，需要先删除或重建无效索引。
- 需要足够的临时磁盘空间，至少约等于表加索引的大小；`USING INDEX` 若选择排序方式还可能额外需要排序文件。
- `REPACK` 会推进 `relfrozenxid` 和 `relminmxid`，但**不应用来防止事务 ID 回绕**：它重写整张表和所有索引，耗时远长于 VACUUM，而且可能失败；防止回绕应使用 VACUUM。
- 可以通过 `pg_stat_progress_repack` 查看进度；`CONCURRENTLY` 还会使用逻辑解码，需要受 `max_repack_replication_slots` 等参数约束。

对比几种表整理方式：

| 方式 | 是否重写 | 主要锁 | 在线性 | 适用场景 |
|---|---|---|---|---|
| `VACUUM` | 否 | `SHARE UPDATE EXCLUSIVE` | 高，通常不阻塞 DML | 日常清理、防止膨胀和回绕 |
| `VACUUM FULL` | 是 | `ACCESS EXCLUSIVE` | 低，完全阻塞 | 维护窗口，严重膨胀，旧版本可用 |
| `REPACK`（PG19+） | 是 | `ACCESS EXCLUSIVE` | 低 | 维护窗口，替代 `VACUUM FULL`，支持 `USING INDEX` |
| `REPACK (CONCURRENTLY)`（PG19+） | 是 | 大部分 `SHARE UPDATE EXCLUSIVE`，短暂 `ACCESS EXCLUSIVE` | 较高，但不是 MVCC 安全 | 无长事务的在线维护 |
| `CLUSTER` | 是 | `ACCESS EXCLUSIVE` | 低 | 按索引重排表，传统方案 |

`REPACK` 不是“更快的 VACUUM”，也不是“无锁的 VACUUM FULL”。选择工具时要看目标：如果目标是回收空间且可以接受短暂阻塞，`REPACK`/`VACUUM FULL` 合适；如果目标是日常清理和防止回绕，应该用 `VACUUM`/autovacuum；如果目标是在线整理且业务能容忍并发快照的限制，再考虑 `REPACK (CONCURRENTLY)`，并先确认没有长事务、旧快照和失活复制槽。

## 11.9 并发最佳实践

把前面各节的经验整理成一份可执行的检查清单。并发正确性不是靠“记得加锁”，而是靠事务边界、约束、隔离级别、锁策略、重试和监控共同保证。

### 11.9.1 事务边界：短、明确、无外部等待

- 一个事务只包含必要的数据库操作；不要在事务中调用 HTTP 服务、发送消息、等待用户输入或执行大文件处理。
- 使用连接池时，确保每次归还连接前执行 `COMMIT` 或 `ROLLBACK`；不要把处于 `idle in transaction` 的连接放回池中。
- 对交互式操作设置 `idle_in_transaction_session_timeout`；对整体事务设置 `transaction_timeout`（PG17+）；对单条语句设置 `statement_timeout`。
- 批量导入/更新分批提交，避免一个事务修改数百万行导致锁、WAL 和回滚段压力；需要原子性时再合并事务。
- 需要部分回滚时使用 `SAVEPOINT`，但不要在循环中滥用大量 savepoint；错误发生后 `ROLLBACK TO SAVEPOINT`，完成后 `RELEASE SAVEPOINT`。

### 11.9.2 隔离级别：按不变量选择

| 隔离级别 | 能避免 | 仍可能出现 | 适用场景 |
|---|---|---|---|
| `READ COMMITTED` | 脏读 | 不可重复读、幻读、写偏斜、丢失更新 | PostgreSQL 默认；大多数 OLTP 短事务 |
| `REPEATABLE READ` | 脏读、不可重复读、幻读（PostgreSQL 的快照隔离） | 写偏斜、序列化异常 | 需要稳定快照的只读/混合事务 |
| `SERIALIZABLE` | 上述异常，包括写偏斜 | 序列化失败（`40001`），需要重试 | 多行不变量、并发业务规则 |

`REPEATABLE READ` 在 PostgreSQL 中提供快照隔离，能避免不可重复读和幻读，但**不能**自动避免写偏斜；不要把“可重复读”误解为“所有并发问题都解决”。`SERIALIZABLE` 使用 SSI 检测危险结构，冲突时主动中止事务并返回 `40001`；应用必须对整个事务做重试。对只读报表可以使用 `READ ONLY`；在 `SERIALIZABLE` 下只读事务也可以使用 `DEFERRABLE` 来减少冲突（但会等待安全快照，不适合交互式请求）。

### 11.9.3 用约束表达规则

能用数据库约束表达的规则，不要只依赖应用层的“先查再改”：

- `PRIMARY KEY` / `UNIQUE` / 部分唯一索引：防止重复和并发插入冲突；
- `CHECK`：防止非法状态和负余额；
- `FOREIGN KEY`：保证引用完整性，并帮助规划锁策略；
- `EXCLUSION`：防止时间/范围重叠（例如同一医生同一时段不能有两个预约）；
- `DEFERRABLE` 约束：只在批量交换唯一值等确实需要延迟检查的场景使用，并注意它会把错误推迟到提交时；
- `ON CONFLICT`：把“插入或跳过/更新”变成原子语句，避免并发下的重复键异常；
- 迁移时可以用 `ADD CONSTRAINT ... NOT VALID` 先加约束（不扫描全表），再 `VALIDATE CONSTRAINT`（较低锁）；但 `NOT VALID` 期间新数据仍受约束检查。

### 11.9.4 加锁策略

- 只锁定必要的行，尽量使用 `FOR UPDATE` / `FOR NO KEY UPDATE` / `FOR SHARE` 中语义最弱且足够的一种；外键检查相关场景了解 `FOR KEY SHARE` 的用途。
- 多行加锁保持固定顺序（例如按主键排序后逐行锁定）；避免不同事务以不同顺序更新同一组行。
- 对队列使用 `FOR UPDATE SKIP LOCKED`，避免多个 worker 抢同一任务；对“拿不到就返回”的场景使用 `NOWAIT`。
- 对跨多行的业务不变量，优先考虑单行锁（固定的锁行）、唯一/排他约束或 `SERIALIZABLE`；advisory lock 适合“同一业务键串行化”，不适合替代大量行锁。
- 为锁等待设置 `lock_timeout`，避免无限等待；为 DDL 设置 `lock_timeout`，失败后重试，而不是让迁移阻塞所有查询。
- 不要在事务中先拿行锁再调用外部服务；锁的持有时间应包括应用处理时间，必须尽量缩短。
- `LOCK TABLE` 只在确实需要表级锁时使用，并了解它与 DML、VACUUM 的冲突；普通业务不要随意升级到表锁。

### 11.9.5 重试与幂等

- 可重试 SQLSTATE：`40001`（序列化失败）、`40P01`（死锁）；`55P03`（`NOWAIT`/`SKIP LOCKED` 等拿不到锁）、`57014`（语句超时）是否重试取决于业务语义。
- 不可盲目重试：`23505` 唯一冲突通常要返回业务错误或走幂等分支；`23503` 外键冲突、`23514` CHECK 冲突、`22012` 除零等是确定性错误，重试没有意义。
- 重试必须从整个事务开始，不能在已经中止的事务中继续执行语句（会得到 `25P02`）；使用连接池时先 `ROLLBACK` 再重试。
- 重试要有上限、指数退避和随机抖动，避免惊群；对非幂等操作使用幂等键（唯一约束 + 请求表）或 outbox。
- 外部系统调用放在事务外；需要与数据库状态一致时使用 outbox 模式，并接受“至少一次”投递、在消费端按事件 ID 去重。
- 事务级 advisory lock 随事务结束自动释放；会话级 advisory lock 需要显式释放，连接池场景要特别小心。

### 11.9.6 DDL、迁移与批量操作

- 迁移前设置 `lock_timeout`，避免 `ALTER TABLE` 在等待锁时阻塞后续所有查询；失败后检查并重试，不要长时间重试同一个迁移。
- 大表加索引用 `CREATE INDEX CONCURRENTLY`（不能放在事务块内），失败可能留下无效索引，需要清理后重建。
- 大表回收空间：优先 `VACUUM`；需要重写时，PG19 可用 `REPACK`/`REPACK (CONCURRENTLY)`（注意并发快照限制），旧版本使用维护窗口的 `VACUUM FULL`/`CLUSTER` 或 `pg_repack`。
- 批量删除优先按分区/时间范围分批提交；能用分区 `DROP PARTITION` 的场景不要逐行 DELETE；删除后让 autovacuum 清理，必要时对高 churn 表调整 autovacuum 参数。
- 大批量导入用 `COPY`，导入后执行 `ANALYZE`；不要在事务中导入后立即做重查询，先收集统计信息。
- 避免在业务高峰执行 `VACUUM FULL`、`REPACK`、`CLUSTER`、`REINDEX` 等重写操作；必须执行时先评估磁盘空间、锁等待和复制延迟。

### 11.9.7 监控与告警

至少监控以下指标，并为关键指标设置告警：

- 活跃会话、`idle in transaction` 会话、最长事务持续时间；
- `pg_locks` 中未授予的锁、阻塞链长度、锁等待时间；
- `pg_stat_database.deadlocks` 的增长速率；
- `pg_stat_activity.backend_xmin` 最老年龄、复制槽 `xmin`/`catalog_xmin` 年龄；
- `pg_stat_user_tables` 的 `n_dead_tup`、`last_autovacuum`、`n_mod_since_analyze`；
- `age(datfrozenxid)` 和 `mxid_age(datminmxid)` 与阈值距离；
- autovacuum 运行时长方差、`pg_stat_progress_vacuum` 卡住的情况；
- 序列化失败率、死锁率、锁超时率、事务重试率。

`log_lock_waits = on` 会记录等待超过 `deadlock_timeout` 的锁；`log_autovacuum_min_duration` 默认 10 分钟会记录长时间 autovacuum；`log_min_duration_statement` 可记录慢查询。日志、`pg_stat_activity`、`pg_locks` 和业务指标要结合看，不要只凭单一指标下结论。


## 11.10 综合实战：并发扣款、幂等支付与 Outbox

现在把本章的工具组合成一个完整的支付扣款场景。需求如下：

1. 账户余额不能为负；
2. 同一个请求 ID 重复提交时，只能扣款一次；
3. 扣款与“支付完成”事件写入必须在同一个事务中，不能出现扣款成功但事件丢失；
4. 并发请求下不能丢失更新，也不能让两个请求都扣成功；
5. 死锁或序列化失败时，应用可以安全重试；
6. 出问题时有监控手段，能够定位锁、长事务和清理阻塞。

使用前面创建的 `shop.tx_accounts`、`shop.tx_payment_requests`、`shop.tx_outbox` 三张表。`tx_accounts` 有 `CHECK (balance >= 0)`，`tx_payment_requests.request_id` 是主键，`tx_outbox.event_id` 是主键。先重置演示数据：

```sql
CREATE TABLE IF NOT EXISTS shop.tx_outbox (
    event_id text PRIMARY KEY,
    event_type text NOT NULL,
    payload jsonb NOT NULL,
    sent_at timestamptz
);

TRUNCATE shop.tx_payment_requests, shop.tx_outbox;
UPDATE shop.tx_accounts
SET balance = 1000.00
WHERE account_id = 1;

SELECT account_id, balance FROM shop.tx_accounts WHERE account_id = 1;
```

```text
 account_id | balance
------------+---------
          1 | 1000.00
(1 row)
```

```mermaid
sequenceDiagram
    participant C as 客户端
    participant A as 支付应用
    participant D as PostgreSQL
    C->>A: POST /pay req-2001 (800)
    A->>D: BEGIN
    A->>D: INSERT tx_payment_requests ... ON CONFLICT DO NOTHING RETURNING
    alt 首次请求，插入返回 1 行
        A->>D: UPDATE tx_accounts SET balance = balance - 800 WHERE balance >= 800 RETURNING
        alt 扣款返回 1 行
            A->>D: INSERT tx_outbox (payment_completed)
            A->>D: COMMIT
            D-->>A: 成功
        else 扣款返回 0 行
            A->>D: ROLLBACK
            D-->>A: 余额不足
        end
    else 重复请求，插入返回 0 行
        A->>D: COMMIT / 查询已有结果
        D-->>A: 返回幂等结果
    end
    A-->>C: 响应
```

### 11.10.1 首次支付：原子扣款并写 Outbox

客户端提交请求 `req-2001`，金额 800 元：

```sql
BEGIN;

-- 1. 写入幂等键；如果是重复请求，这里返回 0 行
INSERT INTO shop.tx_payment_requests (request_id, account_id, amount)
VALUES ('req-2001', 1, 800.00)
ON CONFLICT (request_id) DO NOTHING
RETURNING request_id, account_id, amount;

-- 2. 原子检查余额并扣款；如果余额不足，这里返回 0 行
UPDATE shop.tx_accounts
SET balance = balance - 800.00
WHERE account_id = 1
  AND balance >= 800.00
RETURNING account_id, balance;

-- 3. 同一事务内写入 outbox 事件
INSERT INTO shop.tx_outbox (event_id, event_type, payload)
VALUES ('evt-2001', 'payment_completed',
        '{"request_id":"req-2001","amount":800.00}');

COMMIT;
```

执行后的关键结果：

```text
 request_id | account_id | amount
------------+------------+--------
 req-2001   |          1 | 800.00
(1 row)
INSERT 0 1

 account_id | balance
------------+---------
          1 |  200.00
(1 row)
UPDATE 1

INSERT 0 1
COMMIT
```

查询结果：

```sql
SELECT account_id, balance FROM shop.tx_accounts WHERE account_id = 1;
SELECT request_id, amount FROM shop.tx_payment_requests ORDER BY request_id;
SELECT event_id, event_type, payload FROM shop.tx_outbox ORDER BY event_id;
```

```text
 account_id | balance
------------+---------
          1 |  200.00
(1 row)

 request_id | amount
------------+--------
 req-2001   | 800.00
(1 row)

 event_id |    event_type     |                   payload
----------+-------------------+----------------------------------------------
 evt-2001 | payment_completed | {"amount": 800.00, "request_id": "req-2001"}
(1 row)
```

关键点：

- **先写幂等键，再扣款**。如果重复请求先查请求表再决定是否扣款，会存在并发窗口；主键 + `ON CONFLICT DO NOTHING` 让“占位”成为原子操作。
- **扣款用一条 `UPDATE ... WHERE balance >= amount`** 完成“检查 + 扣减”，不要先 `SELECT balance` 再在应用里计算新余额。后者在并发下会丢失更新。
- **Outbox 与扣款同事务**。如果事务回滚，请求记录、扣款和事件一起回滚；不会出现“扣了钱但没有事件”或“有事件但没扣钱”。
- **外部发送不在事务内**。事务只负责把事件可靠地写入 outbox；真正调用外部服务由后台 worker 完成。

### 11.10.2 重复请求：幂等返回

客户端因为网络超时重试同一个 `req-2001`：

```sql
BEGIN;

INSERT INTO shop.tx_payment_requests (request_id, account_id, amount)
VALUES ('req-2001', 1, 800.00)
ON CONFLICT (request_id) DO NOTHING
RETURNING request_id, account_id, amount;

-- 应用发现 RETURNING 没有返回行：这是重复请求，跳过扣款和 outbox
COMMIT;

SELECT account_id, balance FROM shop.tx_accounts WHERE account_id = 1;
SELECT count(*) AS request_rows FROM shop.tx_payment_requests;
```

```text
 request_id | account_id | amount
------------+------------+--------
(0 rows)
INSERT 0 0
COMMIT

 account_id | balance
------------+---------
          1 |  200.00
(1 row)

 request_rows
--------------
            1
(1 row)
```

余额仍然是 200，请求表仍然只有一行。并发重试时，第二个 `INSERT` 会在唯一索引上等待第一个事务结束：第一个提交，它得到冲突并返回 0 行；第一个回滚，它插入成功并继续扣款。这就是幂等键与事务配合的效果。

如果业务需要返回第一次请求的响应内容，应在 `tx_payment_requests` 中增加 `status`、`response` 等列，并在重复请求时查询已有记录；上面的最小示例只演示幂等键和事务边界。

### 11.10.3 余额不足：扣款返回 0 行时必须回滚

新请求 `req-2002` 也试图扣 800 元，但账户只剩 200 元：

```sql
BEGIN;

INSERT INTO shop.tx_payment_requests (request_id, account_id, amount)
VALUES ('req-2002', 1, 800.00)
ON CONFLICT (request_id) DO NOTHING
RETURNING request_id, account_id, amount;

UPDATE shop.tx_accounts
SET balance = balance - 800.00
WHERE account_id = 1
  AND balance >= 800.00
RETURNING account_id, balance;

ROLLBACK;

SELECT account_id, balance FROM shop.tx_accounts WHERE account_id = 1;
SELECT request_id, amount FROM shop.tx_payment_requests ORDER BY request_id;
```

```text
 request_id | account_id | amount
------------+------------+--------
 req-2002   |          1 | 800.00
(1 row)
INSERT 0 1

 account_id | balance
------------+---------
(0 rows)
UPDATE 0
ROLLBACK

 account_id | balance
------------+---------
          1 |  200.00
(1 row)

 request_id | amount
------------+--------
 req-2001   | 800.00
(1 row)
```

`UPDATE` 返回 0 行，说明条件 `balance >= 800` 没有匹配到行。应用必须检查这个结果并回滚整个事务；如果错误地 `COMMIT`，`req-2002` 会留在请求表里，却没有扣款，破坏一致性。也可以在应用层抛出异常，由事务框架自动回滚；或者在 PL/pgSQL 函数中用 `RAISE EXCEPTION` 中止事务。

注意 `tx_accounts` 上的 `CHECK (balance >= 0)` 是最后一道防线。即使应用忘记写 `AND balance >= 800`，`UPDATE` 尝试把余额扣成负数时也会因为检查约束失败而回滚。但依赖异常不如用 `WHERE balance >= amount` 得到干净的业务结果。

### 11.10.4 并发测试：两个请求同时扣款

为了验证并发行为，先把余额重置为 1000，并清空请求和 outbox，然后同时执行两个 800 元的支付请求。会话 A 先扣款成功并休眠 2 秒再提交；会话 B 在 A 提交前到达，它的 `UPDATE` 会等待 A 的行锁。

先重置演示数据：

```sql
TRUNCATE shop.tx_payment_requests, shop.tx_outbox;
UPDATE shop.tx_accounts
SET balance = 1000.00
WHERE account_id = 1;
```

```text
TRUNCATE TABLE
UPDATE 1
```

会话 A：

```sql
BEGIN;

INSERT INTO shop.tx_payment_requests (request_id, account_id, amount)
VALUES ('req-A', 1, 800.00)
ON CONFLICT (request_id) DO NOTHING
RETURNING request_id;

UPDATE shop.tx_accounts
SET balance = balance - 800.00
WHERE account_id = 1
  AND balance >= 800.00
RETURNING account_id, balance;

SELECT pg_sleep(2);
COMMIT;
```

会话 B：

```sql
BEGIN;

INSERT INTO shop.tx_payment_requests (request_id, account_id, amount)
VALUES ('req-B', 1, 800.00)
ON CONFLICT (request_id) DO NOTHING
RETURNING request_id;

UPDATE shop.tx_accounts
SET balance = balance - 800.00
WHERE account_id = 1
  AND balance >= 800.00
RETURNING account_id, balance;

ROLLBACK;
```

实测输出：

```text
-- 会话 A
BEGIN
 request_id
------------
 req-A
(1 row)
INSERT 0 1

 account_id | balance
------------+---------
          1 |  200.00
(1 row)
UPDATE 1

 pg_sleep
----------
 
(1 row)
COMMIT

-- 会话 B
BEGIN
 request_id
------------
 req-B
(1 row)
INSERT 0 1

 account_id | balance
------------+---------
(0 rows)
UPDATE 0
ROLLBACK
```

最终状态：

```sql
SELECT account_id, balance FROM shop.tx_accounts WHERE account_id = 1;
SELECT request_id, amount FROM shop.tx_payment_requests ORDER BY request_id;
```

```text
 account_id | balance
------------+---------
          1 |  200.00
(1 row)

 request_id | amount
------------+--------
 req-A      | 800.00
(1 row)
```

发生了什么：

1. A 的 `UPDATE` 锁定账户 1 的行，把余额改成 200，然后持有行锁直到 `COMMIT`。
2. B 的 `UPDATE` 尝试更新同一行，被行锁阻塞。
3. A 提交后，B 被唤醒。在 `READ COMMITTED` 下，PostgreSQL 会重新检查被更新行的最新版本以及 `WHERE` 条件；此时余额是 200，不满足 `balance >= 800`，因此 B 的 `UPDATE` 返回 0 行。
4. B 发现 0 行后回滚，它插入的 `req-B` 也一起回滚。最终只有 `req-A` 生效，余额为 200，没有出现负数或丢失更新。

如果 B 没有 `WHERE balance >= 800` 而直接 `SET balance = balance - 800`，它会在 A 提交后把余额改成 -600，然后被 `CHECK` 约束拒绝；如果连检查约束也没有，就会产生负余额。条件更新 + 约束双保险是推荐做法。

### 11.10.5 重试、幂等与 Outbox Worker

对于可能发生死锁或序列化失败的业务（例如多账户转账），应用层应实现有限重试。伪代码：

```python
import random
import time

def pay(request_id, account_id, amount):
    for attempt in range(5):
        try:
            with conn.transaction():
                row = conn.execute("""
                    INSERT INTO shop.tx_payment_requests (request_id, account_id, amount)
                    VALUES (%s, %s, %s)
                    ON CONFLICT (request_id) DO NOTHING
                    RETURNING request_id
                """, (request_id, account_id, amount)).fetchone()

                if row is None:
                    return load_existing_result(request_id)

                updated = conn.execute("""
                    UPDATE shop.tx_accounts
                    SET balance = balance - %s
                    WHERE account_id = %s AND balance >= %s
                    RETURNING balance
                """, (amount, account_id, amount)).fetchone()

                if updated is None:
                    raise InsufficientFunds()

                conn.execute("""
                    INSERT INTO shop.tx_outbox (event_id, event_type, payload)
                    VALUES (%s, 'payment_completed', %s)
                """, (f"evt-{request_id}", {"request_id": request_id, "amount": amount}))

            return {"status": "ok"}
        except SerializationFailure as e:
            # SQLSTATE 40001 / 40P01 可以重试整个事务
            if attempt == 4:
                raise
            time.sleep(min(2 ** attempt * 0.1, 2.0) + random.random() * 0.1)
```

这里的关键是：

- `SerializationFailure` 对应 `40001` 和 `40P01`；只有这两类（以及业务明确允许的锁超时）才重试。
- 重试必须重新开始整个事务；不能在已经中止的事务里继续执行。
- 幂等键让重试安全：第一次事务如果回滚，请求记录也回滚，重试会重新扣款；第一次如果已经提交，重试时 `ON CONFLICT DO NOTHING` 返回 0 行，不会重复扣款。
- 如果提交成功但响应丢失，客户端重试同一个 `request_id`，应用会走“已存在”分支返回已有结果，而不是再次扣款。

Outbox worker 可以这样拉取待发送事件：

```sql
SELECT event_id, event_type, payload
FROM shop.tx_outbox
WHERE sent_at IS NULL
ORDER BY event_id
LIMIT 10
FOR UPDATE SKIP LOCKED;
```

worker 拿到事件后发送到消息系统/HTTP 接口，发送成功后更新：

```sql
UPDATE shop.tx_outbox
SET sent_at = now()
WHERE event_id = 'evt-2001';
```

实际实现通常会用状态列区分 `pending`、`sending`、`sent`，并避免在持有行锁时进行长时间外部调用。由于“发送成功”和“更新 `sent_at`”不是一个原子操作，系统可能重复发送；因此外部消费者必须按 `event_id` 去重。这就是 outbox 的“至少一次投递 + 消费端幂等”语义。

### 11.10.6 上线检查清单

| 检查项 | 要求 |
|---|---|
| 账户约束 | `CHECK (balance >= 0)`、必要的外键和唯一约束 |
| 幂等键 | 请求表主键/唯一约束，重复请求不重复扣款 |
| 扣款 SQL | 使用 `UPDATE ... WHERE balance >= amount` 或行锁，禁止先读后写覆盖 |
| 事务边界 | 外部调用在事务外；事务短小；连接池不会泄漏 `idle in transaction` |
| 锁顺序 | 多行操作按固定顺序加锁；死锁可重试 |
| 重试 | 只重试可重试 SQLSTATE；有上限、退避和抖动 |
| Outbox | 与业务同事务写入；worker 可重试；消费端按事件 ID 去重 |
| 超时 | `statement_timeout`、`lock_timeout`、`idle_in_transaction_session_timeout`、`transaction_timeout`（PG17+） |
| 监控 | 阻塞会话、锁等待、死锁计数、长事务、复制槽、autovacuum、XID 年龄 |
| 运维 | 避免业务高峰执行 `VACUUM FULL`/`REPACK`/`CLUSTER`；DDL 设置 `lock_timeout` |

## 11.11 本章小结

- **ACID 与 MVCC**：PostgreSQL 通过多版本并发控制让读不阻塞写、写不阻塞读；`UPDATE`/`DELETE` 产生死元组，由 VACUUM 清理。
- **隔离级别**：`READ COMMITTED` 是默认级别，可能出现不可重复读、幻读、写偏斜和丢失更新；`REPEATABLE READ` 是快照隔离，能避免不可重复读和幻读，但不能避免写偏斜；`SERIALIZABLE` 通过 SSI 检测危险结构，冲突时返回 `40001`，应用必须重试整个事务。
- **显式事务**：`BEGIN`/`COMMIT`/`ROLLBACK`、`SAVEPOINT`、`ROLLBACK TO SAVEPOINT`、`RELEASE SAVEPOINT`；错误后的 `COMMIT` 实际是 `ROLLBACK`；DDL 在 PostgreSQL 中可事务化，但 `VACUUM`、`CREATE INDEX CONCURRENTLY` 等不能在事务块内执行。
- **显式锁**：表级 8 种锁模式、行级 4 种锁模式；`NOWAIT`、`SKIP LOCKED`（PG9.5+）、`FOR NO KEY UPDATE`/`FOR KEY SHARE`（PG9.3+）；死锁由数据库检测并回滚其中一个事务（`40P01`）。
- **Advisory Lock**：会话级和事务级，适合按业务键串行化；连接池中优先事务级；单键/双键在 `pg_locks` 中的映射要会看。
- **超时与重试**：`statement_timeout`、`lock_timeout`、`idle_in_transaction_session_timeout`、`transaction_timeout`（PG17+）；只重试可重试错误，重试整个事务。
- **幂等与 Outbox**：唯一约束 + `ON CONFLICT DO NOTHING RETURNING` 实现幂等；outbox 保证数据库状态与事件一致，外部消费按事件 ID 去重。
- **VACUUM 与 autovacuum**：清理死元组、维护可见性映射、防止膨胀和回绕；`n_dead_tup` 是估计值，`pgstattuple` 可精确诊断；`VACUUM FULL` 重写表但阻塞读写。
- **事务 ID 冻结**：`relfrozenxid`、`datfrozenxid`、`age()`、`mxid_age()`；监控 `autovacuum_freeze_max_age` 与 `vacuum_failsafe_age`，不要让长事务、失活复制槽或预备事务阻止清理。
- **REPACK（PG19+）**：重写表回收空间，`CONCURRENTLY` 提供在线模式但不是 MVCC 安全；`USING INDEX` 可聚类；不能替代 VACUUM 防止回绕。

## 11.12 练习题

### 练习 1：读已提交下的可见性

会话 A 执行：

```sql
BEGIN;
UPDATE shop.tx_accounts SET balance = balance - 100 WHERE account_id = 1;
-- 不提交
```

此时会话 B 在 `READ COMMITTED` 下执行 `SELECT balance FROM shop.tx_accounts WHERE account_id = 1;`，会看到什么？如果 B 随后执行 `UPDATE shop.tx_accounts SET balance = balance - 50 WHERE account_id = 1;`，会发生什么？

**参考答案：** B 的普通 `SELECT` 不会看到 A 未提交的修改，返回 A 更新前的余额（例如 1000）。B 的 `UPDATE` 需要获取同一行的锁，会等待 A 提交或回滚；A 提交后，B 在 `READ COMMITTED` 下会基于最新行版本重新检查并更新，因此不会丢失 A 的扣款。B 的 `SELECT` 不会阻塞，`UPDATE` 会等待。

### 练习 2：Savepoint 恢复

执行下面的 SQL，最终余额是多少？

```sql
BEGIN;
UPDATE shop.tx_accounts SET balance = 1000 WHERE account_id = 1;
SAVEPOINT s1;
UPDATE shop.tx_accounts SET balance = balance - 100 WHERE account_id = 1;
SELECT 1 / 0;
ROLLBACK TO SAVEPOINT s1;
SELECT balance FROM shop.tx_accounts WHERE account_id = 1;
COMMIT;
SELECT balance FROM shop.tx_accounts WHERE account_id = 1;
```

**参考答案：** 最终余额是 `1000.00`。`SELECT 1 / 0` 报 `division by zero`，事务进入失败状态；`ROLLBACK TO SAVEPOINT s1` 撤销了 savepoint 之后的扣款，并恢复事务可继续执行。验证输出：

```text
ERROR:  division by zero
ROLLBACK
 balance
---------
 1000.00
(1 row)

COMMIT
 balance
---------
 1000.00
(1 row)
```

### 练习 3：幂等支付

使用 `tx_payment_requests` 和 `tx_accounts`，实现请求 `req-ex1` 扣款 100 元，并连续提交两次相同请求。最终余额和请求行数是多少？

**参考答案：** 第一次插入请求并扣款，第二次 `ON CONFLICT (request_id) DO NOTHING RETURNING` 返回 0 行，跳过扣款。若初始余额为 1000，最终余额为 `900.00`，`tx_payment_requests` 中 `req-ex1` 只有 1 行。验证输出：

```text
 balance
---------
  900.00
(1 row)

 requests
----------
        1
(1 row)
```

### 练习 4：消除死锁

事务 A 按“账户 1 → 账户 2”的顺序更新两行；事务 B 按“账户 2 → 账户 1”的顺序更新两行，二者并发时可能死锁。应如何修改事务 B？

**参考答案：** 让所有事务按相同顺序锁定/更新行。例如 B 也先更新账户 1，再更新账户 2；或者先按 `account_id` 排序，再逐行 `SELECT ... FOR UPDATE`。如果业务允许，也可以用一条按固定顺序执行的批量语句，或者用事务级 advisory lock 把整个转账串行化。修改后两个事务不会形成循环等待。

### 练习 5：找出死元组比例高的表

写一条查询，列出 `shop` 模式中死元组比例最高的表，并显示表的总大小。这个结果有什么局限？

**参考答案：**

```sql
SELECT relname,
       n_live_tup,
       n_dead_tup,
       round(100.0 * n_dead_tup
             / NULLIF(n_live_tup + n_dead_tup, 0), 1) AS dead_pct,
       pg_size_pretty(pg_total_relation_size(relid)) AS total_size
FROM pg_stat_user_tables
WHERE schemaname = 'shop'
ORDER BY n_dead_tup DESC;
```

`n_live_tup`/`n_dead_tup` 是统计信息估计值，可能滞后；精确诊断可以用 `pgstattuple`，但它是较重的扫描操作。还要结合表的写入模式和 autovacuum 配置判断是否需要处理。

### 练习 6：按账户串行化

用事务级 advisory lock 保证同一账户的并发操作串行执行，写出关键 SQL。

**参考答案：**

```sql
BEGIN;
SELECT pg_advisory_xact_lock(20250101, 1);  -- 双键形式：命名空间 + account_id
-- 执行该账户的查询/更新
COMMIT;  -- 或 ROLLBACK，锁自动释放
```

事务结束（提交或回滚）时锁自动释放，适合连接池。注意不要用会话级 `pg_advisory_lock` 后忘记释放；不同业务应使用不同的命名空间键，避免键冲突。

### 练习 7：REPACK 的版本与场景选择

生产环境需要在线回收一张大表的空间，但业务在重写开始前可能仍有长事务和旧快照。应该选择 `REPACK (CONCURRENTLY)` 吗？

**参考答案：** 不应该直接使用。`REPACK (CONCURRENTLY)` 在 PostgreSQL 19 中可用，但它不是 MVCC 安全的：重写开始前已经取得快照的事务，在 REPACK 提交后可能看到表为空。存在长事务/旧快照时，应等待它们结束，或使用维护窗口的 `REPACK`/`VACUUM FULL`；如果只是日常清理和防止回绕，应使用 `VACUUM`。在 PostgreSQL 18 及更早版本中，`REPACK` 语句不存在，可使用 `VACUUM FULL`、`CLUSTER` 或 `pg_repack` 扩展。

## 11.13 清理演示对象

本章创建的所有 `shop.tx_*` 演示表都可以删除。以下语句只影响本章示例对象，不要在生产库执行：

```sql
DROP TABLE IF EXISTS
    shop.tx_payment_requests,
    shop.tx_transfers,
    shop.tx_accounts,
    shop.tx_doctors,
    shop.tx_counters,
    shop.tx_jobs,
    shop.tx_versioned,
    shop.tx_constraint_demo,
    shop.tx_vacuum_demo,
    shop.tx_appointments,
    shop.tx_outbox,
    shop.tx_repack_demo,
    shop.tx_long_vac
CASCADE;
```

如果本机没有其他对象使用 `pgstattuple` 扩展，可以按需删除：

```sql
-- 仅在确认没有其他对象依赖时执行
-- DROP EXTENSION IF EXISTS pgstattuple;
```

下一章将进入约束、视图、物化视图和触发器，继续围绕 `shop` 示例库展开。届时会看到约束如何作为“声明式规则”减少应用层并发检查，以及视图和触发器如何在数据库内封装业务逻辑。
