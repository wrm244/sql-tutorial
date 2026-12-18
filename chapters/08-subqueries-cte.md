# 第 8 章 子查询、EXISTS 与 CTE

> 本章示例在 PostgreSQL 19.0 的 `pgbook` 示例库上验证。公共表表达式（CTE，`WITH`）自 PostgreSQL 8.4 起支持；数据修改型 CTE 自 9.1 起支持；`LATERAL` 自 9.3 起支持；`MATERIALIZED` / `NOT MATERIALIZED` 提示自 12 起支持；递归 CTE 的 `SEARCH` / `CYCLE` 子句自 14 起支持。

## 学习目标

1. 区分标量子查询、行子查询、表子查询和相关子查询，理解它们各自的返回形态与使用限制。
2. 掌握 `IN`、`ANY`、`ALL` 与 `EXISTS` / `NOT EXISTS` 的语义差异，尤其理解 `NOT IN` 遇到 NULL 时的陷阱。
3. 能写出带正确相关条件的相关子查询，并能判断相关子查询与连接、`LATERAL` 的取舍。
4. 使用 `LATERAL` 实现“每组取前 N 条”等连接后仍依赖左表数据的查询。
5. 使用普通 CTE 拆分复杂查询，理解 `MATERIALIZED` / `NOT MATERIALIZED` 对执行计划的影响。
6. 使用数据修改型 CTE（`INSERT`/`UPDATE`/`DELETE ... RETURNING`），了解其快照与执行语义。
7. 使用 `WITH RECURSIVE` 查询层级或图数据，能设置终止条件，并了解 `SEARCH` / `CYCLE` 的作用。
8. 能阅读子查询与 CTE 相关执行计划，建立“先保证语义正确，再优化”的习惯。

---

## 8.1 子查询：查询里再写查询

子查询（subquery）是嵌套在另一条语句中的 `SELECT`。按返回形态，可以分为：

```mermaid
flowchart TD
    A["子查询 subquery"] --> B["标量子查询<br/>返回一行一列"]
    A --> C["行子查询<br/>返回一行多列"]
    A --> D["表子查询<br/>返回多行多列"]
    A --> E["相关子查询<br/>引用外层查询的列"]
    B --> B1["SELECT 列表 / WHERE 比较"]
    C --> C1["行构造器比较 / IN"]
    D --> D1["FROM 派生表 / IN / EXISTS"]
    E --> E1["EXISTS / NOT EXISTS<br/>LATERAL / 标量子查询"]
```

- **标量子查询**：返回恰好一行一列的一个值，可以用在 `SELECT` 列表、`WHERE` 比较、函数参数等需要标量的位置。
- **行子查询**：返回一行多列，用行构造器比较，例如 `(a, b) = (SELECT ...)`。
- **表子查询**：返回多行多列，可用在 `FROM` 中（派生表），或作为 `IN`、`EXISTS` 的输入。
- **相关子查询**：子查询内部引用了外层查询的列，逻辑上对外层每一行可能计算一次；与之相对的是不依赖外层的**非相关子查询**。

### 8.1.1 标量子查询

例如，查询价格高于全店平均价格的图书数量：

```sql
SELECT count(*) AS books_above_avg
FROM shop.books
WHERE price > (SELECT avg(price) FROM shop.books);
```

```text
 books_above_avg
-----------------
              14
(1 row)
```

这里的 `(SELECT avg(price) FROM shop.books)` 只返回一行一列，所以可以放在比较运算符右侧。它的规则是：

1. 返回 0 行时，标量子查询的结果是 NULL；如果比较条件遇到 NULL，该行不会通过 `WHERE`（UNKNOWN）。
2. 返回多行时，PostgreSQL 报错：

   ```sql
   SELECT (SELECT name FROM shop.categories WHERE parent_id IS NULL) AS x;
   ```

   ```text
   ERROR:  more than one row returned by a subquery used as an expression
   ```

   修复方式：增加 `LIMIT 1` 并指定确定性的 `ORDER BY`，或者把需求改写为聚合/`EXISTS`/`IN`。

`SELECT` 列表中的标量子查询也可以配合聚合函数使用，得到“每行附带一个统计值”的效果。例如统计部分分类的图书数：

```sql
SELECT c.category_id, c.name,
       (SELECT count(*) FROM shop.books b WHERE b.category_id = c.category_id) AS book_count
FROM shop.categories c
WHERE c.category_id IN (1, 6)
ORDER BY c.category_id;
```

```text
 category_id |  name  | book_count
-------------+--------+------------
           1 | 文学   |          0
           6 | 数据库 |          3
(2 rows)
```

这里子查询引用了外层的 `c.category_id`，所以是相关子查询：`文学` 没有图书，`count(*)` 返回 0；`数据库` 有 3 本。如果去掉相关条件、只写 `SELECT count(*) FROM shop.books`，每一行都会得到同一个全局图书数，结果就错了。

### 8.1.2 表子查询、派生表与别名

表子查询可以放在 `FROM` 中，称为派生表（derived table）。PostgreSQL 要求 `FROM` 中的子查询必须有别名：

