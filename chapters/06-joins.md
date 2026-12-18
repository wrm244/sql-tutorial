# 第 6 章 多表查询与 JOIN

> 本章示例在 PostgreSQL 19.0 的 `pgbook` 示例库上验证。`LATERAL` 自 PostgreSQL 9.3 起支持；执行计划会随数据量、统计信息、硬件和配置变化，本章重点是理解计划在做什么，而不是记住某一次的输出。

## 学习目标

1. 理解 JOIN 的逻辑本质：笛卡尔积加上连接条件，结果仍然是一张关系表。
2. 熟练使用 `INNER JOIN`、`LEFT JOIN`、`RIGHT JOIN`、`FULL JOIN`、`CROSS JOIN`。
3. 分清 `ON`、`USING`、`NATURAL JOIN` 的差异，尤其掌握外连接中 `ON` 与 `WHERE` 的区别。
4. 会用自连接、`LATERAL`、半连接/反连接解决“每个分组取前 N 条”“查找没有匹配的行”等问题。
5. 能识别多对多桥接表、行粒度膨胀（fan-out）和重复计数。
6. 理解嵌套循环、哈希连接、归并连接三种物理算法，能阅读 `EXPLAIN (ANALYZE, BUFFERS)`。
7. 建立连接查询的索引设计、统计信息和性能排查意识。

---

## 6.1 从单表到多表：为什么需要 JOIN

关系数据库的核心原则之一是**规范化**：把不同实体和关系拆到不同的表中，避免重复存储。例如：

- `shop.customers` 存放顾客姓名、城市、会员等级；
- `shop.stores` 存放门店名称、城市；
- `shop.orders` 只存订单号、顾客 ID、门店 ID、状态和金额；
- `shop.order_items` 存订单中每本书的购买数量、成交单价和折扣；
- `shop.books` 存书名、定价、分类、出版社。

这种设计避免了在每条订单里重复保存顾客姓名和门店地址，但也意味着：**一次有意义的业务查询通常要从多张表组合数据**。例如“2026 年每个门店的订单由哪些顾客下过、金额多少”，需要把订单、顾客、门店连起来。

```mermaid
flowchart LR
    C[(customers<br/>顾客)] -->|customer_id| O[(orders<br/>订单)]
    S[(stores<br/>门店)] -->|store_id| O
    O -->|order_id| OI[(order_items<br/>订单明细)]
    B[(books<br/>图书)] -->|book_id| OI
    CAT[(categories<br/>分类)] -->|category_id| B
    PUB[(publishers<br/>出版社)] -->|publisher_id| B
```

`JOIN` 的工作就是按照连接条件，把左关系和右关系中满足条件的行组合成一行。逻辑上可以把它理解为：

1. 先形成左表与右表的笛卡尔积（所有行的两两组合）；
2. 再用连接条件筛选出满足条件的组合；
3. 必要时用外连接保留没有匹配上的行，并补 `NULL`。

当然，数据库不会真的先把整个笛卡尔积物化出来再筛选；物理执行器会根据代价选择嵌套循环、哈希连接或归并连接。但**逻辑模型**是理解 JOIN 的基础，尤其是排查“为什么行数变多了”的时候。

本章统一使用 `search_path`：

```sql
SET search_path TO shop, public;
```

---

## 6.2 JOIN 的逻辑模型与语法

### 6.2.1 CROSS JOIN 与笛卡尔积

`CROSS JOIN` 返回左表每一行与右表每一行的所有组合。若左表有 `M` 行、右表有 `N` 行，结果有 `M × N` 行。

```sql
SELECT count(*) AS cross_books_stores
FROM shop.books CROSS JOIN shop.stores;
```

```text
 cross_books_stores
--------------------
                128
```

32 本书、4 家门店，结果是 128 行。这个结果一般没有业务意义，但笛卡尔积有两个重要用途：

- 与 `WHERE` 条件配合，实现早期 SQL 风格的连接；
- 刻意生成组合，例如把 4 家门店和 12 个月份交叉，补齐“没有订单的月份”。

旧式的逗号写法与 `CROSS JOIN` 逻辑等价：

```sql
-- 旧式写法：逗号连接 + WHERE 过滤
SELECT count(*)
FROM shop.books b, shop.categories c
WHERE b.category_id = c.category_id;

-- 推荐写法：把连接条件直接写在 JOIN 上
SELECT count(*)
FROM shop.books b
JOIN shop.categories c ON c.category_id = b.category_id;
```

这两种写法都返回 32，但重点在于：**如果只写 `FROM a, b` 而忘记 `WHERE` 连接条件，就会得到笛卡尔积**。这种 bug 在开发环境的小表上可能只返回几十行，到了生产环境可能瞬间膨胀成几百万行。现代 SQL 建议始终使用显式 `JOIN ... ON`。

### 6.2.2 连接语法速查

| 语法 | 保留哪一侧 | 说明 |
|---|---|---|
| `a CROSS JOIN b` | 两侧全部组合 | 笛卡尔积 |
| `a JOIN b ON ...` | 只保留匹配行 | `JOIN` 等价于 `INNER JOIN` |
| `a LEFT [OUTER] JOIN b ON ...` | 保留左表全部行 | 右表无匹配时补 `NULL` |
| `a RIGHT [OUTER] JOIN b ON ...` | 保留右表全部行 | 左表无匹配时补 `NULL` |
| `a FULL [OUTER] JOIN b ON ...` | 保留两侧全部行 | 任一侧无匹配时另一侧补 `NULL` |
| `a JOIN b USING (col1, col2)` | 只保留匹配行 | 同名列连接，输出合并同名列 |
| `a NATURAL [LEFT] JOIN b` | 取决于连接类型 | 自动用所有同名列连接，生产环境不推荐 |

说明：

- `OUTER` 可以省略：`LEFT JOIN` 和 `LEFT OUTER JOIN` 完全相同。
- `INNER` 也可以省略：`JOIN` 就是内连接。
- `CROSS JOIN` 不能带 `ON` 子句；`INNER JOIN`、外连接通常需要 `ON` 或 `USING`。
- 连接类型名称中的“左/右”是**逻辑书写顺序**，不代表物理执行顺序。优化器可以对内连接重排连接顺序；外连接则有限制。

### 6.2.3 ON、USING 与 NATURAL JOIN

#### ON：最通用

`ON` 接收一个布尔表达式，可以是等值、非等值、复合条件，甚至包含 `OR`、`IS NULL`、函数表达式：

```sql
SELECT o.order_no, c.full_name
FROM shop.orders o
JOIN shop.customers c ON c.customer_id = o.customer_id
LIMIT 5;
```

推荐生产代码使用显式 `ON`，原因：

- 条件清楚，评审和排查容易；
- 可以使用复合键和非等值条件；
- 不会因为表结构新增同名列而悄悄改变语义。

#### USING：同名列的简写

当两张表的连接列同名且用等值连接时，可以用 `USING`：

```sql
SELECT order_id, order_no, customer_id, full_name
FROM shop.orders o
JOIN shop.customers c USING (customer_id)
ORDER BY order_id
LIMIT 5;
```

```text
 order_id |   order_no    | customer_id | full_name
----------+---------------+-------------+-----------
        1 | SO202501050001 |           8 | 郑凯
        2 | SO202501140002 |          15 | 彭飞
        3 | SO202501230003 |          22 | 刘悦
        4 | SO202502010004 |           5 | 孙妍
        5 | SO202502100005 |          12 | 何平
(5 rows)
```

`USING (customer_id)` 的语义与 `ON o.customer_id = c.customer_id` 相同，但输出有一个重要区别：

- `SELECT *` 时，`USING` 的连接列只输出一次，并且排在最前面；
- `ON` 会保留左右两边的同名列，`SELECT *` 会看到两列 `customer_id`。

即使使用 `USING`，仍然可以用表别名访问两侧的列：

```sql
SELECT o.order_id, o.customer_id, c.customer_id AS customer_id_right
FROM shop.orders o
JOIN shop.customers c USING (customer_id)
ORDER BY o.order_id
LIMIT 3;
```

```text
 order_id | customer_id | customer_id_right
----------+-------------+-------------------
        1 |           8 |                 8
        2 |          15 |                15
        3 |          22 |                22
```

**把 `USING` 和多个表连接时要小心**：如果左侧已经有两张表都含 `store_id`，再写 `USING (store_id)` 会产生歧义。示例库中 `orders` 和 `customers` 都有 `store_id`：

```sql
-- 错误：左表（orders + customers）里 store_id 出现两次
SELECT o.order_no, s.name
FROM shop.orders o
JOIN shop.customers c USING (customer_id)
JOIN shop.stores s USING (store_id);
```

```text
ERROR:  common column name "store_id" appears more than once in left table
```

修正方式是使用显式 `ON`，并明确用哪张表的列：

```sql
SELECT o.order_no, s.name AS store
FROM shop.orders o
JOIN shop.customers c ON c.customer_id = o.customer_id
JOIN shop.stores s ON s.store_id = o.store_id
LIMIT 3;
```

#### NATURAL JOIN：方便但危险

`NATURAL JOIN` 会自动找出两张表中**所有同名列**，并对它们全部做等值连接。示例库中 `shop.books` 与 `shop.categories` 都有 `category_id` 和 `description` 两列：

```sql
SELECT count(*) AS natural_books_categories
FROM shop.books NATURAL JOIN shop.categories;

SELECT count(*) AS using_books_categories
FROM shop.books JOIN shop.categories USING (category_id);
```