```sql
SELECT t.store, t.orders, t.amount
FROM (
    SELECT s.name AS store, count(*) AS orders, sum(o.total_amount) AS amount
    FROM shop.stores s
    JOIN shop.orders o ON o.store_id = s.store_id
    GROUP BY s.store_id, s.name
) AS t
WHERE t.amount > 4000
ORDER BY t.amount DESC;
```

对于简单场景，派生表足够；当子查询需要被复用或嵌套较深时，CTE 往往更清晰（见 8.5 节）。还要记住：**子查询内部的 `ORDER BY` 不保证外层结果的顺序**。如果外层没有 `ORDER BY`，优化器可以忽略子查询内部的排序；需要最终顺序时，在外层显式排序。

### 8.1.3 行子查询与行构造器

行子查询返回一行多列，可用行构造器进行比较：

```sql
SELECT category_id, name
FROM shop.categories
WHERE (category_id, name) = (6, '数据库');
```

这种写法在 PostgreSQL 中可用，但含义要小心：行构造器比较要求每一列都满足对应条件；如果任一列为 NULL，比较结果可能是 UNKNOWN。复杂查询中，拆成普通列条件往往更清晰，也更容易让优化器使用索引。

---

## 8.2 `IN`、`ANY`、`ALL` 与三值逻辑

`IN`、`ANY`、`ALL` 是子查询比较的常用形式：

| 写法 | 等价形式 | 含义 |
|---|---|---|
| `x IN (子查询)` | `x = ANY (子查询)` | 等于子查询结果中的任意一个值 |
| `x NOT IN (子查询)` | `x <> ALL (子查询)` | 不等于子查询结果中的所有值 |
| `x = ANY (子查询)` | — | 至少有一个值等于 `x` |
| `x > ALL (子查询)` | — | 大于所有值 |
| `x > ANY (子查询)` | — | 大于至少一个值；`SOME` 是 `ANY` 的同义词 |

### 8.2.1 `NOT IN` 的 NULL 陷阱

看一个在 `pgbook` 中很有代表性的查询。分类表的 `parent_id` 保存父分类 ID，根分类的 `parent_id` 是 NULL。我们想找出“不是任何其他分类的父分类”的叶子分类：

```sql
SELECT count(*) AS not_in_rows
FROM shop.categories
WHERE category_id NOT IN (SELECT parent_id FROM shop.categories);
```

```text
 not_in_rows
-------------
           0
(1 row)
```

但分类表明明有 11 个叶子分类（没有子分类的分类）。为什么会返回 0？因为子查询结果包含 NULL（根分类的 `parent_id`）。对某个叶子分类，比如 `小说`，SQL 需要判断：

```text
2 <> 1 AND 2 <> 5 AND ... AND 2 <> NULL AND ...
```

`2 <> NULL` 的结果是 UNKNOWN，不是 TRUE；整个 `AND` 表达式因此不可能是 TRUE。于是所有候选行都被排除了。

如果子查询结果没有 NULL，`NOT IN` 会返回 11 行；但数据库无法假设业务列“不应该有 NULL”。所以**当子查询列可能包含 NULL 时，不要写 `NOT IN` 来求补集**。改用 `NOT EXISTS`：

```sql
SELECT count(*) AS leaf_categories
FROM shop.categories c
WHERE NOT EXISTS (
    SELECT 1 FROM shop.categories child
    WHERE child.parent_id = c.category_id
);
```

```text
 leaf_categories
-----------------
              11
(1 row)
```

`NOT EXISTS` 对每一行只判断“是否存在子行”，子查询没有匹配行时 `NOT EXISTS` 为 TRUE，不需要比较 NULL 与任何值，因此不会受到 NULL 污染。若确实要用 `NOT IN`，可以显式过滤子查询中的 NULL：

```sql
WHERE category_id NOT IN (
    SELECT parent_id FROM shop.categories WHERE parent_id IS NOT NULL
)
```

但这要求你非常确定业务语义；更推荐使用 `NOT EXISTS`。

再看正向的 `IN`：

```sql
SELECT category_id, name
FROM shop.categories
WHERE category_id IN (SELECT parent_id FROM shop.categories)
ORDER BY category_id;
```

```text
 category_id |  name
-------------+--------
           1 | 文学
           5 | 计算机
           9 | 历史
          12 | 商业
          15 | 儿童
(5 rows)
```

返回的是“有子分类的父分类”这一侧。正向 `IN` 遇到 NULL 通常不会造成整条查询失效：NULL 不会被匹配，但其他非 NULL 的匹配仍然有效。

### 8.2.2 `ANY` 与 `ALL`

`ANY` 对应“存在一个满足”，`ALL` 对应“全部满足”。例如找出定价高于“数据库”分类所有图书的图书（即比该分类最贵的书还贵）：

```sql
SELECT count(*) AS books_above_all_db_books
FROM shop.books
WHERE price > ALL (SELECT price FROM shop.books WHERE category_id = 6);
```

```text
 books_above_all_db_books
--------------------------
                        1
(1 row)
```