```text
 natural_books_categories
--------------------------
                        0

 using_books_categories
------------------------
                     32
```

`NATURAL JOIN` 的 0 行不是“没有图书和分类匹配”，而是因为它额外要求 `description` 也相等，而图书简介和分类描述本来就不相同。真正需要的是：

```sql
SELECT b.title, c.name AS category
FROM shop.books b
JOIN shop.categories c ON c.category_id = b.category_id
ORDER BY b.book_id
LIMIT 3;
```

**结论：生产代码中避免 `NATURAL JOIN`**。表结构增加一个同名辅助列（例如 `created_at`、`description`）就可能悄悄改变连接语义。用 `ON` 或 `USING` 把连接键写清楚。

---

## 6.3 INNER JOIN：只保留匹配行

### 6.3.1 两表和多表内连接

先看一个三表查询：2026 年以来最近 8 笔订单的订单号、顾客、门店、状态和金额。

```sql
SELECT o.order_no,
       c.full_name,
       s.name AS store,
       o.status,
       o.total_amount
FROM shop.orders o
JOIN shop.customers c ON c.customer_id = o.customer_id
JOIN shop.stores s ON s.store_id = o.store_id
WHERE o.ordered_at >= '2026-01-01'
ORDER BY o.ordered_at DESC, o.order_id DESC
LIMIT 8;
```

```text
    order_no     | full_name |    store     | status | total_amount
-----------------+-----------+--------------+--------+--------------
 SO202612170080  | 林霞      | 广州天河店   | 已完成 |       358.00
 SO202612080079  | 刘洋      | 北京朝阳店   | 已完成 |       174.00
 SO202611290078  | 谢禾      | 成都高新店   | 已退款 |       136.00
 SO202611200077  | 何平      | 成都高新店   | 已取消 |       280.00
 SO202611110076  | 孙妍      | 上海徐汇店   | 待付款 |       342.00
 SO202611020075  | 刘悦      | 上海徐汇店   | 已付款 |       123.00
 SO202610240074  | 彭飞      | 成都高新店   | 已发货 |       424.00
 SO202610150073  | 郑凯      | 广州天河店   | 已完成 |       203.00
(8 rows)
```

逐句理解：

- `FROM shop.orders o`：给 `orders` 一个短别名 `o`；
- `JOIN shop.customers c ON ...`：用 `customer_id` 把订单和顾客匹配起来；
- `JOIN shop.stores s ON ...`：继续把门店匹配起来；
- 只有三张表都匹配的订单才会输出。由于 `customers.customer_id` 和 `stores.store_id` 都是主键，每个订单最多匹配一个顾客、一个门店，所以结果仍然是“一行一个订单”；
- `WHERE` 在连接完成后过滤订单日期；
- `ORDER BY` 和 `LIMIT` 最后作用于结果集。

如果从 `orders` 再连接 `order_items`，结果粒度就会变成“一行一个订单明细”，因为一个订单有多条明细。这是下一节要讨论的多对多/一对多问题。

### 6.3.2 多对多连接：图书与作者

图书和作者是多对多关系：一本书可以有多个作者、译者、主编、绘者；一个作者也可以写多本书。示例库通过桥接表 `shop.book_authors` 实现：

```text
books (book_id) ──< book_authors (book_id, author_id, role) >── authors (author_id)
```

查询前 12 条“图书—创作者”组合：

```sql
SELECT b.title, a.name AS author, ba.role
FROM shop.book_authors ba
JOIN shop.books b ON b.book_id = ba.book_id
JOIN shop.authors a ON a.author_id = ba.author_id
ORDER BY b.book_id, ba.role, a.author_id
LIMIT 12;
```

```text
       title        | author | role
--------------------+--------+------
 SQL 进阶之路       | 陈默   | 主编
 SQL 进阶之路       | 林知远 | 作者
 PostgreSQL 内核笔记 | 陈默   | 主编
 PostgreSQL 内核笔记 | 赵衡   | 作者
 数据库设计实战     | 陈默   | 作者
 从零构建推荐系统   | 顾言   | 作者
 机器学习方法与实践 | 顾言   | 作者
 机器学习方法与实践 | 李明   | 审校
 Python 数据分析手册 | 王简   | 作者
 Python 数据分析手册 | 苏晴   | 审校
 Go 语言并发编程    | 唐晓   | 作者
 Rust 系统编程      | 唐晓   | 作者
(12 rows)
```

> 中文排序依赖数据库的 collation，不同环境的中文名称顺序可能不同；其他列的顺序由 `book_id`、`role` 决定。

桥接表的几个设计要点：

- `(book_id, author_id)` 是联合主键，防止同一作者在同一本书上出现两条完全相同的记录；
- 额外的 `role` 区分作者、译者、主编、绘者、审校；
- 两个外键分别指向 `books` 和 `authors`；
- 需要统计作者数量时，一定从桥接表出发，避免直接连接两张主表造成笛卡尔积。

示例库中 32 本书、38 条创作者关联，其中 26 本书有 1 位创作者，6 本书有 2 位创作者：

```sql
SELECT n_authors, count(*) AS books
FROM (
    SELECT b.book_id, count(ba.author_id) AS n_authors
    FROM shop.books b
    LEFT JOIN shop.book_authors ba ON ba.book_id = b.book_id
    GROUP BY b.book_id
) t
GROUP BY n_authors
ORDER BY n_authors;
```

```text
 n_authors | books
-----------+-------
         1 |    26
         2 |     6
(2 rows)
```

这里使用 `LEFT JOIN` 是为了保留可能没有创作者的图书；虽然本示例库中每本书至少有 1 条关联，但好的查询不应假设数据永远完整。

### 6.3.3 非等值连接

连接条件不一定是 `=`，可以是 `BETWEEN`、`<`、`>`、`@>` 等。下面的查询把图书按价格区间分组，统计每个价格带的图书数量、最低价和最高价：

```sql
WITH bands(min_price, max_price, label) AS (
    VALUES
        (0,     79.99, '80 元以下'),
        (80,   119.99, '80-119 元'),
        (120, 9999,   '120 元以上')
)
SELECT bands.label,
       count(*) AS books,
       min(b.price) AS min_price,
       max(b.price) AS max_price
FROM shop.books b
JOIN bands ON b.price BETWEEN bands.min_price AND bands.max_price
GROUP BY bands.label, bands.min_price
ORDER BY bands.min_price;
```

```text
   label    | books | min_price | max_price
------------+-------+-----------+-----------
 80 元以下  |    21 |     39.00 |     79.00
 80-119 元  |     9 |     86.00 |    118.00
 120 元以上 |     2 |    128.00 |    139.00
(3 rows)
```

注意：

- `BETWEEN a AND b` 等价于 `>= a AND <= b`，两个区间都包含端点；
- 上面的区间刻意不重叠，避免一本书同时落入两个价格带；
- 如果区间有重叠，一本书可能匹配多行，这是合法的，但要确认业务上是否需要“一对多”结果；
- 非等值连接通常不能用哈希连接或归并连接，往往走嵌套循环，或者需要范围索引/表达式索引辅助。数据量大时要特别关注执行计划。

---

## 6.4 外连接：保留没有匹配的行

内连接只返回两侧都有匹配的行。实际业务中经常需要“即使没有订单，也要列出顾客”或者“即使没有匹配记录，也要保留左侧主表”。这就是外连接。

### 6.4.1 LEFT JOIN

`LEFT JOIN` 保留左表的所有行；右表没有匹配时，右表列补 `NULL`。

查询所有员工及其直接经理和所属门店：

```sql
SELECT e.employee_id,
       e.name,
       e.role,
       m.name AS manager,
       s.name AS store
FROM shop.employees e
LEFT JOIN shop.employees m ON m.employee_id = e.manager_id
LEFT JOIN shop.stores s ON s.store_id = e.store_id
ORDER BY e.employee_id;
```

```text
 employee_id |   name   |     role      | manager |    store
-------------+----------+---------------+---------+--------------
           1 | 周明远   | 总经理        |         |
           2 | 王建国   | 华北区域经理  | 周明远  | 北京朝阳店
           3 | 李慧     | 华东区域经理  | 周明远  | 上海徐汇店
           4 | 陈志强   | 华南区域经理  | 周明远  | 广州天河店
           5 | 赵敏     | 西南区域经理  | 周明远  | 成都高新店
           6 | 刘洋     | 店长          | 王建国  | 北京朝阳店
           7 | 孙婷     | 店长          | 李慧    | 上海徐汇店
           8 | 吴磊     | 店长          | 陈志强  | 广州天河店
           9 | 郑欣     | 店长          | 赵敏    | 成都高新店
          10 | 张伟     | 店员          | 刘洋    | 北京朝阳店
          11 | 李娜     | 店员          | 孙婷    | 上海徐汇店
          12 | 王芳     | 店员          | 吴磊    | 广州天河店
          13 | 陈晨     | 店员          | 郑欣    | 成都高新店
          14 | 林可     | 数据分析师    | 周明远  |
(14 rows)
```

两个 `NULL` 说明了 `LEFT JOIN` 的行为：

- 周明远是总经理，`manager_id` 为 `NULL`，作为左表员工保留下来，右表经理列为 `NULL`；
- 林可是数据分析师，不属于任何门店，`store_id` 为 `NULL`，连接门店后 `store` 为 `NULL`，但员工行仍然保留。

如果把第二个 `LEFT JOIN` 改成 `JOIN`（内连接），林可就会被过滤掉。**混用连接类型时，要逐个确认每一张表是“必须存在”还是“可选关联”。**

### 6.4.2 计数陷阱：count(*) 不是 count(列)

外连接后做聚合时，`count(*)` 和 `count(右表列)` 的含义不同：

- 没有匹配的左表行，外连接会生成一行右侧全为 `NULL` 的记录；
- `count(*)` 把这一行也计入；
- `count(b.book_id)` 忽略 `NULL`，不会计数。

示例库中有 16 个分类，其中 4 个根分类本身没有直接挂图书（图书挂在子分类下）：

```sql
SELECT c.name,
       count(*) AS rows_with_star,
       count(b.book_id) AS books
FROM shop.categories c
LEFT JOIN shop.books b USING (category_id)
GROUP BY c.category_id, c.name
HAVING count(*) <> count(b.book_id)
ORDER BY c.category_id;
```

```text
  name  | rows_with_star | books
--------+----------------+-------
 文学   |              1 |     0
 计算机 |              1 |     0
 历史   |              1 |     0
 商业   |              1 |     0
(4 rows)
```

这 4 个分类在 `books` 中没有匹配，左连接后各产生一条“分类 + 图书列为 NULL”的记录：

- `count(*)` 为 1；
- `count(b.book_id)` 为 0。

如果希望没有图书的分类显示 0，还可以结合 `coalesce`：

```sql
SELECT c.name,
       count(b.book_id) AS books,
       coalesce(sum(b.stock), 0) AS stock
FROM shop.categories c
LEFT JOIN shop.books b USING (category_id)
GROUP BY c.category_id, c.name
ORDER BY books, c.category_id
LIMIT 6;
```

`sum`、`avg`、`min`、`max` 都会忽略 `NULL`，所以没有匹配时 `sum` 返回 `NULL`，`coalesce` 把它转成 0。`count(*)` 是唯一会数“空壳行”的常用聚合函数，要特别小心。

### 6.4.3 RIGHT JOIN

`RIGHT JOIN` 保留右表全部行，左表无匹配时补 `NULL`。它和交换左右表后的 `LEFT JOIN` 在逻辑上等价：

```sql
-- 保留所有门店，即使没有订单
SELECT s.name, count(o.order_id) AS orders
FROM shop.orders o
RIGHT JOIN shop.stores s ON s.store_id = o.store_id
GROUP BY s.store_id, s.name
ORDER BY s.store_id;
```

与下面写法结果相同：

```sql
SELECT s.name, count(o.order_id) AS orders
FROM shop.stores s
LEFT JOIN shop.orders o ON o.store_id = s.store_id
GROUP BY s.store_id, s.name
ORDER BY s.store_id;
```

实际项目中，`RIGHT JOIN` 比 `LEFT JOIN` 少见。原因是大多数查询从“主表/维度表”出发，主表放在左边更符合阅读习惯；多个外连接混在一起时，`LEFT JOIN ... RIGHT JOIN ...` 很容易让人混淆。**建议统一使用 `LEFT JOIN`，必要时调整表顺序。**

### 6.4.4 FULL JOIN

`FULL JOIN` 同时保留左右两侧的所有行；左表没有匹配的行右侧补 `NULL`，右表没有匹配的行左侧补 `NULL`。适合比较两个集合的并集，例如核对两个期间、两个数据源或新旧系统之间的差异。

先看一个最小示例：

```sql
WITH a(k, v) AS (
    VALUES ('A', 1), ('B', 2), ('C', 3)
),
b(k, v) AS (
    VALUES ('B', 20), ('C', 30), ('D', 40)
)
SELECT coalesce(a.k, b.k) AS k,
       a.v AS a_v,
       b.v AS b_v
FROM a FULL JOIN b USING (k)
ORDER BY k;
```

```text
 k | a_v | b_v
---+-----+-----
 A |   1 |
 B |   2 |  20
 C |   3 |  30
 D |     |  40
(4 rows)
```

- `A` 只在左表，右侧补 `NULL`；
- `D` 只在右表，左侧补 `NULL`；
- `B`、`C` 两侧都有；
- 使用 `USING (k)` 时，合并后的键列在 `FULL JOIN` 中会自动取非 `NULL` 的一侧，因此 `k` 列是 `A/B/C/D`；如果使用 `ON`，则要自己写 `coalesce(a.k, b.k)`。

一个更接近业务的例子：比较 2025 和 2026 年各渠道的订单量：

```sql
WITH y2025 AS (
    SELECT channel, count(*) AS n
    FROM shop.orders
    WHERE extract(year FROM ordered_at) = 2025
    GROUP BY channel
),
y2026 AS (
    SELECT channel, count(*) AS n
    FROM shop.orders
    WHERE extract(year FROM ordered_at) = 2026
    GROUP BY channel
)
SELECT coalesce(y2025.channel, y2026.channel) AS channel,
       coalesce(y2025.n, 0) AS orders_2025,
       coalesce(y2026.n, 0) AS orders_2026,
       coalesce(y2026.n, 0) - coalesce(y2025.n, 0) AS delta
FROM y2025
FULL JOIN y2026 USING (channel)
ORDER BY channel;
```

```text
 channel | orders_2025 | orders_2026 | delta
---------+-------------+-------------+-------
 App     |          11 |           9 |    -2
 门店    |          10 |          10 |     0
 小程序  |          10 |          10 |     0
 网页    |          10 |          10 |     0
(4 rows)
```

`FULL JOIN` 的结果可能包含大量 `NULL`，后续聚合或过滤时要明确“缺失”的业务含义。很多“找差异”的需求其实只需要 `LEFT JOIN ... WHERE ... IS NULL` 或 `NOT EXISTS`，不必使用 `FULL JOIN`。

### 6.4.5 核心陷阱：ON 与 WHERE 的区别

这是 SQL 初学者最容易犯、生产事故中最常见的外连接错误之一。

假设要列出每位顾客的已完成订单，即使该顾客没有已完成订单也要保留。两种写法看起来很像：

```sql
-- 写法 A：过滤条件放在 ON 里
SELECT count(*) AS rows_with_on_condition
FROM shop.customers c
LEFT JOIN shop.orders o
       ON o.customer_id = c.customer_id
      AND o.status = '已完成';
```

```sql
-- 写法 B：过滤条件放在 WHERE 里
SELECT count(*) AS rows_with_where_filter
FROM shop.customers c
LEFT JOIN shop.orders o
       ON o.customer_id = c.customer_id
WHERE o.status = '已完成';
```

```text
 rows_with_on_condition
------------------------
                     47

 rows_with_where_filter
-----------------------
                     33
```

为什么不同？

- **写法 A**：`ON` 条件在连接时生效。对于没有已完成订单的顾客，左表中的顾客行仍然保留，右表列补 `NULL`。24 位顾客中，有 10 位有已完成订单，共 33 笔；其余 14 位各产生一条全 `NULL` 的订单行，总计 33 + 14 = 47 行。
- **写法 B**：先做 `LEFT JOIN`，再对连接结果执行 `WHERE o.status = '已完成'`。没有匹配的顾客行中 `o.status` 是 `NULL`，不满足条件，被过滤掉。最终只剩 33 条已完成订单，效果等同于内连接。

正确统计每位顾客的已完成订单数（包括 0）：

```sql
SELECT c.customer_id,
       c.full_name,
       count(o.order_id) AS completed_orders
FROM shop.customers c
LEFT JOIN shop.orders o
       ON o.customer_id = c.customer_id
      AND o.status = '已完成'
GROUP BY c.customer_id, c.full_name
ORDER BY completed_orders, c.customer_id
LIMIT 8;
```

```text
 customer_id | full_name | completed_orders
-------------+-----------+------------------
           3 | 王敏      |                0
           4 | 赵磊      |                0
           5 | 孙妍      |                0
           7 | 吴婷      |                0
          10 | 黄波      |                0
          11 | 徐静      |                0
          12 | 何平      |                0
          15 | 彭飞      |                0
(8 rows)
```

全表共有 14 位顾客的已完成订单数为 0：

```sql
SELECT count(*) AS customers_without_completed_orders
FROM shop.customers c
WHERE NOT EXISTS (
    SELECT 1
    FROM shop.orders o
    WHERE o.customer_id = c.customer_id
      AND o.status = '已完成'
);
```

```text
 customers_without_completed_orders
-----------------------------------
                                14
```

**记忆规则**：

- 外连接中，希望**保留左表所有行**时，对右表的过滤条件应放在 `ON` 中；
- 对左表的过滤条件放在 `WHERE` 中（例如只查看某个城市的顾客）；
- 如果对右表过滤条件放在 `WHERE` 中，且条件不包含 `IS NULL`，通常会把外连接变成内连接；
- 确实想找“没有匹配”的行时，使用 `LEFT JOIN ... WHERE right.key IS NULL` 或 `NOT EXISTS`，这是有意为之的反连接。

另外，`WHERE` 中的条件最好放在**非空列**上。例如 `WHERE b.publisher_id IS NULL` 可能表示“图书没有出版社”，也可能被外连接补齐的 `NULL` 混淆；用 `b.book_id IS NULL`（主键非空）更可靠。

### 6.4.6 NULL 与连接

SQL 中的 `NULL` 表示“未知”或“不适用”。它有几个重要性质：

- `NULL = NULL` 的结果是 `NULL`（未知），不是 `TRUE`；
- `WHERE`/`ON` 只接受 `TRUE`，所以 `NULL` 条件不会让行匹配；
- 外连接补出来的 `NULL` 与原先存在的 `NULL` 在查询结果中看起来一样，但语义可能不同。

下面的小例子展示 NULL 在连接中的行为：