唯一满足条件的是 `深入理解操作系统`（139.00 元），因为“数据库”分类的最高价是 128.00 元。把 `ALL` 改成 `ANY`，就变成“比数据库中任意一本贵”，结果有 11 本：

```sql
SELECT count(*) AS books_above_any_db_books
FROM shop.books
WHERE price > ANY (SELECT price FROM shop.books WHERE category_id = 6);
```

```text
 books_above_any_db_books
--------------------------
                       11
(1 row)
```

注意 `ALL` 与 NULL 也有微妙关系：如果子查询包含 NULL，即使 `x` 大于所有非 NULL 值，`x > NULL` 的结果仍是 UNKNOWN，`ALL` 的最终结果可能变成 UNKNOWN，导致行被过滤。若子查询结果可能为空，`ALL` 在空集上按逻辑定义返回 TRUE，`ANY` 返回 FALSE；这可能与直觉不同，写边界条件时要明确验证。

---

## 8.3 `EXISTS` 与相关子查询

`EXISTS (子查询)` 只关心子查询是否返回至少一行：

- 返回至少一行：`EXISTS` 为 TRUE；
- 没有返回行：`EXISTS` 为 FALSE；
- `NOT EXISTS` 则相反；
- 子查询的 `SELECT` 列表不参与判断，`SELECT 1`、`SELECT *`、`SELECT NULL` 都等价。习惯上写 `SELECT 1` 表达“只关心存在性”。

### 8.3.1 `EXISTS` 基础

找出有过“已完成”订单的顾客数：

```sql
SELECT count(*) AS customers_with_completed
FROM shop.customers c
WHERE EXISTS (
    SELECT 1 FROM shop.orders o
    WHERE o.customer_id = c.customer_id
      AND o.status = '已完成'
);
```

```text
 customers_with_completed
--------------------------
                       10
(1 row)
```

把 `EXISTS` 换成 `NOT EXISTS`，得到没有“已完成”订单的顾客数：

```sql
SELECT count(*) AS customers_without_completed
FROM shop.customers c
WHERE NOT EXISTS (
    SELECT 1 FROM shop.orders o
    WHERE o.customer_id = c.customer_id
      AND o.status = '已完成'
);
```

```text
 customers_without_completed
-----------------------------
                          14
(1 row)
```

这两个查询互为补集（10 + 14 = 24），因为 `NOT EXISTS` 对每个顾客都给出了明确的 TRUE/FALSE，而不会被其他订单状态或 NULL 影响。

### 8.3.2 相关子查询的写法与风险

相关子查询的关键是：**子查询的 `WHERE` 必须包含把内表与外层行关联起来的条件**。上面的 `o.customer_id = c.customer_id` 就是关联条件；如果漏掉它，子查询就会与当前顾客无关，结果会完全错误。

相关子查询适合表达“每行是否满足某个存在性条件”或“每行附带一个标量统计”。例如列出每位顾客的已完成订单数并排序：

```sql
SELECT c.full_name,
       (SELECT count(*) FROM shop.orders o
        WHERE o.customer_id = c.customer_id
          AND o.status = '已完成') AS completed_orders
FROM shop.customers c
ORDER BY completed_orders DESC, c.customer_id
LIMIT 5;
```

```text
 full_name | completed_orders
-----------+------------------
 刘洋      |                4
 郑凯      |                4
 林霞      |                4
 陈雨      |                3
 周强      |                3
(5 rows)
```

从语义上看，相关标量子查询对每个顾客都执行一次计数。实际执行时，优化器可能会把它改写为连接或子计划聚合，并不一定逐行执行；是否有合适的索引、统计信息是否准确，都会影响性能。写这种查询时应注意：

- 子查询是否真的需要相关条件？如果不相关，能否写成一次聚合再连接？
- 外层表很大时，逐行相关子查询可能产生大量重复扫描；可以评估用 `LATERAL`、预聚合或窗口函数（第 9 章）替代。
- `SELECT` 列表中的子查询必须返回单行；如果可能返回多行，使用 `LIMIT 1` 加确定性排序，或者改用 `LATERAL` 返回多行。

---

## 8.4 `LATERAL`：连接中引用左侧结果

普通的 `FROM` 子查询不能引用同一 `FROM` 子句中排在它前面的表。`LATERAL` 自 PostgreSQL 9.3 起支持，它允许子查询引用左侧的列，从而表达“对左侧每一行分别执行一次子查询”。

一个典型场景是“每个分类取价格最高的前两本书”。如果直接用 `LEFT JOIN LATERAL ... ON true`：

```sql
SELECT c.category_id, c.name AS category, b.title, b.price
FROM shop.categories c
LEFT JOIN LATERAL (
    SELECT title, price
    FROM shop.books b
    WHERE b.category_id = c.category_id
    ORDER BY b.price DESC, b.book_id
    LIMIT 2
) b ON true
WHERE c.category_id IN (1, 6, 7, 8, 9, 14)
ORDER BY c.category_id, b.price DESC NULLS LAST, b.title;
```