```sql
WITH t(id, parent_id) AS (
    VALUES (1, NULL), (2, 1), (3, NULL), (4, 1)
)
SELECT a.id AS a_id, b.id AS b_id
FROM t a
JOIN t b ON a.parent_id = b.parent_id
ORDER BY a_id, b_id;
```

```text
 a_id | b_id
------+------
    2 |    2
    2 |    4
    4 |    2
    4 |    4
(4 rows)
```

`id=1` 和 `id=3` 的 `parent_id` 都是 `NULL`，但它们不会互相匹配，因为 `NULL = NULL` 不成立。如果确实需要把两个 `NULL` 视为相等，使用 `IS NOT DISTINCT FROM`：

```sql
WITH t(id, parent_id) AS (
    VALUES (1, NULL), (2, 1), (3, NULL), (4, 1)
)
SELECT a.id AS a_id, b.id AS b_id
FROM t a
JOIN t b ON a.parent_id IS NOT DISTINCT FROM b.parent_id
ORDER BY a_id, b_id;
```

```text
 a_id | b_id
------+------
    1 |    1
    1 |    3
    2 |    2
    2 |    4
    3 |    1
    3 |    3
    4 |    2
    4 |    4
(8 rows)
```

`IS NOT DISTINCT FROM` 是 NULL-safe 的等值比较，适合处理“空值也算同组”的场景。但要注意，它通常不如普通等值连接那样容易利用索引，数据量大时应实测计划，或先把 `NULL` 规范化为业务上的哨兵值。

---

## 6.5 自连接：同一张表扮演两个角色

自连接就是一张表与自身连接。关键在于**必须为同一张表起不同的别名**，否则数据库无法区分两个角色。

```sql
-- 错误：表名重复，数据库无法区分
SELECT name
FROM shop.categories
JOIN shop.categories ON categories.parent_id = categories.category_id;
```

```text
ERROR:  table name "categories" specified more than once
```

正确写法：

```sql
SELECT c.category_id,
       c.name AS category,
       p.name AS parent
FROM shop.categories c
LEFT JOIN shop.categories p ON p.category_id = c.parent_id
ORDER BY c.category_id;
```

```text
 category_id | category | parent
-------------+----------+--------
           1 | 文学     |
           2 | 小说     | 文学
           3 | 散文     | 文学
           4 | 诗歌     | 文学
           5 | 计算机   |
           6 | 数据库   | 计算机
           7 | 编程语言 | 计算机
           8 | 人工智能 | 计算机
           9 | 历史     |
          10 | 中国史   | 历史
          11 | 世界史   | 历史
          12 | 商业     |
          13 | 管理     | 商业
          14 | 经济     | 商业
          15 | 儿童     |
          16 | 少儿科普 | 儿童
(16 rows)
```

这里 `c` 表示子分类，`p` 表示父分类。使用 `LEFT JOIN` 是为了保留根分类（`parent_id IS NULL`）；如果使用内连接，5 个根分类会消失，只剩 11 个子分类。

前面员工与经理的查询也是自连接：

```sql
SELECT e.name AS employee, m.name AS manager
FROM shop.employees e
LEFT JOIN shop.employees m ON m.employee_id = e.manager_id
WHERE e.employee_id IN (1, 2, 14)
ORDER BY e.employee_id;
```

```text
 employee | manager
----------+---------
 周明远   |
 王建国   | 周明远
 林可     | 周明远
(3 rows)
```

自连接的注意事项：

1. **别名要表达角色**：`c`/`p`、`employee`/`manager`，比 `t1`/`t2` 更易读。
2. **连接方向很重要**：`e.manager_id = m.employee_id` 表示“员工的经理是谁”；如果写反了关系，会得到“谁把谁当经理”。
3. **自连接只能展开一层**：上面的分类查询只能显示直接父分类。要查“文学 → 小说 → 推理”这样的整条路径，需要递归 CTE，第 8 章会详细讲。
4. **索引帮助**：`shop.employees.manager_id` 有索引 `employees_manager_id_idx`，自连接查找经理时可以利用；没有索引时，大表自连接可能退化为嵌套循环全表扫描。
5. **避免无连接条件的自连接**：`FROM employees e JOIN employees m` 没有 `ON` 会产生 14 × 14 = 196 行的笛卡尔积，而不是 14 组“上下级”关系。

---

## 6.6 LATERAL：让子查询引用左侧表

### 6.6.1 为什么需要 LATERAL

普通子查询出现在 `FROM` 中时，不能引用前面的表：

```sql
-- 错误：子查询不能引用外层的 s
SELECT s.name, x.order_no
FROM shop.stores s
JOIN (
    SELECT o.order_no
    FROM shop.orders o
    WHERE o.store_id = s.store_id
    ORDER BY o.total_amount DESC
    LIMIT 1
) x ON true;
```

LATERAL 允许 `FROM` 中的子查询引用它左边的表，起到“为每个左表行执行一次相关查询”的作用：

```sql
SELECT s.name AS store, x.order_no
FROM shop.stores s
CROSS JOIN LATERAL (
    SELECT o.order_no
    FROM shop.orders o
    WHERE o.store_id = s.store_id
    ORDER BY o.total_amount DESC, o.order_id
    LIMIT 1
) x
ORDER BY s.store_id;
```

`LATERAL` 可以理解为把右侧子查询变成“带参数的子查询”，参数来自左侧表当前行。它不是语法糖那么简单：它明确表达了一种依赖顺序，执行计划通常表现为嵌套循环（Nested Loop），因此索引和 `LIMIT` 非常重要。

语法要点：

- `CROSS JOIN LATERAL (...)`：子查询返回 0 行时，左表当前行也被丢弃；
- `LEFT JOIN LATERAL (...) ON true`：子查询返回 0 行时，保留左表行并用 `NULL` 填充右侧；
- `LATERAL` 只能引用它**左边**的 `FROM` 项，不能引用右边的表；
- 子查询可以返回多行、多列；普通标量子查询放在 `SELECT` 列表中时只能返回一行一列；
- `LEFT JOIN LATERAL` 必须写 `ON true`（或其它连接条件），不能省略 `ON`。

### 6.6.2 每个分组取前 N 条

经典需求：每家门店取金额最高的 3 笔订单。

```sql
SELECT s.name AS store,
       x.order_no,
       x.status,
       x.total_amount
FROM shop.stores s
CROSS JOIN LATERAL (
    SELECT o.order_no, o.status, o.total_amount
    FROM shop.orders o
    WHERE o.store_id = s.store_id
    ORDER BY o.total_amount DESC, o.order_id
    LIMIT 3
) x
ORDER BY s.store_id, x.total_amount DESC;
```

```text
    store     |    order_no     | status | total_amount
--------------+-----------------+--------+--------------
 北京朝阳店   | SO202601270044  | 已完成 |       427.00
 北京朝阳店   | SO202506250020  | 已完成 |       396.00
 北京朝阳店   | SO202607080062  | 已发货 |       350.00
 上海徐汇店   | SO202611110076  | 待付款 |       342.00
 上海徐汇店   | SO202511070035  | 已完成 |       333.00
 上海徐汇店   | SO202504050011  | 已完成 |       317.00
 广州天河店   | SO202510110032  | 已完成 |       419.00
 广州天河店   | SO202612170080  | 已完成 |       358.00
 广州天河店   | SO202503090008  | 已完成 |       327.00
 成都高新店   | SO202603220050  | 已发货 |       449.00
 成都高新店   | SO202610240074  | 已发货 |       424.00
 成都高新店   | SO202501140002  | 已发货 |       346.00
(12 rows)
```

每家门店 3 行，4 家门店共 12 行。注意 `ORDER BY total_amount DESC, order_id` 中的 `order_id` 是“稳定的决胜条件”：金额相同的订单也有确定顺序，避免分页或重复执行结果抖动。

性能提示：这类查询的理想索引是：

```sql
CREATE INDEX orders_store_amount_idx ON shop.orders (store_id, total_amount DESC);
```

- 外层每家门店取一行；
- 内层按 `(store_id, total_amount DESC)` 找到前 3 条后立即停止；
- 如果没有合适索引，每家门店都需要扫描/排序该门店的全部订单；门店和订单越多，代价越大；
- 字段顺序很重要：等值条件 `store_id` 在前，排序列 `total_amount` 在后。

### 6.6.3 LEFT JOIN LATERAL：保留没有匹配的分组

`CROSS JOIN LATERAL` 在内层无结果时会丢弃外层行。要保留所有分类（包括没有直接图书的根分类），使用 `LEFT JOIN LATERAL`：

```sql
SELECT c.category_id,
       c.name AS category,
       x.title,
       x.published_on
FROM shop.categories c
LEFT JOIN LATERAL (
    SELECT b.title, b.published_on
    FROM shop.books b
    WHERE b.category_id = c.category_id
    ORDER BY b.published_on DESC, b.book_id
    LIMIT 1
) x ON true
ORDER BY c.category_id;
```

```text
 category_id | category |       title        | published_on
-------------+----------+--------------------+--------------
           1 | 文学     |                    |
           2 | 小说     | 月落长安           | 2025-02-20
           3 | 散文     | 写给时间的信       | 2024-11-05
           4 | 诗歌     | 海边的十四行       | 2025-07-15
           5 | 计算机   |                    |
           6 | 数据库   | PostgreSQL 内核笔记 | 2025-09-01
           7 | 编程语言 | 云原生架构         | 2025-05-11
           8 | 人工智能 | 从零构建推荐系统   | 2025-01-10
           9 | 历史     |                    |
          10 | 中国史   | 长江与黄河         | 2024-12-01
          11 | 世界史   | 海洋与帝国         | 2025-06-08
          12 | 商业     |                    |
          13 | 管理     | 创新者的日常       | 2024-01-25
          14 | 经济     | 数字时代的消费     | 2025-03-03
          15 | 儿童     | 小狐狸的四季       | 2024-04-01
          16 | 少儿科普 | 星星为什么会发光   | 2024-09-10
(16 rows)
```