```text
 category_id | category |        title        | price
-------------+----------+---------------------+--------
           1 | 文学     |                     |
           6 | 数据库   | PostgreSQL 内核笔记 | 128.00
           6 | 数据库   | SQL 进阶之路        |  89.00
           7 | 编程语言 | 深入理解操作系统    | 139.00
           7 | 编程语言 | Rust 系统编程       | 115.00
           8 | 人工智能 | 机器学习方法与实践  | 118.00
           8 | 人工智能 | 从零构建推荐系统    | 109.00
           9 | 历史     |                     |
          14 | 经济     | 统计学入门          |  78.00
          14 | 经济     | 数字时代的消费      |  72.00
(10 rows)
```

观察结果：

- `文学` 和 `历史` 没有图书，`LEFT JOIN LATERAL` 仍保留这两个分类，并在右侧补 NULL；
- `数据库`、`编程语言`、`人工智能`、`经济` 各返回价格最高的两本书；
- 子查询中的 `WHERE b.category_id = c.category_id` 引用了左侧的 `c`，如果没有 `LATERAL`，PostgreSQL 会报“不能引用左侧表”的错误；
- `ON true` 表示把 `LATERAL` 的结果与左表行连接；对于返回 0 行的左表行，`LEFT JOIN` 产生 NULL 扩展行。

如果换成 `JOIN LATERAL ... ON true`（内连接），没有图书的分类会被过滤掉，只剩有图书的分类；选择 `LEFT` 还是内连接，取决于是否要保留无匹配的左表行。

`LATERAL` 不只用于 Top-N。它也可以用来：

- 调用返回集合的函数，并把结果与前面的表列关联；
- 把复杂计算拆成“左侧提供参数、右侧执行查询”的结构；
- 在需要多列、多行结果时替代相关标量子查询。

如果只是每组取一条，也可以考虑第 9 章的窗口函数 `row_number()`；如果每组要保留多列、多条并希望查询更直观，`LATERAL` 通常更容易读。

---

## 8.5 公共表表达式（CTE）

### 8.5.1 基本语法与可读性

CTE 用 `WITH` 定义，可以在同一条语句中多次引用。基本形式：

```sql
WITH cte_name AS (
    SELECT ...
)
SELECT ...
FROM cte_name;
```

多个 CTE 用逗号分隔；后面的 CTE 可以引用前面的 CTE。例如先汇总每个门店的订单数和金额，再筛选金额超过 4000 的门店：

```sql
WITH store_totals AS (
    SELECT s.name AS store, count(*) AS orders, sum(o.total_amount) AS amount
    FROM shop.stores s
    JOIN shop.orders o ON o.store_id = s.store_id
    GROUP BY s.store_id, s.name
)
SELECT store, orders, amount
FROM store_totals
WHERE amount > 4000
ORDER BY amount DESC;
```

```text
    store    | orders |  amount
-------------+--------+----------
 成都高新店 |     21 |  5101.00
 北京朝阳店 |     19 |  4583.00
 广州天河店 |     20 |  4490.00
(3 rows)
```

CTE 的价值主要在可读性和结构：

- 给中间结果命名，避免把多层子查询叠在一起；
- 让“先过滤/预聚合，再连接/聚合”的步骤显式化；
- 同一中间结果被多个后续查询引用时，可以只定义一次。

CTE 的作用域只覆盖紧随其后的那一条语句。CTE 名称只在当前语句内有效，不会创建真正的临时表；在 `WITH` 中不能像普通表一样为它建立索引。逻辑上，先构造 CTE 的结果，再由外层查询使用它；物理上是否物化、是否内联，取决于 CTE 的写法和优化器（见 8.5.2）。

CTE 也可以与 `INSERT`、`UPDATE`、`DELETE`、`MERGE` 搭配使用；`WITH` 放在语句最前面，后面跟随主语句。CTE 定义之间用逗号分隔，最后一个 CTE 之后直接写主查询。

### 8.5.2 `MATERIALIZED` 与 `NOT MATERIALIZED`

PostgreSQL 12 起，可以显式指定 CTE 是否物化：

- `AS MATERIALIZED (...)`：强制把 CTE 结果算出来并保存，外层每次引用都读取这份结果；相当于一个优化屏障（optimization fence）。
- `AS NOT MATERIALIZED (...)`：允许优化器把 CTE 展开/内联到外层查询中，可能把过滤条件下推，也可能导致重复计算。

默认行为（非递归、无副作用、只被引用一次时，PostgreSQL 12+ 通常会内联 CTE；被引用多次时通常会物化）不是 SQL 标准强制规定，且会随版本和成本模型变化。需要稳定行为时，显式写这两个提示。

看执行计划差异。强制物化：

```sql
EXPLAIN (COSTS OFF)
WITH expensive AS MATERIALIZED (
    SELECT * FROM shop.books WHERE price > 80
)
SELECT count(*) FROM expensive;
```

```text
                QUERY PLAN
-------------------------------------------
 Aggregate
   CTE expensive
     ->  Seq Scan on books
           Filter: (price > '80'::numeric)
   ->  CTE Scan on expensive
(5 rows)
```

允许内联：

```sql
EXPLAIN (COSTS OFF)
WITH expensive AS NOT MATERIALIZED (
    SELECT * FROM shop.books WHERE price > 80
)
SELECT count(*) FROM expensive;
```

```text
               QUERY PLAN
-----------------------------------------
 Aggregate
   ->  Seq Scan on books
         Filter: (price > '80'::numeric)
(3 rows)
```

物化版本出现了 `CTE expensive` 和 `CTE Scan on expensive` 节点；内联版本则直接把 CTE 内部查询展开到主查询中。如果一个 CTE 被引用两次，默认物化可以避免重复计算：

```sql
EXPLAIN (COSTS OFF)
WITH cheap AS MATERIALIZED (
    SELECT * FROM shop.books WHERE price < 80
)
SELECT (SELECT count(*) FROM cheap), (SELECT count(*) FROM cheap);
```

```text
                QUERY PLAN
-------------------------------------------
 Result
   CTE cheap
     ->  Seq Scan on books
           Filter: (price < '80'::numeric)
   InitPlan expr_1
     ->  Aggregate
           ->  CTE Scan on cheap
   InitPlan expr_2
     ->  Aggregate
           ->  CTE Scan on cheap cheap_1
(10 rows)
```

但物化也有代价：它会阻止外层条件下推到 CTE 内部，可能让内层扫描更多行；如果 CTE 很大而外层只取少量行，物化反而更慢。实际优化时，先写清晰正确的 SQL，再用 `EXPLAIN (ANALYZE, BUFFERS)` 对比默认、`MATERIALIZED`、`NOT MATERIALIZED` 的计划，不要凭感觉添加提示。

### 8.5.3 数据修改型 CTE

CTE 不仅可以包含 `SELECT`，还可以包含 `INSERT`、`UPDATE`、`DELETE`，这类语句通常配合 `RETURNING` 把修改结果传给主查询。自 PostgreSQL 9.1 起支持。

```sql
CREATE TEMP TABLE cte_demo (id integer PRIMARY KEY, note text);
WITH ins AS (
    INSERT INTO cte_demo VALUES (1, 'a'), (2, 'b')
    RETURNING id, note
)
SELECT * FROM ins ORDER BY id;
DROP TABLE cte_demo;
```

```text
 id | note
----+------
  1 | a
  2 | b
(2 rows)
```

数据修改型 CTE 有几个重要语义：

1. **执行到完成**：数据修改语句在 `WITH` 中会执行到完成，即使主查询没有引用它的全部结果。不要以为“主查询没用到就不会执行”。
2. **同一快照**：同一条语句中的所有子语句看到的是同一个快照；后面的子语句看不到前面数据修改型 CTE 尚未提交的修改。需要传递新值时，使用 `RETURNING` 输出并让外层查询引用。
3. **顺序不确定**：不要依赖多个数据修改型 CTE 的执行先后顺序来保证业务逻辑；如果顺序重要，拆成多条语句并在应用程序或事务中控制。
4. **事务与触发器**：修改仍在当前事务中，出错可回滚；顶层语句的触发器/约束照常生效。复杂的数据迁移逻辑应先在测试库验证。

一个常见模式是“删除并返回被删除的行”，或者“更新订单状态并返回受影响订单号”。在需要审计或级联处理时，`WITH ... RETURNING` 很有用；但不要把它当作隐藏副作用的捷径，阅卷人/维护者需要能从 SQL 本身看出数据被修改了。

---

## 8.6 递归 CTE

递归 CTE 用 `WITH RECURSIVE` 定义，是查询树形、层级、图结构的标准工具之一；PostgreSQL 自 8.4 起支持。基本结构：

```sql
WITH RECURSIVE cte_name AS (
    -- 基础项：不引用 cte_name
    SELECT ...
    UNION ALL
    -- 递归项：引用 cte_name
    SELECT ...
    FROM cte_name JOIN ...
)
SELECT ...
FROM cte_name;
```

基础项产生初始结果集；递归项在上一次迭代的新行上继续产生下一层结果，直到没有新行返回。`UNION ALL` 保留所有行；`UNION` 会在每次迭代中去除重复行，通常更慢，但可以减少重复路径。

### 8.6.1 查询分类树

`shop.categories` 用 `parent_id` 自引用形成两级分类树。我们用递归 CTE 输出每个分类的层级深度和路径：

```sql
WITH RECURSIVE tree AS (
    SELECT category_id, name, parent_id,
           1 AS depth,
           ARRAY[name] AS path
    FROM shop.categories
    WHERE parent_id IS NULL
  UNION ALL
    SELECT c.category_id, c.name, c.parent_id,
           t.depth + 1,
           t.path || c.name
    FROM shop.categories c
    JOIN tree t ON c.parent_id = t.category_id
)
SELECT category_id, depth, array_to_string(path, ' > ') AS path
FROM tree
ORDER BY depth, category_id
LIMIT 8;
```

```text
 category_id | depth |       path
-------------+-------+-------------------
           1 |     1 | 文学
           5 |     1 | 计算机
           9 |     1 | 历史
          12 |     1 | 商业
          15 |     1 | 儿童
           2 |     2 | 文学 > 小说
           3 |     2 | 文学 > 散文
           4 |     2 | 文学 > 诗歌
(8 rows)
```