结果保留 16 个分类，其中 4 个根分类的右侧列为 `NULL`。如果改成 `CROSS JOIN LATERAL`，结果只有 12 行。和 `LEFT JOIN` 一样，**是否保留无匹配行取决于业务语义**。

### 6.6.4 LATERAL 与集合返回函数

`LATERAL` 也常用于展开数组、JSON 数组或调用返回多行的函数。例如查询顾客标签：

```sql
SELECT c.customer_id, c.full_name, t.tag
FROM shop.customers c
CROSS JOIN LATERAL unnest(c.tags) AS t(tag)
ORDER BY c.customer_id, t.tag
LIMIT 8;
```

```text
 customer_id | full_name | tag
-------------+-----------+------
           1 | 陈雨      | 技术
           1 | 陈雨      | 高频
           2 | 刘洋      | 历史
           3 | 王敏      | 文学
           4 | 赵磊      | 技术
           4 | 赵磊      | 高频
           5 | 孙妍      | 商业
           6 | 周强      | 技术
(8 rows)
```

这里 `unnest(c.tags)` 是一个集合返回函数（SRF），`AS t(tag)` 同时定义了表别名 `t` 和列别名 `tag`。如果某位顾客的 `tags` 是空数组：

- `CROSS JOIN LATERAL unnest(c.tags)` 不会返回该顾客的任何行；
- `LEFT JOIN LATERAL unnest(c.tags) AS t(tag) ON true` 会保留顾客，`tag` 为 `NULL`。

`LATERAL` 还可以搭配 `jsonb_each`、`jsonb_array_elements`、`regexp_split_to_table`、`generate_series` 等。第 14、15 章会结合窗口函数和 JSON 展开更多用法。

性能上，`LATERAL` 不是“魔法优化器”：它往往意味着对左表每一行执行一次右侧子查询。左表有 100 万行、右侧没有合适索引时，代价可能非常高。使用前先确认：

1. 连接列上有索引；
2. 子查询有 `LIMIT` 或能快速提前结束；
3. 不要把可以在集合层面完成的工作，无意中写成逐行相关子查询。

---

## 6.7 半连接与反连接

### 6.7.1 概念

半连接（semi join）和反连接（anti join）不是 SQL 中的关键字，而是两种逻辑操作：

- **半连接**：左表中“至少存在一条匹配右表记录”的行，且每个左表行只输出一次；
- **反连接**：左表中“不存在匹配右表记录”的行。

它们常用的实现方式是 `EXISTS` / `NOT EXISTS`：

```sql
-- 半连接：有图书的分类
SELECT c.category_id, c.name
FROM shop.categories c
WHERE EXISTS (
    SELECT 1
    FROM shop.books b
    WHERE b.category_id = c.category_id
)
ORDER BY c.category_id;

-- 反连接：没有图书的分类
SELECT c.category_id, c.name
FROM shop.categories c
WHERE NOT EXISTS (
    SELECT 1
    FROM shop.books b
    WHERE b.category_id = c.category_id
)
ORDER BY c.category_id;
```

反连接查询的输出：

```text
 category_id |  name
-------------+--------
           1 | 文学
           5 | 计算机
           9 | 历史
          12 | 商业
(4 rows)
```

统计两类分类的数量：

```sql
SELECT count(*) FILTER (WHERE EXISTS (
           SELECT 1 FROM shop.books b WHERE b.category_id = c.category_id
       )) AS categories_with_books,
       count(*) FILTER (WHERE NOT EXISTS (
           SELECT 1 FROM shop.books b WHERE b.category_id = c.category_id
       )) AS categories_without_books
FROM shop.categories c;
```

```text
 categories_with_books | categories_without_books
-----------------------+--------------------------
                    12 |                        4
```

为什么不用 `JOIN` 加 `DISTINCT`？也可以，但通常更差：

```sql
-- 能实现类似半连接，但会生成重复行，需要 DISTINCT 去重
SELECT DISTINCT c.category_id, c.name
FROM shop.categories c
JOIN shop.books b ON b.category_id = c.category_id;
```

`EXISTS` 的优势：

- 语义直接表达“存在性”，不需要先去重；
- 找到第一条匹配就可以停止，优化器还可以把它转换成哈希半连接；
- 不会因为右表一个左键对应多行而放大结果集；
- `NOT EXISTS` 对 `NULL` 更安全（见下文）。

### 6.7.2 LEFT JOIN 实现反连接

反连接也可以用 `LEFT JOIN ... WHERE right.key IS NULL` 实现：

```sql
SELECT c.category_id, c.name
FROM shop.categories c
LEFT JOIN shop.books b ON b.category_id = c.category_id
WHERE b.book_id IS NULL
ORDER BY c.category_id;
```

输出同样是 4 个没有图书的分类。使用这个模式时，`WHERE` 中必须引用右表**连接键**或非空列（如 `b.book_id`）；如果引用可空列（如 `b.publisher_id`），可能把“右表存在但该列为空”的行误判为“右表不存在”。

### 6.7.3 NOT IN 的 NULL 陷阱

`NOT IN` 与包含 `NULL` 的子查询一起使用时，结果可能会让人意外。找出“不是任何分类父节点的叶子分类”，直觉写法：

```sql
SELECT count(*) AS not_in_count
FROM shop.categories c
WHERE c.category_id NOT IN (
    SELECT parent_id FROM shop.categories
);
```

```text
 not_in_count
--------------
            0
```

但结果不是 0 吗？根分类的 `parent_id` 是 `NULL`，叶子分类当然不在任何父节点中，为什么返回 0？

原因是子查询返回了 `NULL`。对于任意 `x`：

```text
x NOT IN (1, 2, NULL)
= NOT (x = 1 OR x = 2 OR x = NULL)
= NOT (FALSE OR FALSE OR NULL)
= NULL
```

`WHERE` 只保留 `TRUE`，所以 0 行。正确写法有两种：

```sql
-- 办法一：在子查询里排除 NULL
SELECT count(*) AS not_in_nonnull
FROM shop.categories c
WHERE c.category_id NOT IN (
    SELECT parent_id FROM shop.categories WHERE parent_id IS NOT NULL
);

-- 办法二：使用 NOT EXISTS，通常更推荐
SELECT count(*) AS leaves
FROM shop.categories c
WHERE NOT EXISTS (
    SELECT 1 FROM shop.categories child WHERE child.parent_id = c.category_id
);
```

两个查询都返回 11，表示 11 个叶子分类。**规则：只要子查询可能返回 NULL，就优先用 `NOT EXISTS`，不要用 `NOT IN`。**

### 6.7.4 半连接/反连接与 INNER JOIN 的区别

- `INNER JOIN` 会保留右表的每一条匹配，左表一行可能变成多行；
- 半连接只关心“有没有匹配”，左表一行最多输出一次；
- 反连接只关心“没有匹配”，不会输出右表列。

例如一位顾客有 5 笔订单：

- `customers JOIN orders` 返回 5 行；
- `customers WHERE EXISTS (SELECT 1 FROM orders ...)` 只返回 1 行顾客。

如果只需要顾客信息，不需要订单明细，用 `EXISTS` 或 `IN` 更符合语义，也更不容易误用 `DISTINCT` 修补重复。

---

## 6.8 连接算法与执行计划

### 6.8.1 三种物理连接算法

SQL 只描述“要连接什么”，优化器负责决定“怎么连接”。PostgreSQL 常用的三种连接算法：

| 算法 | 基本机制 | 支持条件 | 内存/排序 | 适合场景 |
|---|---|---|---|---|
| Nested Loop（嵌套循环） | 外层每行，扫描内层找匹配；内层有索引时只做索引查找 | 任意连接条件 | 通常不排序、不占大内存 | 外表很小且选择性高；内表连接列有索引；非等值连接 |
| Hash Join（哈希连接） | 对一个输入建哈希表，另一个输入逐行探测 | 等值连接 | 需要 `work_mem`；数据大时可能分批落盘 | 大表等值连接；输入无序；没有合适索引 |
| Merge Join（归并连接） | 两侧按连接键排序（或利用索引顺序），再同步归并 | 等值连接 | 需要排序；可利用索引顺序避免排序 | 大表已按连接键有序；需要输出有序；索引提供顺序 |

三种算法的选择不是由 `JOIN` 的写法决定的：`LEFT JOIN` 既可能走哈希连接，也可能走嵌套循环或归并连接。**连接类型（INNER/LEFT）和物理算法是两个不同维度。**

```mermaid
flowchart TD
    A[JOIN 查询] --> B{连接条件是否只有等值比较?}
    B -- 否 --> NL[Nested Loop 候选]
    B -- 是 --> C{输入是否已按连接键有序?}
    C -- 是 --> MJ[Merge Join 候选]
    C -- 否 --> D{外表小且内表有索引?}
    D -- 是 --> NL
    D -- 否 --> HJ[Hash Join 候选]
    D --> MJ
```

上图只是决策直觉，不是 PostgreSQL 的固定规则。最终选择取决于代价估算、统计信息、`work_mem`、并行度、索引可用性等因素。

### 6.8.2 阅读 EXPLAIN