完整查询会返回 16 行：5 个根分类（`文学`、`计算机`、`历史`、`商业`、`儿童`）和 11 个子分类。关键点：

- 基础项：`WHERE parent_id IS NULL` 找根节点，`depth = 1`，`path` 初始化为只含根节点名称的数组；
- 递归项：`JOIN tree t ON c.parent_id = t.category_id`，把子分类接到上一层的分类下；
- `t.path || c.name` 是数组拼接，得到从根到当前节点的路径；
- 如果没有 `ORDER BY`，返回顺序不确定；需要稳定输出时在外层显式排序。

### 8.6.2 无限递归与循环检测

递归 CTE 最大的风险是无限循环：如果数据存在环（A 的父是 B，B 的父是 A），`UNION ALL` 会永远产生新行。常见防护方式：

1. **业务条件限制**：递归项加 `WHERE depth < 10` 或仅沿特定关系扩展。
2. **`UNION` 去重**：能减少重复，但遇到交替环仍可能无限，不应作为唯一保障。
3. **路径检测**：把已访问 ID 放进数组，递归项用 `NOT (c.category_id = ANY(t.path_ids))` 排除。
4. **`CYCLE` 子句**：PostgreSQL 14+ 提供标准风格的循环检测，遇到循环时把环上的行标记出来并停止继续扩展。

PostgreSQL 14+ 的 `SEARCH` 和 `CYCLE` 示例：

```sql
WITH RECURSIVE tree AS (
    SELECT category_id, name, parent_id, 1 AS depth
    FROM shop.categories
    WHERE parent_id IS NULL
  UNION ALL
    SELECT c.category_id, c.name, c.parent_id, t.depth + 1
    FROM shop.categories c
    JOIN tree t ON c.parent_id = t.category_id
)
SEARCH DEPTH FIRST BY name SET ordercol
CYCLE category_id SET is_cycle TO 'Y' DEFAULT 'N' USING path
SELECT category_id, name, depth, is_cycle, path
FROM tree
ORDER BY ordercol
LIMIT 8;
```

```text
 category_id |   name   | depth | is_cycle |    path
-------------+----------+-------+----------+-------------
          15 | 儿童     |     1 | N        | {(15)}
          16 | 少儿科普 |     2 | N        | {(15),(16)}
           9 | 历史     |     1 | N        | {(9)}
          11 | 世界史   |     2 | N        | {(9),(11)}
          10 | 中国史   |     2 | N        | {(9),(10)}
          12 | 商业     |     1 | N        | {(12)}
          13 | 管理     |     2 | N        | {(12),(13)}
          14 | 经济     |     2 | N        | {(12),(14)}
(8 rows)
```

注意：上面输出中 `path` 的顺序与 `SEARCH` 的排序有关；`SEARCH` 自动添加排序列（这里叫 `ordercol`），`CYCLE` 添加 `is_cycle` 和 `path` 列。示例数据本身没有环，所以 `is_cycle` 均为 `N`。如果业务数据可能出现环，`CYCLE` 能让查询安全终止；但更根本的修复是清理数据模型，避免自引用成环。

递归项应只做逐行扩展；聚合、窗口函数、`GROUP BY`、`ORDER BY` 等需求通常应放在外层查询，而不是递归项中，否则可能不符合递归 CTE 的语法要求。对于深层递归，注意 `work_mem`、递归深度和查询超时设置，避免消耗过多资源。

---

## 8.7 子查询与 CTE 的执行计划

子查询在 SQL 中是声明式的，优化器可以把它们改写成连接、半连接、反连接或子计划。几个常见观察：

### 8.7.1 `NOT EXISTS` 通常变成反连接

```sql
EXPLAIN (COSTS OFF)
SELECT c.category_id
FROM shop.categories c
WHERE NOT EXISTS (
    SELECT 1 FROM shop.books b
    WHERE b.category_id = c.category_id
);
```

```text
                  QUERY PLAN
----------------------------------------------
 Hash Right Anti Join
   Hash Cond: (b.category_id = c.category_id)
   ->  Seq Scan on books b
   ->  Hash
         ->  Seq Scan on categories c
(5 rows)
```

优化器把 `NOT EXISTS` 识别为反连接（anti-join），可以用哈希反连接高效执行。这比“逐行执行子查询”更灵活，也说明 `EXISTS` / `NOT EXISTS` 并不一定比连接慢。

### 8.7.2 `NOT IN` 需要额外的 NULL 语义处理

```sql
EXPLAIN (COSTS OFF)
SELECT c.category_id
FROM shop.categories c
WHERE c.category_id NOT IN (SELECT parent_id FROM shop.categories);
```

```text
                            QUERY PLAN
-------------------------------------------------------------------
 Seq Scan on categories c
   Filter: (NOT (ANY (category_id = (hashed SubPlan any_1).col1)))
   SubPlan any_1
     ->  Seq Scan on categories
(4 rows)
```

这里出现了 `SubPlan any_1` 和 `hashed SubPlan`：数据库需要处理 `NOT IN` 的三值逻辑（子查询含 NULL 的可能性），计划形态与 `NOT EXISTS` 的反连接不同。并不是说 `NOT IN` 在所有场景都慢，但**在可读性、正确性和优化空间上，`NOT EXISTS` 通常是更好的默认选择**。