使用 `EXPLAIN (ANALYZE, BUFFERS)` 查看真实执行情况：



```sql
EXPLAIN (ANALYZE, BUFFERS, COSTS OFF, TIMING OFF)
SELECT o.order_no, c.full_name
FROM shop.orders o
JOIN shop.customers c ON c.customer_id = o.customer_id
WHERE o.order_no = 'SO202612170080';
```

```text
Hash Join (actual rows=1.00 loops=1)
  Hash Cond: (c.customer_id = o.customer_id)
  Buffers: shared hit=6
  ->  Seq Scan on customers c (actual rows=24.00 loops=1)
        Buffers: shared hit=1
  ->  Hash (actual rows=1.00 loops=1)
        Buckets: 1024  Batches: 1  Memory Usage: 9kB
        Buffers: shared hit=5
        ->  Seq Scan on orders o (actual rows=1.00 loops=1)
              Filter: (order_no = 'SO202612170080'::text)
              Rows Removed by Filter: 79
              Buffers: shared hit=5
Planning Time: 0.156 ms
Execution Time: 0.043 ms
```

逐行解读：

- `Hash Join`：优化器选择了哈希连接；
- `Hash Cond: (c.customer_id = o.customer_id)`：哈希连接使用的等值条件；
- 缩进表示树形结构：`Seq Scan on orders` 是 `Hash` 的子节点，`Hash` 和 `Seq Scan on customers` 是 `Hash Join` 的两个输入；
- `actual rows=1.00 loops=1`：实际输出 1 行，循环 1 次；
- `Rows Removed by Filter: 79`：扫描了 80 行订单，过滤掉 79 行，留下 1 行；
- `Buffers: shared hit=6`：从共享缓冲区命中了 6 个块，而不是执行了 6 次 I/O；
- `Buckets: 1024 Batches: 1 Memory Usage: 9kB`：哈希表只有一个批次，完全在内存中；如果 `Batches > 1`，说明内存不足，哈希表分批落盘，通常需要关注 `work_mem`。

**为什么订单号上有唯一索引，却没有走索引？** 因为示例库只有 80 行订单，顺序扫描 5 个数据块比走索引再回表更便宜。优化器基于代价估算，不是看到索引就一定要用。小表上的执行计划不能直接代表生产环境的大表；这也是为什么性能测试要有接近真实的数据量。

### 6.8.3 嵌套循环：索引让“逐行查找”变快

在某些情况下，优化器会选择嵌套循环。为了观察算法本身，我们可以临时关闭其它连接方式并关闭顺序扫描，强制它使用索引（**这些 `enable_*` 参数只用于实验和诊断，不应作为生产优化手段**）：

```sql
BEGIN;
SET LOCAL enable_seqscan = off;
SET LOCAL enable_hashjoin = off;
SET LOCAL enable_mergejoin = off;

EXPLAIN (ANALYZE, BUFFERS, COSTS OFF, TIMING OFF)
SELECT o.order_no, c.full_name
FROM shop.orders o
JOIN shop.customers c ON c.customer_id = o.customer_id
WHERE o.order_no = 'SO202612170080';

ROLLBACK;
```

```text
Nested Loop (actual rows=1.00 loops=1)
  Buffers: shared hit=4
  ->  Index Scan using orders_order_no_key on orders o (actual rows=1.00 loops=1)
        Index Cond: (order_no = 'SO202612170080'::text)
        Index Searches: 1
        Buffers: shared hit=2
  ->  Index Scan using customers_pkey on customers c (actual rows=1.00 loops=1)
        Index Cond: (customer_id = o.customer_id)
        Index Searches: 1
        Buffers: shared hit=2
Planning Time: 0.040 ms
Execution Time: 0.016 ms
```

阅读这个计划：

- 外层通过 `orders_order_no_key` 精确定位 1 行订单；
- 内层拿着当前订单的 `customer_id`，通过 `customers_pkey` 查找顾客；
- 外层只有 1 行，内层索引查找 1 次，总代价极低；
- 如果外层是 100 万行、内层没有索引，嵌套循环会对每行做全表扫描，代价爆炸；
- 如果内层有索引，嵌套循环的近似代价是 `外层行数 × 索引查找代价`，适合“外表小、内表大但有索引”的场景。

`Index Searches: 1` 是 PG 18/19 执行计划中更细的统计信息；不同小版本可能略有差异，核心看 `Index Cond`、`loops` 和 `Buffers`。

### 6.8.4 归并连接：两侧有序时的高效合并

归并连接要求两侧按连接键有序。可以强制优化器使用归并连接来观察它的计划：

```sql
BEGIN;
SET LOCAL enable_hashjoin = off;
SET LOCAL enable_nestloop = off;

EXPLAIN (ANALYZE, BUFFERS, COSTS OFF, TIMING OFF)
SELECT o.order_no, s.name
FROM shop.orders o
JOIN shop.stores s ON s.store_id = o.store_id
ORDER BY o.store_id, o.order_id
LIMIT 10;

ROLLBACK;
```

计划节选：

```text
Limit
  ->  Incremental Sort
        Sort Key: o.store_id, o.order_id
        Presorted Key: o.store_id
        ->  Merge Join
              Merge Cond: (o.store_id = s.store_id)
              ->  Sort
                    Sort Key: o.store_id
                    ->  Seq Scan on orders o
              ->  Sort
                    Sort Key: s.store_id
                    ->  Seq Scan on stores s
```

这里两侧原本都没有按 `store_id` 有序，因此 `Merge Join` 下方各有一个 `Sort`；上面的 `Incremental Sort` 则是为了满足最终 `ORDER BY o.store_id, o.order_id`。如果 `orders.store_id` 上有合适的索引，优化器可能用索引扫描直接提供有序输入，省掉排序。

归并连接的特点：

- 只支持等值连接；
- 如果输入已经有序（索引顺序、上游 `Sort` 或 `Merge`），合并阶段只需线性扫描；
- 排序本身有代价，可能使用内存或临时文件；大结果集的排序要关注 `work_mem`；
- 对需要按连接键排序输出的查询，归并连接可能顺带完成排序，减少一次 Sort。

### 6.8.5 哈希连接：大表等值连接的常见选择

哈希连接分两个阶段：

1. **Build（构建）**：读取一个输入，把连接键和行放入哈希表；优化器通常选择估算结果较小的一侧作为构建侧；
2. **Probe（探测）**：读取另一个输入，对每行计算哈希并找到匹配的桶。

在示例库中对 `order_items` 和 `books` 做聚合连接：

```sql
EXPLAIN (ANALYZE, BUFFERS, COSTS OFF, TIMING OFF)
SELECT b.title, count(*) AS n
FROM shop.order_items oi
JOIN shop.books b ON b.book_id = oi.book_id
GROUP BY b.title
ORDER BY n DESC, b.title
LIMIT 5;
```

计划中会出现：

- `Hash Join`，连接条件 `(oi.book_id = b.book_id)`；
- 一侧是 `Seq Scan on order_items`（161 行）；
- 一侧是 `Seq Scan on books` 后接 `Hash`（32 行）；
- 上方还有 `HashAggregate` 和 `Sort`/top-N heapsort；
- `Batches: 1` 表示哈希表在内存中完成。

哈希连接的注意点：

- 只支持等值连接（`=`，以及某些可哈希的等值表达式）；`<`、`BETWEEN`、`IS NOT DISTINCT FROM` 等通常不能直接用普通哈希连接；
- 构建侧越大，哈希表越大；如果超过 `work_mem`，会分成多个批次写临时文件，执行时间可能显著上升；
- 统计信息错误时，优化器可能低估构建侧大小，导致内存不足或选错连接顺序；
- 哈希连接不保证输出顺序；需要 `ORDER BY` 时必须显式写。

### 6.8.6 连接顺序与统计信息

对于纯内连接，连接满足交换律和结合律，优化器可以自由重排：

```text
A JOIN B JOIN C  ≡  C JOIN A JOIN B  （内连接，逻辑等价）
```

但外连接不满足这种自由重排：

```text
(A LEFT JOIN B) LEFT JOIN C  ≠  A LEFT JOIN (B LEFT JOIN C)
```

优化器必须尊重外连接保留一侧的语义，连接顺序和条件下推都受到限制。这也是为什么“把 INNER 改成 LEFT”有时会让执行计划变得差很多。

影响连接计划的关键统计信息：

- 表的行数估计；
- 列的 `null_frac`、`n_distinct`、`most_common_vals`、直方图；
- 多列相关性（例如 `store_id` 与 `status` 的相关性）可以用扩展统计信息描述；
- 索引的相关性 `correlation` 影响索引扫描和归并连接的代价估算。

批量导入大量数据后，如果自动分析还没运行，计划可能严重偏离实际。可以手动执行：

```sql
ANALYZE shop.orders;
ANALYZE shop.order_items;
ANALYZE shop.books;
```

查看列级统计信息：

```sql
SELECT attname, null_frac, n_distinct, most_common_vals
FROM pg_stats
WHERE schemaname = 'shop' AND tablename = 'orders'
ORDER BY attname;
```

不要依赖“小表上看索引没用”来删除索引；也不要依赖“某次执行走了哈希连接”来判断算法好坏。计划是代价模型在**当前统计信息和参数**下的选择。

### 6.8.7 连接查询的索引设计

PostgreSQL **不会自动为外键列创建索引**。示例库的 `00-schema.sql` 手工创建了：

```sql
CREATE INDEX orders_customer_id_idx ON shop.orders (customer_id);
CREATE INDEX orders_store_status_idx ON shop.orders (store_id, status);
CREATE INDEX order_items_book_id_idx ON shop.order_items (book_id);
CREATE INDEX books_category_id_idx ON shop.books (category_id);
CREATE INDEX employees_manager_id_idx ON shop.employees (manager_id);
```

这些索引服务于两类查询：

1. **从父表查子表**：例如“某个顾客的订单”“某个分类的图书”，需要子表外键列有索引；
2. **连接查找**：嵌套循环中，内表连接列有索引可以大幅降低代价。

连接索引设计原则：

- 等值连接的列放在前面；
- 复合索引中，等值条件列在前，范围/排序列在后；
- 例如“每家门店金额前 3 的订单”适合 `(store_id, total_amount DESC)`；
- 覆盖索引用 `INCLUDE (col)` 把查询需要的列放进索引叶子，减少回表；
- 不要给每个列都建单列索引；索引会占用空间并增加写入成本；
- 连接条件的类型要匹配，避免隐式类型转换导致索引失效；
- 外连接中，如果过滤条件放在 `ON` 而不是 `WHERE`，索引使用方式可能不同，要以实际计划为准。

### 6.8.8 并行连接

数据量大时，PostgreSQL 可以并行执行顺序扫描、哈希连接和部分聚合。计划中可能出现：

- `Gather` / `Gather Merge`：收集并行 worker 的结果；
- `Parallel Seq Scan`：多个进程并行扫描；
- `Parallel Hash`：并行构建哈希表；
- `Workers Planned` / `Workers Launched`。

示例库数据量很小，优化器不会启动并行 worker。并行查询适合大表扫描和大型哈希连接，但并行度、内存和 worker 数量会影响总资源消耗；第 20 章会结合监控继续讨论。

---

## 6.9 常见错误与排查清单

### 错误 1：漏写 ON，得到笛卡尔积

```sql
-- 危险：没有连接条件
SELECT count(*)
FROM shop.orders o, shop.order_items oi;
```

结果行数等于 80 × 161 = 12,880，而不是 161 条订单明细。更危险的是再连接一张表，行数继续相乘。**排查方法**：检查每个 `JOIN` 是否都有 `ON`/`USING`；看到结果行数远超预期时，先检查连接键是否唯一。

### 错误 2：外连接后把右表条件写在 WHERE

前面已经演示：`LEFT JOIN ... ON ... AND o.status = '已完成'` 与 `LEFT JOIN ... ON ... WHERE o.status = '已完成'` 分别返回 47 行和 33 行。**排查方法**：问自己“没有右表匹配时，左表行还要不要？”如果要，就把右表过滤放在 `ON`；如果要丢掉，明确写成 `INNER JOIN` 或 `WHERE ... IS NOT NULL`。

### 错误 3：用 count(*) 统计关联数量

`LEFT JOIN` 后 `count(*)` 会把补 `NULL` 的行算进去。没有图书的分类 `count(*) = 1`、`count(b.book_id) = 0`。**排查方法**：统计“右表数量”时使用右表非空列，或 `count(DISTINCT right.id)`。

### 错误 4：连接导致 fan-out，金额被重复计算

订单 `orders` 与订单明细 `order_items` 是一对多关系。直接连接后求订单金额之和，会把同一订单的 `total_amount` 重复计算：

```sql
SELECT sum(o.total_amount) AS naive_sum
FROM shop.orders o
JOIN shop.order_items oi ON oi.order_id = o.order_id;
```

```text
 naive_sum
-----------
  41413.00
```

而订单表本来的金额合计是：

```sql
SELECT sum(total_amount) AS true_sum FROM shop.orders;
```

```text
 true_sum
----------
 17695.00
```

正确做法取决于指标定义：

- 如果要订单总金额，直接从 `orders` 求，不要把明细连接进来；
- 如果要从明细重算，先按 `order_id` 聚合明细，再与订单头连接；
- 如果要按商品维度统计销售额，明确用明细行金额 `quantity * unit_price - discount`，不要混用 `orders.total_amount`。

先聚合再连接的示例：

```sql
WITH item_totals AS (
    SELECT order_id,
           sum(quantity * unit_price - discount) AS line_total
    FROM shop.order_items
    GROUP BY order_id
)
SELECT sum(o.shipping_fee - o.discount_amount + it.line_total) AS rebuilt_sum
FROM shop.orders o
LEFT JOIN item_totals it ON it.order_id = o.order_id;
```

```text
 rebuilt_sum
-------------
    17695.00
```

**排查方法**：在写聚合查询前，先明确“结果的一行代表什么业务对象”。如果一行代表订单，就不要在 `FROM` 中直接连接明细表后再对订单级字段做 `sum`。

### 错误 5：USING 遇到重复列名

```sql
SELECT o.order_no, s.name
FROM shop.orders o
JOIN shop.customers c USING (customer_id)
JOIN shop.stores s USING (store_id);
```

报错：

```text
ERROR:  common column name "store_id" appears more than once in left table
```

原因是 `orders` 和 `customers` 都有 `store_id`，左侧结果中已有两列 `store_id`，`USING (store_id)` 不知道合并哪一列。**修复**：使用 `ON s.store_id = o.store_id` 和 `ON c.customer_id = o.customer_id`，并明确列来自哪张表。

### 错误 6：NATURAL JOIN 悄悄使用多余的同名列

`books NATURAL JOIN categories` 因为 `description` 同名列返回 0 行。**修复**：绝不在业务查询中使用 `NATURAL JOIN`；显式写 `JOIN ... USING (category_id)` 或 `ON`。

### 错误 7：NOT IN 遇到 NULL

```sql
SELECT count(*)
FROM shop.categories c
WHERE c.category_id NOT IN (SELECT parent_id FROM shop.categories);
```

返回 0，而不是 11 个叶子分类。**修复**：使用 `NOT EXISTS`，或在子查询中过滤 `parent_id IS NOT NULL`。

### 错误 8：LATERAL 的 CROSS/LEFT 语义用错

```sql
-- 只返回有图书记录的分类，根分类消失
SELECT c.name, x.title
FROM shop.categories c
CROSS JOIN LATERAL (
    SELECT b.title FROM shop.books b WHERE b.category_id = c.category_id
    LIMIT 1
) x;
```

如果目标是保留所有分类，应改成 `LEFT JOIN LATERAL (...) x ON true`。另外，`LEFT JOIN LATERAL` 后忘记 `ON true` 会报语法错误。

### 错误 9：连接键类型不一致或使用函数导致索引失效

例如 `ON o.order_no = c.customer_id` 这种明显错误，PostgreSQL 可能直接报类型转换错误；更隐蔽的是 `ON date_trunc('day', o.ordered_at) = ...`、`ON lower(c.email) = ...` 等表达式索引不匹配，导致无法使用普通索引。**排查方法**：检查计划中的 `Index Cond` 是否出现，必要时为表达式建立匹配的表达式索引，或把条件改写成可索引形式。

### 错误 10：只在小表上测试性能

示例库最多 253 行，优化器可能选择顺序扫描、哈希连接；生产表有几百万行时，同样的 SQL 可能变成索引嵌套循环、小时级排序或哈希落盘。**排查方法**：用 `EXPLAIN (ANALYZE, BUFFERS)` 看实际行数、循环次数、缓冲区、哈希批次和排序内存；在近似真实数据量和统计信息下验证。

---

## 6.10 连接查询性能优化清单

1. **先定行粒度**：结果一行代表订单、订单明细、每本书还是每个门店？一对多连接会放大行数，聚合前先确认是否发生了 fan-out。
2. **避免重复计算**：订单级金额不要连接明细后再求和；可以先聚合子查询再连接。
3. **写清连接条件**：优先显式 `ON`；避免 `NATURAL JOIN`；复合键逐列写清楚。
4. **选对外连接语义**：右表过滤放 `ON`，左表过滤放 `WHERE`；找缺失行用 `NOT EXISTS` 或 `LEFT JOIN ... IS NULL`。
5. **统计数量用对函数**：`count(右表主键)` 而不是 `count(*)`；没有行时用 `coalesce(sum(...), 0)`。
6. **给外键列建索引**：PostgreSQL 不自动创建；根据“父查子”和“子查父”的方向设计索引。
7. **考虑复合索引顺序**：等值列在前，范围/排序列在后；Top-N 查询用 `(分组键, 排序键 DESC)`。
8. **减少不必要的数据量**：只选需要的列；尽早过滤；分页查询加稳定排序；不要在大表连接上 `SELECT *`。
9. **更新统计信息**：大批量导入后 `ANALYZE`；关注估算行数与实际行数的偏差；多列相关性考虑扩展统计信息。
10. **读真实执行计划**：使用 `EXPLAIN (ANALYZE, BUFFERS)`；看 `loops`、`actual rows`、`Buffers`、`Rows Removed by Filter`、`Batches`、排序方式；不要只看是否出现 `Index Scan`。
11. **用 `LATERAL`/窗口实现每组 Top-N**：配合索引和 `LIMIT`；确认没有退化为逐行全表扫描。
12. **不要在运行时随意关闭连接算法**：`enable_hashjoin`、`enable_nestloop`、`enable_mergejoin` 只适合诊断和验证；生产调优应优先改统计信息、索引和查询写法。
13. **应用层避免 N+1**：如果循环里对每个 ID 发一次查询，考虑改成一次连接、批量 `IN`/`ANY` 或 `LATERAL`，第 22 章会展开。
14. **测试数据规模要接近生产**：小表计划可能完全不同于大表；对关键查询使用真实量级或生成数据压测。