### 8.7.3 相关子查询与 `LATERAL`

相关标量子查询可能被优化器改写成聚合连接，也可能在每行上执行；`LATERAL` 配合 `ORDER BY ... LIMIT` 则通常表现为嵌套循环（Nested Loop）加右侧 Limit，适合“每组取前 N 条”且数据量可控的场景。实际执行计划取决于统计信息、索引和成本参数，使用 `EXPLAIN (ANALYZE, BUFFERS)` 观察实际行数、循环次数和缓冲区命中，不要仅凭 SQL 文本猜测性能。

实践顺序建议：

1. 先用最清晰的写法表达业务语义（`EXISTS`、`LATERAL`、CTE 都可以）；
2. 用 `EXPLAIN (ANALYZE, BUFFERS)` 找到真正的瓶颈（重复扫描、大量循环、临时文件、错误的行数估算）；
3. 再考虑索引、查询改写、预聚合或 `MATERIALIZED` 提示；
4. 每次只改一处并重新测量，避免盲目叠加“优化技巧”。

---

## 8.8 常见错误与陷阱

### 错误 1：标量子查询返回多行

```text
ERROR:  more than one row returned by a subquery used as an expression
```

检查子查询是否缺少唯一条件；确实只需要一行时，加 `ORDER BY ... LIMIT 1`，或者把需求改为 `IN`、`EXISTS`、`LATERAL`。

### 错误 2：`NOT IN` 遇到 NULL 返回空集

如 8.2.1 节所示，`category_id NOT IN (SELECT parent_id FROM shop.categories)` 返回 0 行，而业务上想要的叶子分类有 11 个。修复：使用 `NOT EXISTS`；若坚持用 `NOT IN`，在子查询中过滤 `IS NOT NULL`，并确认这符合业务定义。

### 错误 3：`EXISTS` 中写了无关条件

`EXISTS` 的子查询必须包含与外层关联的条件；如果漏掉 `o.customer_id = c.customer_id`，子查询只判断“全表是否至少有一笔已完成订单”，一旦全表存在这样的订单，`EXISTS` 对所有顾客都返回 TRUE。写完相关子查询后，先在小数据上构造“某些外层行不应该匹配”的用例验证。

### 错误 4：`FROM` 子查询缺少别名

PostgreSQL 要求 `FROM` 中的子查询有别名：

```sql
SELECT * FROM (SELECT 1 AS x);  -- ERROR: subquery in FROM must have an alias
```

改为 `SELECT * FROM (SELECT 1 AS x) AS t;`。别名不仅满足语法，也让查询更可读。

### 错误 5：依赖子查询内部的 `ORDER BY`

```sql
SELECT * FROM (SELECT * FROM shop.books ORDER BY price DESC) AS t;
```

外层没有 `ORDER BY` 时，返回顺序不保证有按价格排序。排序应该放在最终结果层，除非同时使用 `LIMIT` 且语义确实依赖子查询排序（即便如此，也建议外层也写明确的 `ORDER BY`）。

### 错误 6：递归 CTE 遗漏 `RECURSIVE`

```sql
WITH tree AS ( ... UNION ALL SELECT ... FROM tree ... ) SELECT * FROM tree;
-- ERROR: relation "tree" does not exist
```

含递归引用的 `WITH` 必须写 `WITH RECURSIVE`。即使只有一个 CTE，只要它引用自身，就需要这个关键字。

### 错误 7：递归 CTE 无限循环

`UNION ALL` 加上存在环的数据会无限产生行；`UNION` 也不总能防止交替环。使用 `CYCLE`（PostgreSQL 14+）、路径数组检查或深度上限；同时为查询设置会话级 `statement_timeout` 作为兜底，并修正数据模型。

### 错误 8：把 `MATERIALIZED` 当成“总是更快”

物化会强制先计算完整 CTE，阻止外层条件（如 `WHERE`、`LIMIT`）下推；对大 CTE 可能显著增加内存和扫描量。反过来，`NOT MATERIALIZED` 会让多次引用的 CTE 重复计算。用执行计划对比，不要机械套用。

### 错误 9：忽略数据修改型 CTE 的快照和副作用

数据修改型 CTE 即使未被主查询引用也会执行到完成；同一语句中的各个 CTE 看到同一快照，不能依赖执行顺序传递未提交的修改。需要顺序或中间状态时，拆成多条语句或使用 `RETURNING` 明确传递数据。

### 错误 10：嵌套过深，难以验证

多层子查询和多重 `WITH` 会让别名、作用域和关联条件难以追踪。把每个中间步骤命名，验证每一步的行数和关键值；选择 CTE 而不是继续嵌套派生表；复杂查询应配注释说明每一层的粒度。

---

## 8.9 练习

### 练习 1：高于平均价格的图书

统计价格高于全店平均价格的图书数量。

**参考答案**：

```sql
SELECT count(*) AS books_above_avg
FROM shop.books
WHERE price > (SELECT avg(price) FROM shop.books);
```

结果：14。

### 练习 2：有/没有已完成订单的顾客

分别统计有“已完成”订单和没有“已完成”订单的顾客数，使用 `EXISTS` 和 `NOT EXISTS`。

**参考答案**：

```sql
SELECT count(*) AS customers_with_completed
FROM shop.customers c
WHERE EXISTS (
    SELECT 1 FROM shop.orders o
    WHERE o.customer_id = c.customer_id AND o.status = '已完成'
);

SELECT count(*) AS customers_without_completed
FROM shop.customers c
WHERE NOT EXISTS (
    SELECT 1 FROM shop.orders o
    WHERE o.customer_id = c.customer_id AND o.status = '已完成'
);
```

结果分别为 10 和 14。

### 练习 3：没有图书的分类

找出没有任何图书的分类 ID 和名称，分别用 `NOT EXISTS` 和 `NOT IN` 尝试，并解释结果差异。

**参考答案**：

```sql
SELECT c.category_id, c.name
FROM shop.categories c
WHERE NOT EXISTS (
    SELECT 1 FROM shop.books b WHERE b.category_id = c.category_id
)
ORDER BY c.category_id;
```

返回 4 行：`文学`、`计算机`、`历史`、`商业`。若使用 `WHERE c.category_id NOT IN (SELECT b.category_id FROM shop.books b)`，因为 `shop.books.category_id` 定义为 NOT NULL，这个特定查询不会遇到 NULL 陷阱，返回结果相同；但如果子查询列允许 NULL，就必须谨慎，优先使用 `NOT EXISTS`。

### 练习 4：每个分类最贵的两本书

对 `category_id` 在 6、7、8、14 的分类，各取价格最高的两本书；没有图书的分类若未包含在筛选范围内则无需保留。用 `LATERAL` 实现。

**参考答案**：

参见 8.4 节，把 `WHERE c.category_id IN (1, 6, 7, 8, 9, 14)` 改为 `WHERE c.category_id IN (6, 7, 8, 14)` 即可。结果为 8 行：

- 数据库：PostgreSQL 内核笔记 128.00，SQL 进阶之路 89.00；
- 编程语言：深入理解操作系统 139.00，Rust 系统编程 115.00；
- 人工智能：机器学习方法与实践 118.00，从零构建推荐系统 109.00；
- 经济：统计学入门 78.00，数字时代的消费 72.00。

### 练习 5：递归输出分类树

使用递归 CTE 输出所有分类的 ID、深度和完整路径（用 ` > ` 连接），按深度和 ID 排序。

**参考答案**：

```sql
WITH RECURSIVE tree AS (
    SELECT category_id, name, parent_id, 1 AS depth, ARRAY[name] AS path
    FROM shop.categories WHERE parent_id IS NULL
  UNION ALL
    SELECT c.category_id, c.name, c.parent_id,
           t.depth + 1, t.path || c.name
    FROM shop.categories c
    JOIN tree t ON c.parent_id = t.category_id
)
SELECT category_id, depth, array_to_string(path, ' > ') AS path
FROM tree
ORDER BY depth, category_id;
```

返回 16 行：5 个根分类和 11 个子分类。

### 练习 6：比较物化与内联

对同一个只被引用一次的 CTE 分别使用 `MATERIALIZED` 和 `NOT MATERIALIZED`，比较 `EXPLAIN (COSTS OFF)` 的输出，说明 `CTE Scan` 节点何时出现。

**参考答案**：参见 8.5.2 节。`MATERIALIZED` 计划中出现 `CTE expensive -> Seq Scan on books` 和 `CTE Scan on expensive`；`NOT MATERIALIZED` 计划直接把 `Seq Scan on books` 展开到 `Aggregate` 下。若 CTE 被引用两次且使用 `MATERIALIZED`，计划中只计算一次 CTE，两份 `CTE Scan` 共享结果。

---

## 8.10 小结

本章的重点可以归纳为：

1. **子查询要匹配返回形态**：标量子查询必须返回至多一行一列；表子查询放在 `FROM` 时要有别名；相关子查询必须写清关联条件。
2. **`NOT IN` 与 NULL 不相容**：子查询列可能为 NULL 时，用 `NOT EXISTS` 求补集；`EXISTS` / `NOT EXISTS` 通常能转换为半连接/反连接，兼顾正确性与性能。
3. **`LATERAL` 解决“右侧依赖左侧”**：适合每组取前 N 条、调用集合返回函数等场景；`LEFT JOIN LATERAL ... ON true` 保留无匹配的左表行。
4. **CTE 是结构化工具，不是性能银弹**：普通 CTE 提升可读性；`MATERIALIZED` / `NOT MATERIALIZED` 控制内联与物化；数据修改型 CTE 要理解快照和“执行到完成”的语义。
5. **递归 CTE 要有终止与防环设计**：基础项 + 递归项 + `UNION ALL`/`UNION`；用深度限制、路径检查或 `CYCLE` 防止无限循环。

下一章将进入窗口函数：它能在不减少行数的情况下做排名、累计、分组内比较和滑动窗口统计，是聚合查询的重要补充。