---

## 6.11 练习

### 练习 1：各门店 2026 年订单统计

查询每家门店 2026 年的订单数和已完成订单数，要求没有订单的门店也显示 0。输出门店名、订单数、已完成数。

<details>
<summary>参考答案</summary>

```sql
SELECT s.name,
       count(o.order_id) AS orders_2026,
       count(o.order_id) FILTER (WHERE o.status = '已完成') AS completed_2026
FROM shop.stores s
LEFT JOIN shop.orders o
       ON o.store_id = s.store_id
      AND o.ordered_at >= '2026-01-01'
      AND o.ordered_at < '2027-01-01'
GROUP BY s.store_id, s.name
ORDER BY s.store_id;
```

```text
    name     | orders_2026 | completed_2026
-------------+-------------+----------------
 北京朝阳店   |           9 |              6
 上海徐汇店   |          10 |              1
 广州天河店   |          10 |              7
 成都高新店   |          10 |              3
(4 rows)
```

这里把日期条件放在 `ON` 中，确保 2026 年没有订单的门店仍会保留；如果放在 `WHERE`，这些门店会被过滤掉。

</details>

### 练习 2：没有已完成订单的顾客

列出没有已完成订单的顾客（`customer_id`、`full_name`、`tier`），按 `customer_id` 排序，并统计总人数。

<details>
<summary>参考答案</summary>

```sql
SELECT c.customer_id, c.full_name, c.tier
FROM shop.customers c
WHERE NOT EXISTS (
    SELECT 1
    FROM shop.orders o
    WHERE o.customer_id = c.customer_id
      AND o.status = '已完成'
)
ORDER BY c.customer_id
LIMIT 10;
```

```text
 customer_id | full_name |  tier
-------------+-----------+--------
           3 | 王敏      | 普通
           4 | 赵磊      | 金卡
           5 | 孙妍      | 银卡
           7 | 吴婷      | 普通
          10 | 黄波      | 普通
          11 | 徐静      | 普通
          12 | 何平      | 金卡
          15 | 彭飞      | 普通
          16 | 宋佳      | 普通
          17 | 杨浩      | 普通
(10 rows)
```

总人数：

```sql
SELECT count(*) AS total
FROM shop.customers c
WHERE NOT EXISTS (
    SELECT 1 FROM shop.orders o
    WHERE o.customer_id = c.customer_id AND o.status = '已完成'
);
```

```text
 total
-------
    14
```

也可以用 `LEFT JOIN ... ON ... AND o.status = '已完成' WHERE o.order_id IS NULL` 实现同样的反连接。

</details>

### 练习 3：每家门店金额最高的一笔订单

使用 `LEFT JOIN LATERAL` 查询每家门店金额最高的订单，包括没有订单的门店。

<details>
<summary>参考答案</summary>

```sql
SELECT s.name, x.order_no, x.total_amount
FROM shop.stores s
LEFT JOIN LATERAL (
    SELECT o.order_no, o.total_amount
    FROM shop.orders o
    WHERE o.store_id = s.store_id
    ORDER BY o.total_amount DESC, o.order_id
    LIMIT 1
) x ON true
ORDER BY s.store_id;
```

```text
    name     |    order_no     | total_amount
-------------+-----------------+--------------
 北京朝阳店   | SO202601270044  |       427.00
 上海徐汇店   | SO202611110076  |       342.00
 广州天河店   | SO202510110032  |       419.00
 成都高新店   | SO202603220050  |       449.00
(4 rows)
```

如果不需要保留没有订单的门店，可以把 `LEFT JOIN` 换成 `CROSS JOIN`。

</details>

### 练习 4：列出有两位及以上创作者的图书

显示书名、创作者人数以及“姓名（角色）”列表，按 `book_id` 排序。

<details>
<summary>参考答案</summary>

```sql
SELECT b.title,
       count(ba.author_id) AS creators,
       string_agg(a.name || '（' || ba.role || '）', '、' ORDER BY ba.role, a.author_id) AS people
FROM shop.books b
JOIN shop.book_authors ba ON ba.book_id = b.book_id
JOIN shop.authors a ON a.author_id = ba.author_id
GROUP BY b.book_id, b.title
HAVING count(ba.author_id) >= 2
ORDER BY b.book_id;
```

```text
       title        | creators |                 people
--------------------+----------+-----------------------------------------
 SQL 进阶之路       |        2 | 陈默（主编）、林知远（作者）
 PostgreSQL 内核笔记 |        2 | 陈默（主编）、赵衡（作者）
 机器学习方法与实践 |        2 | 顾言（作者）、李明（审校）
 Python 数据分析手册 |        2 | 王简（作者）、苏晴（审校）
 小狐狸的四季       |        2 | 何夕（作者）、白露（绘者）
 亲子阅读指南       |        2 | 梁一苇（主编）、白露（作者）
(6 rows)
```

`string_agg` 的 `ORDER BY` 是聚合函数内部排序，和查询最外层的 `ORDER BY` 不同。

</details>

### 练习 5：解释 NOT IN 的 0 行，改成找叶子分类

解释下面的查询为什么返回 0，并改写为返回 11 个叶子分类的查询：

```sql
SELECT count(*)
FROM shop.categories c
WHERE c.category_id NOT IN (SELECT parent_id FROM shop.categories);
```

<details>
<summary>参考答案</summary>

`parent_id` 中包含根分类的 `NULL`。`x NOT IN (..., NULL)` 的结果对任何 `x` 都是 `UNKNOWN`，`WHERE` 不会保留它。因此结果不是 0 个真实叶子分类，而是整个查询被 `NULL` 消解了。

改用 `NOT EXISTS`：

```sql
SELECT count(*) AS leaves
FROM shop.categories c
WHERE NOT EXISTS (
    SELECT 1
    FROM shop.categories child
    WHERE child.parent_id = c.category_id
);
```

```text
 leaves
--------
     11
```

或者在 `NOT IN` 子查询中排除 `NULL`：

```sql
SELECT count(*) AS leaves
FROM shop.categories c
WHERE c.category_id NOT IN (
    SELECT parent_id FROM shop.categories WHERE parent_id IS NOT NULL
);
```

</details>

### 练习 6：观察 fan-out 对聚合的影响

写出两个查询：

1. 直接连接 `orders` 和 `order_items` 后求 `sum(o.total_amount)`；
2. 先按 `order_id` 聚合明细，再与订单头连接并重算总金额。

用 `EXPLAIN (ANALYZE, BUFFERS)` 观察行数差异，并解释为什么两个金额不同。

<details>
<summary>参考答案</summary>

```sql
-- 错误：订单头金额被明细行数放大
SELECT sum(o.total_amount) AS naive_sum
FROM shop.orders o
JOIN shop.order_items oi ON oi.order_id = o.order_id;

-- 正确：先聚合明细，再连接到订单头
WITH item_totals AS (
    SELECT order_id, sum(quantity * unit_price - discount) AS line_total
    FROM shop.order_items
    GROUP BY order_id
)
SELECT sum(o.shipping_fee - o.discount_amount + it.line_total) AS rebuilt_sum
FROM shop.orders o
LEFT JOIN item_totals it ON it.order_id = o.order_id;
```

结果分别为 `41413.00` 和 `17695.00`。因为 `order_items` 有 161 行而 `orders` 有 80 行，直接连接后每个订单头行会按其明细数量重复出现；`sum(o.total_amount)` 重复累加了同一笔订单的金额。`EXPLAIN ANALYZE` 中可以看到连接节点输出 161 行，而先聚合的明细只有 80 个订单分组。

</details>

---

## 6.12 本章小结

- `JOIN` 的逻辑基础是笛卡尔积加连接条件；SQL 写法描述结果，物理执行由优化器选择嵌套循环、哈希连接或归并连接。
- `INNER JOIN` 只保留匹配行；`LEFT JOIN` 保留左表全部行，右表无匹配补 `NULL`；`RIGHT JOIN` 是对称写法；`FULL JOIN` 保留两侧并集。
- 外连接中，**右表过滤条件放 `ON`，左表过滤条件放 `WHERE`**；把右表过滤放 `WHERE` 通常会把外连接变成内连接。
- `count(*)` 会数外连接补出的空壳行；统计右表数量要用 `count(右表主键)`。
- 一对多连接会放大行数，连接后对父表字段做聚合前必须检查 fan-out；必要时先聚合子查询再连接。
- `USING` 会合并同名列，但多表连接时容易因重复列名产生歧义；`NATURAL JOIN` 会匹配所有同名列，生产环境应避免。
- 自连接适合表达同一实体的两个角色（员工/经理、分类/父分类）；递归层级需要第 8 章的递归 CTE。
- `LATERAL` 让 `FROM` 中的子查询引用左侧表，适合每组 Top-N 和展开数组/JSON；`CROSS JOIN LATERAL` 会丢弃无结果行，`LEFT JOIN LATERAL ... ON true` 会保留。
- `EXISTS` / `NOT EXISTS` 分别表达半连接和反连接；`NOT IN` 遇到子查询中的 `NULL` 会返回空结果，应优先使用 `NOT EXISTS`。
- 连接性能取决于数据量、索引、统计信息和查询写法；用 `EXPLAIN (ANALYZE, BUFFERS)` 看真实行数、循环、缓冲区和内存使用，不要只凭小表上的计划做结论。

下一章将进入聚合与分组：把连接后的多行数据压缩成指标，理解 `GROUP BY`、`HAVING`、`FILTER`、`ROLLUP`、`CUBE` 和统计聚合的语义。
