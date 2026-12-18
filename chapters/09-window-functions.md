# 第 9 章 窗口函数

> 本章示例在 PostgreSQL 19.0 的 `pgbook` 示例库上验证。窗口函数自 PostgreSQL 8.4 起支持；聚合窗口的 `FILTER` 子句自 9.4 起支持；`GROUPS` 帧模式、`EXCLUDE` 以及带偏移量的 `RANGE` 边界自 11 起支持；窗口取值函数的 `IGNORE NULLS`（以及显式写出的 `RESPECT NULLS`）自 PostgreSQL 19 起支持。

## 学习目标

1. 理解窗口函数与 `GROUP BY` 聚合的本质差异：窗口函数保留原行，聚合把每组折叠成一行。
2. 掌握 `OVER (PARTITION BY ... ORDER BY ... frame)` 的组成，能区分分区、窗口内排序和帧边界。
3. 熟练使用 `row_number`、`rank`、`dense_rank`、`ntile`、`percent_rank`、`cume_dist` 解决排名与分组取前 N 条问题。
4. 使用 `lag`、`lead`、`first_value`、`last_value`、`nth_value` 做前后行比较和组内取值，并理解 `last_value` 的默认帧陷阱。
5. 使用聚合函数配合窗口做累计、移动平均、组内占比和条件聚合（`FILTER`）。
6. 理解 `ROWS`、`RANGE`、`GROUPS` 三种帧模式的差异，能写出正确的边界和 `EXCLUDE` 选项。
7. 了解 PostgreSQL 19 新增的 `IGNORE NULLS` 窗口取值语义，并知道旧版本的替代思路。
8. 知道窗口函数在逻辑执行顺序中的位置，避免把它写进 `WHERE`、`GROUP BY`、`HAVING` 或依赖同一层 `SELECT` 别名。
9. 能阅读 `WindowAgg` 执行计划，理解排序、分区、过滤时机和内存对窗口查询性能的影响。

---

## 9.1 从聚合到窗口：不折叠行

`GROUP BY` 聚合会改变结果的行数：每个分组输出一行。例如按分类统计图书数量：

```sql
SELECT category_id, count(*) AS books
FROM shop.books
GROUP BY category_id
ORDER BY category_id
LIMIT 5;
```

```text
 category_id | books
-------------+-------
           2 |     3
           3 |     2
           4 |     2
           6 |     3
           7 |     6
(5 rows)
```

结果中每个分类只有一行，原始的图书行不再保留。窗口函数（window function）则不同：它在**不减少行数**的前提下，为每一行计算一个基于“窗口”内其他行的值。

例如，为每本“数据库”分类的书附加该分类的图书总数：

```sql
SELECT title, price, category_id,
       count(*) OVER (PARTITION BY category_id) AS category_books
FROM shop.books
WHERE category_id = 6
ORDER BY price DESC;
```

```text
        title        | price  | category_id | category_books
---------------------+--------+-------------+----------------
 PostgreSQL 内核笔记 | 128.00 |           6 |              3
 SQL 进阶之路        |  89.00 |           6 |              3
 数据库设计实战      |  79.00 |           6 |              3
(3 rows)
```

这里仍然返回 3 行，每一行都得到了同一个 `category_books = 3`。`OVER (...)` 是窗口函数的标志；没有 `OVER` 的 `count(*)` 是普通聚合，有 `OVER` 的 `count(*)` 是窗口聚合。

窗口函数也常常用来做“行内对比”。例如同时列出每本书的价格和本分类平均价格：

```sql
SELECT title, price,
       round(avg(price) OVER (), 2) AS avg_price
FROM shop.books
WHERE category_id = 6
ORDER BY price DESC;
```

```text
        title        | price  | avg_price
---------------------+--------+-----------
 PostgreSQL 内核笔记 | 128.00 |     98.67
 SQL 进阶之路        |  89.00 |     98.67
 数据库设计实战      |  79.00 |     98.67
(3 rows)
```

`OVER ()` 没有分区和排序，表示把整个查询结果当作一个窗口，因此 `avg(price)` 是这三本书的平均价 98.67。注意：**窗口函数在 `WHERE` 之后计算**；如果 `WHERE` 先过滤到 3 行，窗口里就只有这 3 行，而不是全表 32 行。

### 9.1.1 聚合查询与窗口查询对比

| 维度 | `GROUP BY` 聚合 | 窗口函数 |
|---|---|---|
| 输出行数 | 每组一行（或经 `HAVING` 过滤后的组） | 保留输入行（除非外层再过滤/去重） |
| 分组方式 | `GROUP BY` 表达式 | `OVER (PARTITION BY ...)` |
| 组内顺序 | 由最终 `ORDER BY` 控制 | `OVER (ORDER BY ...)` 决定排名、累计和默认帧 |
| 过滤聚合结果 | `HAVING` | 把窗口查询包在子查询/CTE 中，外层再过滤 |
| 典型用途 | 汇总统计、去重分组 | 排名、Top-N、累计、前后差值、组内占比 |

### 9.1.2 逻辑处理顺序

窗口函数的求值位置介于分组过滤和最终输出之间。下面的流程是逻辑顺序示意，实际优化器可以重排物理执行步骤：

```mermaid
flowchart TD
    A["FROM / JOIN<br/>读取并连接行"] --> B["WHERE<br/>过滤输入行"]
    B --> C["GROUP BY / HAVING<br/>分组与组级过滤"]
    C --> D["窗口函数计算<br/>PARTITION BY / ORDER BY / frame"]
    D --> E["SELECT 表达式<br/>别名与 DISTINCT"]
    E --> F["ORDER BY<br/>最终排序"]
    F --> G["LIMIT / OFFSET<br/>截断结果"]
```

这个顺序解释了后续会反复出现的几个结论：

- `WHERE` 在窗口函数之前执行，所以不能写 `WHERE row_number() OVER (...) <= 2`；
- `GROUP BY`、`HAVING` 也在窗口函数之前执行，窗口函数不能出现在这两个子句中；
- 窗口函数可以在 `SELECT` 列表和 `ORDER BY` 中出现；
- `DISTINCT` 在窗口函数之后执行，因此对窗口结果去重并不等于先对输入行去重；
- `LIMIT` 通常不能避免窗口计算，窗口仍然要处理参与分区的行。

---

## 9.2 窗口的定义：分区、排序与帧

窗口函数的完整语法大致如下：

```sql
function_name(arg1, arg2, ...)
    [ FILTER (WHERE condition) ]
    OVER (
        [ PARTITION BY expression [, ...] ]
        [ ORDER BY expression [ ASC | DESC ] [ NULLS FIRST | NULLS LAST ] [, ...] ]
        [ frame_clause ]
    )
```

其中：

- **`PARTITION BY`**：把输入行划分成若干分区，窗口函数在每个分区内独立计算。省略时，整个结果集是一个分区。
- **`ORDER BY`**：指定分区内的逻辑顺序，决定排名、前后行取值以及默认帧的方向。省略时，分区内的所有行同时可见。
- **`frame_clause`**：指定窗口聚合或取值函数实际看到的行范围，例如 `ROWS BETWEEN 2 PRECEDING AND CURRENT ROW`。排名函数 `row_number`、`rank` 等不使用帧；`lag`、`lead` 也不受帧影响；聚合函数和 `first_value`、`last_value`、`nth_value` 会使用帧。

### 9.2.1 默认帧规则

如果没有显式写帧子句，PostgreSQL 的默认规则是：

| `OVER` 中的子句 | 默认帧 | 含义 |
|---|---|---|
| 有 `ORDER BY` | `RANGE BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW` | 从分区开头到当前行，并包含与当前行 `ORDER BY` 值相同的所有行（peers） |
| 无 `ORDER BY` | `RANGE BETWEEN UNBOUNDED PRECEDING AND UNBOUNDED FOLLOWING` | 整个分区 |

“包含 peers”是 `RANGE` 模式的重要特征。下面用一个小例子对比 `ROWS` 与 `RANGE`：

```sql
WITH v(id, val) AS (
    VALUES (1, 10), (2, 20), (3, 20), (4, 30), (5, 40)
)
SELECT id, val,
       sum(val) OVER (ORDER BY val ROWS BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW) AS rows_sum,
       sum(val) OVER (ORDER BY val RANGE BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW) AS range_sum,
       sum(val) OVER (ORDER BY val GROUPS BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW) AS groups_sum
FROM v
ORDER BY val, id;
```

```text
 id | val | rows_sum | range_sum | groups_sum
----+-----+----------+-----------+------------
  1 |  10 |       10 |        10 |         10
  2 |  20 |       30 |        50 |         50
  3 |  20 |       50 |        50 |         50
  4 |  30 |       80 |        80 |         80
  5 |  40 |      120 |       120 |        120
(5 rows)
```

观察 `val = 20` 的两行（id 为 2 和 3）：

- `ROWS` 按物理行累计：第 2 行只看到 id 1 和 id 2，和为 10 + 20 = 30；第 3 行看到前三行，和为 50。
- `RANGE` 按 `ORDER BY` 的值分组：对 `val = 20` 的当前行，所有 `val = 20` 的 peers 都包含在帧里，所以两行都得到 10 + 20 + 20 = 50。
- `GROUPS` 按 peer 组计数：这里每个不同 `val` 值是一组，`UNBOUNDED PRECEDING` 到当前组的结果与 `RANGE` 在本例中相同。

因此，当 `ORDER BY` 列存在重复值时，**如果希望逐行累计，应使用 `ROWS` 并加上唯一 tie-breaker（如 `ORDER BY val, id`）**；如果业务含义是“包含所有同值行”，使用 `RANGE` 默认行为更自然。不要因为 SQL 没写帧子句就默认它按物理行累计。

### 9.2.2 排序方向与 NULL 位置

`ORDER BY` 默认规则：

- `ASC`：NULL 排在最后（`NULLS LAST`）；
- `DESC`：NULL 排在最前（`NULLS FIRST`）。

这两个默认值与很多人的直觉相反，尤其是在 `ORDER BY rating DESC` 时，评分为 NULL 的图书会排在最前面。需要稳定结果时，显式写 `NULLS LAST` 或 `NULLS FIRST`，并加上唯一的 tie-breaker：

```sql
ORDER BY rating DESC NULLS LAST, book_id
```

如果省略 tie-breaker，`row_number()` 在同值行之间的编号不确定；`rank()` 的排名数字不受同值行物理顺序影响，但结果集在并列组内的显示顺序可能随计划变化。

---

## 9.3 排名函数

### 9.3.1 `row_number`、`rank`、`dense_rank`、`percent_rank`、`cume_dist`

PostgreSQL 提供以下常用排名函数：

| 函数 | 并列时的行为 | 下一个排名 | 说明 |
|---|---|---|---|
| `row_number()` | 每行编号唯一，不并列 | 连续 +1 | 必须用确定性 `ORDER BY` 决定并列行的先后 |
| `rank()` | 并列行得到相同排名 | 跳过被占用的名次 | 1, 1, 3, 3, 5 |
| `dense_rank()` | 并列行得到相同排名 | 不跳号 | 1, 1, 2, 2, 3 |
| `percent_rank()` | 与 `rank()` 并列规则一致 | — | `(rank - 1) / (分区行数 - 1)`，范围 0 到 1；单行分区返回 0 |
| `cume_dist()` | 与当前值相同或更小的行占比 | — | `(值 <= 当前值的行数) / 分区行数`，范围 (0, 1] |
| `ntile(n)` | 尽量均分成 n 个桶 | — | 余数分给编号较小的桶；桶编号从 1 开始 |

看一个包含并列分数的例子：

```sql
WITH scores(name, score) AS (
    VALUES ('A', 90), ('B', 90), ('C', 80), ('D', 80), ('E', 70)
)
SELECT name, score,
       row_number() OVER (ORDER BY score DESC, name) AS rn,
       rank() OVER (ORDER BY score DESC) AS rk,
       dense_rank() OVER (ORDER BY score DESC) AS drk,
       percent_rank() OVER (ORDER BY score DESC) AS pct,
       cume_dist() OVER (ORDER BY score DESC) AS cume
FROM scores
ORDER BY score DESC, name;
```

```text
 name | score | rn | rk | drk | pct | cume
------+-------+----+----+-----+-----+------
 A    |    90 |  1 |  1 |   1 |   0 |  0.4
 B    |    90 |  2 |  1 |   1 |   0 |  0.4
 C    |    80 |  3 |  3 |   2 | 0.5 |  0.8
 D    |    80 |  4 |  3 |   2 | 0.5 |  0.8
 E    |    70 |  5 |  5 |   3 |   1 |    1
(5 rows)
```

观察：

- A、B 同为 90 分，`rank()` 都是 1，`dense_rank()` 都是 1；C 的 `rank()` 跳到 3，而 `dense_rank()` 是 2。
- C、D 同为 80 分，`percent_rank()` = (3 - 1) / (5 - 1) = 0.5，`cume_dist()` = 4 / 5 = 0.8。
- `row_number()` 在 `ORDER BY score DESC, name` 下给出确定的 1 到 5；如果去掉 `name`，A、B 谁得到 1 是不确定的。

### 9.3.2 `ntile`：分桶

`ntile(n)` 把分区内的行尽量均匀分成 n 个桶。例如把“编程语言”分类的 6 本书按价格从高到低分成 3 个桶：

```sql
SELECT title, price, ntile(3) OVER (ORDER BY price DESC, book_id) AS bucket
FROM shop.books
WHERE category_id = 7
ORDER BY price DESC, book_id;
```

```text
        title        | price  | bucket
---------------------+--------+--------
 深入理解操作系统    | 139.00 |      1
 Rust 系统编程       | 115.00 |      1
 云原生架构          | 102.00 |      2
 Python 数据分析手册 |  92.00 |      2
 Go 语言并发编程     |  86.00 |      3
 算法思维            |  69.00 |      3
(6 rows)
```

6 行分 3 桶正好每桶 2 行。如果行数不能整除，余数会分给编号较小的桶，例如 10 行分 3 桶会得到 4、3、3 行。`ntile` 的桶内顺序由 `ORDER BY` 决定，同样要加 tie-breaker。

### 9.3.3 分组取前 N 条

窗口函数最经典的用途之一是“每组取前 N 条”。例如取分类 6、7、8、14 中每个分类价格最高的两本书：

```sql
WITH ranked AS (
    SELECT category_id, title, price,
           row_number() OVER (PARTITION BY category_id ORDER BY price DESC, book_id) AS rn
    FROM shop.books
)
SELECT category_id, title, price, rn
FROM ranked
WHERE category_id IN (6, 7, 8, 14) AND rn <= 2
ORDER BY category_id, rn;
```

```text
 category_id |        title        | price  | rn
-------------+---------------------+--------+----
           6 | PostgreSQL 内核笔记 | 128.00 |  1
           6 | SQL 进阶之路        |  89.00 |  2
           7 | 深入理解操作系统    | 139.00 |  1
           7 | Rust 系统编程       | 115.00 |  2
           8 | 机器学习方法与实践  | 118.00 |  1
           8 | 从零构建推荐系统    | 109.00 |  2
          14 | 统计学入门          |  78.00 |  1
          14 | 数字时代的消费      |  72.00 |  2
(8 rows)
```

这里 `row_number()` 为每个分类独立编号，`WHERE rn <= 2` 在外层过滤。注意：

- 不能把 `row_number() OVER (...) <= 2` 直接写进同一层的 `WHERE`，因为 `WHERE` 执行时窗口值还没算出来。
- 如果需求是“价格排名前 2（允许并列多行）”，应使用 `rank() OVER (...) <= 2`；并列时可能返回超过 2 行。
- `row_number()` 保证每个分区恰好取 N 行，但并列行的取舍依赖 `ORDER BY`；加上 `book_id` 等唯一键才能保证结果可重复。
- 第 8 章用 `LEFT JOIN LATERAL ... ORDER BY price DESC LIMIT 2` 也能完成同样任务；窗口写法只需一次排序/扫描，`LATERAL` 在每组行数少且有合适索引时可能提前停止。两种写法各有适用场景，见 9.9 节。

---

## 9.4 取值函数：`lag`、`lead`、`first_value`、`last_value`、`nth_value`

### 9.4.1 `lag` 与 `lead`：访问前后行

`lag(value [, offset [, default]])` 返回当前分区内、按窗口 `ORDER BY` 排序后，向前偏移 `offset` 行的值；`lead` 向后偏移。`offset` 默认是 1；如果偏移超出分区边界，返回 `default`，未指定时为 NULL。

例如，对客户 1 的已完成订单，计算每笔订单相对上一笔的金额变化：

```sql
SELECT order_id, ordered_at::date AS order_date, total_amount,
       lag(total_amount) OVER (ORDER BY ordered_at, order_id) AS prev_amount,
       total_amount - lag(total_amount) OVER (ORDER BY ordered_at, order_id) AS diff
FROM shop.orders
WHERE customer_id = 1 AND status = '已完成'
ORDER BY ordered_at, order_id;
```

```text
 order_id | order_date | total_amount | prev_amount |  diff
----------+------------+--------------+-------------+--------
       24 | 2025-07-31 |       146.00 |             |
       48 | 2026-03-04 |       138.00 |      146.00 |  -8.00
       72 | 2026-10-06 |        90.00 |      138.00 | -48.00
(3 rows)
```

第一行没有上一行，`prev_amount` 为 NULL，`diff` 也是 NULL；后两行分别得到 -8.00 和 -48.00。注意 `ORDER BY ordered_at, order_id` 使用了两个键：日期决定业务顺序，`order_id` 作为 tie-breaker 保证同一天多笔订单时结果确定。

`lead` 与 `lag` 对称，还可以提供默认值：

```sql
SELECT order_id, ordered_at::date AS order_date, total_amount,
       lead(total_amount, 1, 0) OVER (ORDER BY ordered_at, order_id) AS next_amount
FROM shop.orders
WHERE customer_id = 2 AND status = '已完成'
ORDER BY ordered_at, order_id;
```

```text
 order_id | order_date | total_amount | next_amount
----------+------------+--------------+-------------
        7 | 2025-02-28 |       200.00 |      338.00
       31 | 2025-10-02 |       338.00 |      258.00
       55 | 2026-05-06 |       258.00 |      174.00
       79 | 2026-12-08 |       174.00 |           0
(4 rows)
```

最后一行的 `next_amount` 是默认值 0，而不是 NULL。`lag`、`lead` 只依赖分区和 `ORDER BY`，不受窗口帧影响；不要给它们添加无意义的帧子句。

### 9.4.2 `first_value`、`last_value` 与 `nth_value`

这三个函数返回窗口帧内的第一个、最后一个、第 n 个值。它们**受帧影响**，这一点非常重要。

```sql
SELECT title, price,
       first_value(title) OVER w AS most_expensive,
       last_value(title) OVER w_full AS cheapest,
       nth_value(title, 2) OVER w_full AS second_expensive
FROM shop.books
WHERE category_id = 6
WINDOW w AS (PARTITION BY category_id ORDER BY price DESC),
       w_full AS (PARTITION BY category_id ORDER BY price DESC
                  ROWS BETWEEN UNBOUNDED PRECEDING AND UNBOUNDED FOLLOWING)
ORDER BY price DESC;
```

```text
        title        | price  |   most_expensive    |    cheapest    | second_expensive
---------------------+--------+---------------------+----------------+------------------
 PostgreSQL 内核笔记 | 128.00 | PostgreSQL 内核笔记 | 数据库设计实战 | SQL 进阶之路
 SQL 进阶之路        |  89.00 | PostgreSQL 内核笔记 | 数据库设计实战 | SQL 进阶之路
 数据库设计实战      |  79.00 | PostgreSQL 内核笔记 | 数据库设计实战 | SQL 进阶之路
(3 rows)
```

这里 `w` 使用默认帧，`w_full` 显式扩展到整个分区：

- `first_value(title) OVER w` 取帧内第一行，即最贵的书；
- `last_value(title) OVER w_full` 因为帧覆盖整个分区，取到最便宜的书；
- `nth_value(title, 2) OVER w_full` 取整个分区第 2 行；如果第 2 行不在帧内，或者分区不足 2 行，返回 NULL。

### 9.4.3 陷阱：`last_value` 的默认帧

如果直接对 `last_value` 使用 `OVER (PARTITION BY ... ORDER BY ...)` 而不写帧，默认帧是 `RANGE UNBOUNDED PRECEDING AND CURRENT ROW`，它只到当前行（以及 peers）为止，并不会看到整个分区。看下面的结果：

```sql
SELECT title, price,
       last_value(title) OVER (PARTITION BY category_id ORDER BY price DESC) AS last_default
FROM shop.books
WHERE category_id = 6
ORDER BY price DESC;
```

```text
        title        | price  |    last_default
---------------------+--------+---------------------
 PostgreSQL 内核笔记 | 128.00 | PostgreSQL 内核笔记
 SQL 进阶之路        |  89.00 | SQL 进阶之路
 数据库设计实战      |  79.00 | 数据库设计实战
(3 rows)
```

每一行的 `last_default` 都等于当前行自己，因为当前帧只到当前行。若业务需要“分区内最后一行的值”，必须显式指定：

```sql
last_value(title) OVER (
    PARTITION BY category_id
    ORDER BY price DESC
    ROWS BETWEEN UNBOUNDED PRECEDING AND UNBOUNDED FOLLOWING
)
```

或者改用 `first_value` 配合反向排序。**`last_value` 默认帧返回当前行，是窗口函数最常见的错误之一**；如果分区内 `ORDER BY` 有并列值，默认 `RANGE` 还会把 peers 包含进来，`last_value` 返回最后一个 peer 的值，而不是整个分区的最后一行，因此使用完整帧更稳妥。

### 9.4.4 PostgreSQL 19：`IGNORE NULLS` 与 `RESPECT NULLS`

PostgreSQL 19 起，窗口取值函数 `lag`、`lead`、`first_value`、`last_value`、`nth_value` 支持 `IGNORE NULLS` 修饰，用于跳过窗口帧中的 NULL 值。默认行为是 `RESPECT NULLS`（保留 NULL），也可以显式写出来。

```sql
WITH events(id, amount) AS (
    VALUES (1, 100), (2, NULL), (3, 60), (4, NULL), (5, 200)
)
SELECT id, amount,
       lag(amount) OVER (ORDER BY id) AS lag_respect,
       lag(amount) IGNORE NULLS OVER (ORDER BY id) AS lag_ignore,
       lead(amount) IGNORE NULLS OVER (ORDER BY id) AS lead_ignore,
       first_value(amount) IGNORE NULLS OVER (
           ORDER BY id ROWS BETWEEN UNBOUNDED PRECEDING AND UNBOUNDED FOLLOWING
       ) AS first_ignore
FROM events
ORDER BY id;
```

```text
 id | amount | lag_respect | lag_ignore | lead_ignore | first_ignore
----+--------+-------------+------------+-------------+--------------
  1 |    100 |             |            |          60 |          100
  2 |        |         100 |        100 |          60 |          100
  3 |     60 |             |        100 |         200 |          100
  4 |        |          60 |         60 |         200 |          100
  5 |    200 |             |         60 |             |          100
(5 rows)
```

观察差异：

- `lag_respect` 是默认的 `RESPECT NULLS`：第 3 行（amount=60）的前一行是第 2 行的 NULL，所以返回 NULL；第 5 行的前一行是第 4 行的 NULL，所以也返回 NULL。
- `lag_ignore` 跳过 NULL：第 3 行取到第 1 行的 100；第 4 行取到第 3 行的 60；第 5 行也取到第 3 行的 60。
- `lead_ignore` 向后找下一个非 NULL：第 1、2 行都看到 60；第 3、4 行都看到 200；第 5 行没有后续非 NULL，返回 NULL。
- `first_ignore` 在完整帧中找到第一个非 NULL 值 100。

版本提示：`IGNORE NULLS` / `RESPECT NULLS` 在 PostgreSQL 18 及更早版本中会报语法错误；在 PostgreSQL 19 上可用。若需要在旧版本实现类似效果，可以在子查询中过滤 NULL 后再做 `lag`，或者使用 `max(...) FILTER (...)` 等条件聚合构造分组，但这会改变行数和分区语义，需要按业务验证。

注意：`IGNORE NULLS` 是**取值函数**的修饰，不是所有窗口聚合的通用开关。聚合窗口函数仍按各自规则处理 NULL：`sum`、`avg`、`min`、`max` 忽略 NULL，`count(*)` 统计行数，`count(column)` 只统计非 NULL。需要条件统计时使用 `FILTER`（见 9.5.2 节）。

---

## 9.5 聚合函数作为窗口函数与帧

### 9.5.1 累计、移动平均与组内占比

所有普通聚合函数（`sum`、`count`、`avg`、`min`、`max` 等）都可以加上 `OVER` 作为窗口函数使用。结合 `ORDER BY` 和帧，可以实现累计与移动窗口。

#### 累计和

计算所有已完成订单按时间累计的销售额：

```sql
SELECT order_id, ordered_at::date AS order_date, total_amount,
       sum(total_amount) OVER (
           ORDER BY ordered_at, order_id
           ROWS BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW
       ) AS running_total
FROM shop.orders
WHERE status = '已完成'
ORDER BY ordered_at, order_id
LIMIT 8;
```

```text
 order_id | order_date | total_amount | running_total
----------+------------+--------------+---------------
        1 | 2025-01-05 |       245.00 |        245.00
        7 | 2025-02-28 |       200.00 |        445.00
        8 | 2025-03-09 |       327.00 |        772.00
       11 | 2025-04-05 |       317.00 |       1089.00
       12 | 2025-04-14 |       244.00 |       1333.00
       13 | 2025-04-23 |       233.00 |       1566.00
       19 | 2025-06-16 |       227.00 |       1793.00
       20 | 2025-06-25 |       396.00 |       2189.00
(8 rows)
```

这里显式写了 `ROWS` 帧，避免 `ORDER BY` 出现相同时间时 `RANGE` 默认帧把同时间订单一起算入；`order_id` 作为 tie-breaker 保证累计顺序确定。

#### 移动平均

计算客户 2 已完成订单的 3 单移动平均金额：

```sql
SELECT order_id, ordered_at::date AS order_date, total_amount,
       round(avg(total_amount) OVER (
           ORDER BY ordered_at, order_id
           ROWS BETWEEN 2 PRECEDING AND CURRENT ROW
       ), 2) AS moving_avg_3
FROM shop.orders
WHERE customer_id = 2 AND status = '已完成'
ORDER BY ordered_at, order_id;
```

```text
 order_id | order_date | total_amount | moving_avg_3
----------+------------+--------------+--------------
        7 | 2025-02-28 |       200.00 |       200.00
       31 | 2025-10-02 |       338.00 |       269.00
       55 | 2026-05-06 |       258.00 |       265.33
       79 | 2026-12-08 |       174.00 |       256.67
(4 rows)
```

`ROWS BETWEEN 2 PRECEDING AND CURRENT ROW` 表示包含当前行和前面最多两行；在前两行还没有足够历史时，窗口自然缩短。例如第 2 行的平均是 (200 + 338) / 2 = 269.00，第 3 行是 (200 + 338 + 258) / 3 = 265.33，第 4 行是 (338 + 258 + 174) / 3 = 256.67。

#### 组内占比

计算客户 1 和客户 2 每笔已完成订单占该客户已完成订单总额的比例：

```sql
SELECT customer_id, order_id, total_amount,
       sum(total_amount) OVER (PARTITION BY customer_id) AS customer_total,
       round(100 * total_amount / sum(total_amount) OVER (PARTITION BY customer_id), 2) AS pct
FROM shop.orders
WHERE status = '已完成' AND customer_id IN (1, 2)
ORDER BY customer_id, ordered_at;
```

```text
 customer_id | order_id | total_amount | customer_total |  pct
-------------+----------+--------------+----------------+-------
           1 |       24 |       146.00 |         374.00 | 39.04
           1 |       48 |       138.00 |         374.00 | 36.90
           1 |       72 |        90.00 |         374.00 | 24.06
           2 |        7 |       200.00 |         970.00 | 20.62
           2 |       31 |       338.00 |         970.00 | 34.85
           2 |       55 |       258.00 |         970.00 | 26.60
           2 |       79 |       174.00 |         970.00 | 17.94
(7 rows)
```

这里 `sum(total_amount) OVER (PARTITION BY customer_id)` 没有 `ORDER BY`，默认帧是整个分区，所以每一行都拿到该客户的总金额。实际业务中如果分母可能为 0，应使用 `nullif(..., 0)` 或先过滤，避免除零错误。

### 9.5.2 条件窗口聚合：`FILTER`

聚合函数配合 `FILTER (WHERE ...)` 可以只对满足条件的行做聚合；加上 `OVER` 后，就得到“分区内满足条件的行数/金额”等。语法顺序是 `聚合函数(...) FILTER (WHERE ...) OVER (...)`。

例如统计每个渠道的订单总数和已完成订单数：

```sql
SELECT order_id, channel, status,
       count(*) OVER (PARTITION BY channel) AS channel_orders,
       count(*) FILTER (WHERE status = '已完成') OVER (PARTITION BY channel) AS channel_completed
FROM shop.orders
WHERE channel IN ('网页', 'App')
ORDER BY channel, order_id
LIMIT 10;
```

```text
 order_id | channel | status | channel_orders | channel_completed
----------+---------+--------+----------------+-------------------
        4 | 网页    | 待付款 |             20 |                13
        8 | 网页    | 已完成 |             20 |                13
       12 | 网页    | 已完成 |             20 |                13
       16 | 网页    | 待付款 |             20 |                13
       20 | 网页    | 已完成 |             20 |                13
       24 | 网页    | 已完成 |             20 |                13
       28 | 网页    | 待付款 |             20 |                13
       32 | 网页    | 已完成 |             20 |                13
       36 | 网页    | 已完成 |             20 |                13
       40 | 网页    | 待付款 |             20 |                13
(10 rows)
```

`channel_orders` 是每个渠道的全部订单数（20），`channel_completed` 是其中状态为“已完成”的订单数（网页渠道为 13）。`FILTER` 在窗口聚合之前筛选参与聚合的行，但不会减少结果行数；它也不是把结果行过滤掉。

### 9.5.3 帧模式：`ROWS`、`RANGE`、`GROUPS`

帧子句决定窗口函数看到分区的哪一段。语法大致是：

```sql
frame_mode BETWEEN frame_start AND frame_end [ EXCLUDE ... ]
```

`frame_mode` 有三种：

| 模式 | 计数单位 | 示例 |
|---|---|---|
| `ROWS` | 物理行 | `ROWS BETWEEN 2 PRECEDING AND CURRENT ROW` |
| `RANGE` | `ORDER BY` 的值距离；无偏移量时按 peers 分组 | `RANGE BETWEEN INTERVAL '30 days' PRECEDING AND CURRENT ROW` |
| `GROUPS` | peer 组（`ORDER BY` 值相同的行算一组） | `GROUPS BETWEEN 1 PRECEDING AND CURRENT ROW` |

边界形式：

- `UNBOUNDED PRECEDING`：分区开头；
- `n PRECEDING` / `n FOLLOWING`：向前/向后 n 个单位（行数、值距离或 peer 组数）；
- `CURRENT ROW`：在 `ROWS` 模式下是当前物理行，在 `RANGE`/`GROUPS` 模式下是当前 peer 组的边界；
- `UNBOUNDED FOLLOWING`：分区末尾。

可选的 `EXCLUDE`：

| 选项 | 含义 |
|---|---|
| `EXCLUDE NO OTHERS` | 默认，不排除任何行 |
| `EXCLUDE CURRENT ROW` | 只排除当前物理行；当前行的 peers 仍保留在帧中 |
| `EXCLUDE GROUP` | 排除当前行及其所有 ordering peers（当前 peer 组） |
| `EXCLUDE TIES` | 排除当前行的 peers，但保留当前行 |

`ROWS` 与 `GROUPS` 的差异在存在 peers 时更明显：

```sql
WITH v(id, val) AS (
    VALUES (1, 10), (2, 20), (3, 20), (4, 30), (5, 40)
)
SELECT id, val,
       sum(val) OVER (ORDER BY val ROWS BETWEEN 1 PRECEDING AND CURRENT ROW) AS rows_1,
       sum(val) OVER (ORDER BY val GROUPS BETWEEN 1 PRECEDING AND CURRENT ROW) AS groups_1
FROM v
ORDER BY val, id;
```

```text
 id | val | rows_1 | groups_1
----+-----+--------+----------
  1 |  10 |     10 |       10
  2 |  20 |     30 |       50
  3 |  20 |     40 |       50
  4 |  30 |     50 |       70
  5 |  40 |     70 |       70
(5 rows)
```

解释：

- `ROWS BETWEEN 1 PRECEDING AND CURRENT ROW`：第 2 行是 10 + 20 = 30；第 3 行是 20 + 20 = 40；第 4 行是 20 + 30 = 50；第 5 行是 30 + 40 = 70。
- `GROUPS BETWEEN 1 PRECEDING AND CURRENT ROW`：第 2 行属于 `val = 20` 这一组，包含前一组 `val = 10` 和当前组的两行 20，所以是 10 + 20 + 20 = 50；第 3 行同属一个组，结果也是 50；第 4 行包含当前组 30 和前一组的两行 20，得到 70；第 5 行包含当前组 40 和前一组 30，得到 70。

`EXCLUDE` 可以排除当前行或当前 peer 组。例如计算“当前行前后各一行，但不包括自己”的和：

```sql
WITH v(id, val) AS (
    VALUES (1, 10), (2, 20), (3, 30), (4, 40)
)
SELECT id, val,
       sum(val) OVER (
           ORDER BY id
           ROWS BETWEEN 1 PRECEDING AND 1 FOLLOWING
           EXCLUDE CURRENT ROW
       ) AS neighbors
FROM v
ORDER BY id;
```

```text
 id | val | neighbors
----+-----+-----------
  1 |  10 |        20
  2 |  20 |        40
  3 |  30 |        60
  4 |  40 |        30
(4 rows)
```

第 1 行只有后继 20；第 2 行是 10 + 30 = 40；第 3 行是 20 + 40 = 60；第 4 行只有前驱 30。

### 9.5.4 `RANGE` 偏移量与时间窗口

`RANGE` 的偏移量按 `ORDER BY` 列的值计算，而不是按行数。对日期/时间戳列，可以使用 `INTERVAL`；对数值列，可以使用数值。例如统计每笔已完成订单之前 30 天内的销售额（含当前行及其同时间 peers）：

```sql
SELECT order_id, ordered_at::date AS order_date, total_amount,
       sum(total_amount) OVER (
           ORDER BY ordered_at
           RANGE BETWEEN INTERVAL '30 days' PRECEDING AND CURRENT ROW
       ) AS amount_30d
FROM shop.orders
WHERE status = '已完成'
ORDER BY ordered_at, order_id
LIMIT 5;
```

```text
 order_id | order_date | total_amount | amount_30d
----------+------------+--------------+------------
        1 | 2025-01-05 |       245.00 |     245.00
        7 | 2025-02-28 |       200.00 |     200.00
        8 | 2025-03-09 |       327.00 |     527.00
       11 | 2025-04-05 |       317.00 |     644.00
       12 | 2025-04-14 |       244.00 |     561.00
(5 rows)
```

验证几行：

- 2025-01-05 的订单是窗口内唯一一笔，245.00；
- 2025-02-28 距 2025-01-05 超过 30 天，只剩自己，200.00；
- 2025-03-09 的 30 天窗口包含 2025-02-28 的 200.00，所以是 200 + 327 = 527.00；
- 2025-04-05 的窗口包含 2025-03-09 的 327.00，得到 327 + 317 = 644.00；
- 2025-04-14 的窗口包含 2025-04-05 的 317.00（2025-03-09 已超过 30 天），得到 317 + 244 = 561.00。

`RANGE` 带偏移量有两个限制：

1. `ORDER BY` 必须恰好有一个表达式，且该表达式的类型支持与偏移量做加减（如日期、时间戳、数值）；
2. 不支持多个 `ORDER BY` 列加偏移量。例如：

   ```sql
   SELECT order_id, sum(total_amount) OVER (
       ORDER BY ordered_at, order_id RANGE BETWEEN 1 PRECEDING AND CURRENT ROW
   ) FROM shop.orders;
   ```

   ```text
   ERROR:  RANGE with offset PRECEDING/FOLLOWING requires exactly one ORDER BY column
   ```

如果 `ORDER BY` 有多列，只能使用 `UNBOUNDED PRECEDING`、`CURRENT ROW`、`UNBOUNDED FOLLOWING` 这类不带偏移量的 `RANGE` 边界，或者改用 `ROWS`/`GROUPS`。

---

## 9.6 命名窗口

当多个窗口表达式共享相同的分区和排序时，可以用 `WINDOW` 子句定义命名窗口，再在 `OVER` 中引用，减少重复并提高可读性：

```sql
SELECT title, price, rank() OVER w AS price_rank
FROM shop.books
WHERE category_id = 6
WINDOW w AS (PARTITION BY category_id ORDER BY price DESC)
ORDER BY price_rank;
```

```text
        title        | price  | price_rank
---------------------+--------+------------
 PostgreSQL 内核笔记 | 128.00 |          1
 SQL 进阶之路        |  89.00 |          2
 数据库设计实战      |  79.00 |          3
(3 rows)
```

`WINDOW` 子句可以定义多个命名窗口，用逗号分隔；9.4.2 节的查询就同时定义了 `w` 和 `w_full`：

```sql
WINDOW w AS (PARTITION BY category_id ORDER BY price DESC),
       w_full AS (PARTITION BY category_id ORDER BY price DESC
                  ROWS BETWEEN UNBOUNDED PRECEDING AND UNBOUNDED FOLLOWING)
```

使用命名窗口的注意点：

- `WINDOW` 子句位于 `FROM`/`WHERE`/`GROUP BY`/`HAVING` 之后、`ORDER BY` 之前；
- 一个查询可以混合使用匿名窗口 `OVER (...)` 和命名窗口 `OVER w`；
- 命名窗口只是语法复用，不会创建物化结果；共享相同分区/排序的窗口通常能减少重复排序，但实际是否复用由优化器决定，可用 `EXPLAIN` 检查；
- 如果两个窗口只差帧子句，最好分别命名，避免在引用时把帧语义弄混。

---

## 9.7 窗口函数在查询中的位置与限制

### 9.7.1 不能出现在 `WHERE`、`GROUP BY`、`HAVING`

窗口函数只能出现在 `SELECT` 列表和 `ORDER BY` 子句中，不能直接用于 `WHERE`、`GROUP BY`、`HAVING`。例如：

```sql
SELECT title FROM shop.books WHERE row_number() OVER (ORDER BY price DESC) <= 2;
```

```text
ERROR:  window functions are not allowed in WHERE
LINE 1: SELECT title FROM shop.books WHERE row_number() OVER (ORDER ...
                                           ^
```

正确做法是把窗口计算放到子查询或 CTE 中，再在外层过滤：

```sql
WITH ranked AS (
    SELECT title, price,
           row_number() OVER (ORDER BY price DESC, book_id) AS rn
    FROM shop.books
)
SELECT title, price
FROM ranked
WHERE rn <= 2
ORDER BY rn;
```

同理，`GROUP BY` 和 `HAVING` 中不能直接写窗口函数；如果需要对聚合后的结果排名，应先在子查询/CTE 中完成 `GROUP BY`，或者利用窗口函数在 `GROUP BY` 之后求值的特点，把窗口函数写在最外层的 `SELECT` 中。

### 9.7.2 不能引用同一层 `SELECT` 的别名

PostgreSQL 不允许在同一个 `SELECT` 列表中，用刚定义的别名作为窗口函数的输入：

```sql
SELECT price * 1.1 AS tax_price, sum(tax_price) OVER () FROM shop.books;
```

```text
ERROR:  column "tax_price" does not exist
LINE 1: SELECT price * 1.1 AS tax_price, sum(tax_price) OVER () FROM...
                                             ^
```

这是因为 `SELECT` 列表中的表达式在逻辑上同时求值，别名通常只对 `ORDER BY` 等后续阶段可见。解决办法是：

- 在子查询/CTE 中先计算 `tax_price`，外层再做窗口聚合；
- 或者在窗口表达式中重复写 `price * 1.1`（可读性较差，复杂表达式推荐子查询）。

### 9.7.3 聚合与窗口可以在同一层配合

窗口函数在 `GROUP BY` 之后计算，所以可以先做聚合，再把聚合结果作为窗口函数的输入。例如按分类统计图书数，并按图书数排名：

```sql
SELECT category_id, count(*) AS books,
       rank() OVER (ORDER BY count(*) DESC) AS rnk
FROM shop.books
GROUP BY category_id
ORDER BY rnk, category_id
LIMIT 6;
```

```text
 category_id | books | rnk
-------------+-------+-----
           7 |     6 |   1
           2 |     3 |   2
           6 |     3 |   2
           8 |     3 |   2
          14 |     3 |   2
           3 |     2 |   6
(6 rows)
```

这里先由 `GROUP BY` 得到每个分类一行，然后 `rank()` 在这些分组行上按 `count(*)` 排名。注意：

- 不能在 `GROUP BY` 或 `HAVING` 中写窗口函数；
- `HAVING` 过滤的是分组，过滤发生在窗口计算之前；如果想按窗口结果筛选，需要在子查询/CTE 外层过滤；
- 不能在聚合函数内部嵌套窗口函数，例如 `sum(row_number() OVER (...))` 是不合法的；需要分层查询。

### 9.7.4 先聚合再排名：CTE 的典型用法

下面的查询先按分类计算平均价格，再对平均价格排名：

```sql
WITH cat_avg AS (
    SELECT category_id, round(avg(price), 2) AS avg_price
    FROM shop.books
    GROUP BY category_id
)
SELECT category_id, avg_price,
       rank() OVER (ORDER BY avg_price DESC) AS avg_rank
FROM cat_avg
ORDER BY avg_rank, category_id
LIMIT 6;
```

```text
 category_id | avg_price | avg_rank
-------------+-----------+----------
           7 |    100.50 |        1
           8 |    100.33 |        2
           6 |     98.67 |        3
          10 |     83.00 |        4
          11 |     82.00 |        5
          14 |     71.67 |        6
(6 rows)
```

完整结果会返回 12 个有图书的分类；这里只展示前 6 行。这个模式在报表中非常常见：**先用 `GROUP BY` 把明细汇总到需要的粒度，再用窗口函数在汇总结果上排名、算占比或累计**。如果直接在明细行上排名，会得到完全不同的粒度。

### 9.7.5 `DISTINCT` 在窗口之后

`DISTINCT` 作用于窗口函数计算之后的结果。例如：

```sql
SELECT DISTINCT count(*) OVER (PARTITION BY category_id) AS cnt
FROM shop.books
ORDER BY cnt;
```

```text
 cnt
-----
   2
   3
   6
(3 rows)
```

结果是 2、3、6，即各分类计数值去重后的集合。`DISTINCT` 在窗口计算之后对输出行去重，不会改变窗口内部参与计算的行集合，也不等价于“先对输入去重再窗口计数”；如果希望每个分类只输出一行，应使用 `GROUP BY`，或先用子查询/`DISTINCT ON` 去重再做窗口计算。

### 9.7.6 窗口函数可以出现在 `ORDER BY`

窗口函数允许出现在 `ORDER BY` 中。例如按价格从高到低的窗口编号排序（虽然这里排序效果等同于按价格排序，但语法上说明 `ORDER BY` 支持窗口表达式）：

```sql
SELECT title, price
FROM shop.books
WHERE category_id = 6
ORDER BY row_number() OVER (ORDER BY price DESC);
```

```text
        title        | price
---------------------+--------
 PostgreSQL 内核笔记 | 128.00
 SQL 进阶之路        |  89.00
 数据库设计实战      |  79.00
(3 rows)
```

实际写查询时，更推荐在 `SELECT` 中给窗口结果起别名，再在 `ORDER BY` 中引用别名，便于阅读和调试。

---

## 9.8 综合案例与常见模式

### 9.8.1 月度销售额变化率与缺失月份

下面的查询先按有已完成订单的月份汇总销售额，再用 `lag` 计算相邻月份的变化率：

```sql
WITH monthly AS (
    SELECT to_char(date_trunc('month', ordered_at), 'YYYY-MM') AS month,
           sum(total_amount) AS revenue
    FROM shop.orders
    WHERE status = '已完成'
    GROUP BY date_trunc('month', ordered_at)
)
SELECT month, revenue,
       lag(revenue) OVER (ORDER BY month) AS prev_revenue,
       round((revenue - lag(revenue) OVER (ORDER BY month))
             / nullif(lag(revenue) OVER (ORDER BY month), 0) * 100, 2) AS mom_pct
FROM monthly
ORDER BY month
LIMIT 6;
```

```text
  month  | revenue | prev_revenue | mom_pct
---------+---------+--------------+---------
 2025-01 |  245.00 |              |
 2025-02 |  200.00 |       245.00 |  -18.37
 2025-03 |  327.00 |       200.00 |   63.50
 2025-04 |  794.00 |       327.00 |  142.81
 2025-06 |  623.00 |       794.00 |  -21.54
 2025-07 |  453.00 |       623.00 |  -27.29
(6 rows)
```

完整结果有 18 个有销售的月份（数据跨度为 2025-01 到 2026-12）。注意 `2025-05` 没有已完成订单，因此结果中缺失；此时 `2025-06` 的 `lag` 取到的是 `2025-04` 的 794.00，`mom_pct` 计算的是“相对上一个有销售的月份”的变化率，**不是严格的自然月环比**。如果业务要求严格的月度环比，应生成完整月份日历再左连接：

```sql
WITH months AS (
    SELECT generate_series(date '2025-01-01', date '2026-12-01', interval '1 month')::date AS month
), monthly AS (
    SELECT date_trunc('month', ordered_at)::date AS month,
           sum(total_amount) AS revenue
    FROM shop.orders
    WHERE status = '已完成'
    GROUP BY 1
)
SELECT m.month,
       coalesce(monthly.revenue, 0) AS revenue,
       lag(coalesce(monthly.revenue, 0)) OVER (ORDER BY m.month) AS prev_revenue,
       round(
           (coalesce(monthly.revenue, 0) - lag(coalesce(monthly.revenue, 0)) OVER (ORDER BY m.month))
           / nullif(lag(coalesce(monthly.revenue, 0)) OVER (ORDER BY m.month), 0) * 100,
           2
       ) AS pct_change
FROM months m
LEFT JOIN monthly ON monthly.month = m.month
ORDER BY m.month;
```

这个查询会返回 24 个月，缺失月份补 0；`2025-06` 的 `prev_revenue` 是 0，除以 0 被 `nullif` 转为 NULL，因此变化率显示为 NULL，而不是报错。是否把“上月销售额为 0”的变化率记为 NULL、100% 还是无穷大，属于业务定义，需要和报表使用者约定。

另外，`date_trunc` 对 `timestamptz` 的截断依赖会话时区；跨时区报表应显式使用 `AT TIME ZONE` 固定业务时区，避免同一笔订单在不同会话中落入不同月份。

### 9.8.2 取每组最新一条记录

窗口函数的另一个常见模式是“每组按时间取最新一条”，用于去重或取当前状态。下面用一个小型支付尝试表说明：

```sql
WITH attempts(attempt_id, order_id, result) AS (
    VALUES (1, 101, '失败'), (2, 101, '成功'),
           (3, 102, '失败'), (4, 102, '成功')
), ranked AS (
    SELECT order_id, result,
           row_number() OVER (
               PARTITION BY order_id
               ORDER BY attempt_id DESC
           ) AS rn
    FROM attempts
)
SELECT order_id, result
FROM ranked
WHERE rn = 1
ORDER BY order_id;
```

```text
 order_id | result
----------+--------
      101 | 成功
      102 | 成功
(2 rows)
```

这里 `ORDER BY attempt_id DESC` 让最新尝试编号最小；如果实际表用时间戳排序，应使用 `ORDER BY created_at DESC, attempt_id DESC` 保证同时间记录的确定性。PostgreSQL 也提供更简洁的 `DISTINCT ON`：

```sql
WITH attempts(attempt_id, order_id, result) AS (
    VALUES (1, 101, '失败'), (2, 101, '成功'),
           (3, 102, '失败'), (4, 102, '成功')
)
SELECT DISTINCT ON (order_id) order_id, result
FROM attempts
ORDER BY order_id, attempt_id DESC;
```

```text
 order_id | result
----------+--------
      101 | 成功
      102 | 成功
(2 rows)
```

`DISTINCT ON` 是 PostgreSQL 扩展，语义是“每个 `DISTINCT ON` 键取排序后的第一行”；`ORDER BY` 必须以 `DISTINCT ON` 表达式开头，否则会报错。窗口写法更通用，也方便扩展为“每组取前 N 条”或保留额外列。两者都需要明确的排序 tie-breaker。

### 9.8.3 窗口 Top-N 与 `LATERAL` 的选择

第 8 章用 `LEFT JOIN LATERAL ... ORDER BY ... LIMIT 2` 实现每类前两本；本章用 `row_number()` 实现同样结果。选择时可考虑：

- **窗口写法**：一次扫描/排序所有候选行，逻辑集中，适合需要同时计算多个排名、分组占比或没有合适索引的场景；
- **`LATERAL` 写法**：对外层每个分组执行一次子查询，若分组数多、每组行数少且有 `(category_id, price)` 索引，可能通过索引快速取前 N 行并提前停止；
- **`DISTINCT ON`**：适合每组恰好取一条且 PostgreSQL 专用语法可接受的情况，通常比窗口写法更短。

不要仅凭“窗口函数高级”就一律选择窗口；用 `EXPLAIN (ANALYZE, BUFFERS)` 比较实际扫描行数、排序开销和循环次数。

---

## 9.9 执行计划与性能

窗口函数通常需要按 `PARTITION BY` 和 `ORDER BY` 的要求组织数据，因此执行计划中常见 `WindowAgg` 和 `Sort`。例如：

```sql
EXPLAIN (COSTS OFF)
SELECT order_id, customer_id, total_amount,
       sum(total_amount) OVER (
           PARTITION BY customer_id
           ORDER BY ordered_at, order_id
       ) AS running
FROM shop.orders
WHERE status = '已完成';
```

```text
                                QUERY PLAN
--------------------------------------------------------------------------
 WindowAgg
   Window: w1 AS (PARTITION BY customer_id ORDER BY ordered_at, order_id)
   ->  Sort
         Sort Key: customer_id, ordered_at, order_id
         ->  Seq Scan on orders
               Filter: (status = '已完成'::text)
(6 rows)
```

在这个计划中：

1. `Seq Scan on orders` 读取并过滤出已完成订单；
2. `Sort` 按 `(customer_id, ordered_at, order_id)` 排序；
3. `WindowAgg` 在排序后的流上按分区计算累计和。

如果数据量大，排序可能成为主要开销。可以考虑：

- **让索引匹配分区和排序**：例如针对常见查询建立 `(customer_id, ordered_at, order_id)` 索引，或者针对过滤条件建立部分索引 `WHERE status = '已完成'`，使优化器可以通过索引扫描直接得到所需顺序，减少显式排序。是否生效取决于过滤选择性、表大小和统计信息，需要用 `EXPLAIN` 验证。
- **先过滤、先聚合**：`WHERE` 在窗口之前执行，尽量把能减少行数的条件放在 `WHERE`；如果只需要每个分类一行，先用 `GROUP BY` 聚合，再做窗口排名，避免在大量明细行上排名（参见 9.7.4 节）。
- **减少不必要的不同窗口定义**：每个不同的 `PARTITION BY`/`ORDER BY` 组合都可能需要额外排序。相同或可共享的窗口定义使用命名窗口统一书写，并检查计划是否复用了排序。
- **警惕 `LIMIT` 的误解**：窗口函数在 `ORDER BY`/`LIMIT` 之前求值，`LIMIT 10` 并不会自动把窗口计算限制在前 10 行；对分区进行排名通常仍要处理参与分区的行。若只要每组前几条，评估窗口、`LATERAL` 与索引的配合。
- **关注内存与临时文件**：大的分区、大的帧（尤其是 `RANGE` 大范围）可能需要较多内存；使用 `EXPLAIN (ANALYZE, BUFFERS)` 观察是否出现临时文件读写、实际行数与估算行数偏差，再调整 `work_mem`、索引或查询结构。
- **`FILTER` 不等于提前过滤行**：`FILTER` 只影响聚合输入，结果行数不变；如果目标只是过滤结果行，应放在子查询外层的 `WHERE` 中，或先在子查询中完成过滤再窗口计算。

计划会随 PostgreSQL 版本、统计信息、数据分布和成本参数变化；上面的计划是 PostgreSQL 19.0 在 `pgbook` 数据上的实测结果，用于说明节点结构，不应直接当作其他环境的最优计划。

---

## 9.10 常见错误与陷阱

### 错误 1：把窗口函数写进 `WHERE`

```sql
SELECT title FROM shop.books WHERE row_number() OVER (ORDER BY price DESC) <= 2;
-- ERROR: window functions are not allowed in WHERE
```

窗口函数在 `WHERE` 之后求值；改用 CTE/子查询，在外层用 `WHERE rn <= 2` 过滤。

### 错误 2：在同一个 `SELECT` 中引用窗口输入的别名

```sql
SELECT price * 1.1 AS tax_price, sum(tax_price) OVER () FROM shop.books;
-- ERROR: column "tax_price" does not exist
```

先在子查询/CTE 中计算 `tax_price`，外层再使用；或在窗口函数中重复表达式。

### 错误 3：忘记 `last_value` 的默认帧

`last_value(title) OVER (PARTITION BY category_id ORDER BY price DESC)` 默认帧到当前行，结果每行都是当前行自己。使用 `ROWS BETWEEN UNBOUNDED PRECEDING AND UNBOUNDED FOLLOWING` 才是整个分区的最后一个值。`first_value` 一般不受影响（默认帧从分区开头开始），但如果 `ORDER BY` 有并列且使用 `RANGE`，`first_value` 也会包含 peers；完整帧 + 明确排序更可靠。

### 错误 4：`ORDER BY` 不唯一，排名结果不稳定

```sql
row_number() OVER (PARTITION BY category_id ORDER BY price DESC)
```

如果多本书价格相同，哪一本得到 `rn = 1` 取决于物理计划，可能随数据插入顺序、并行度、索引变化。加上 `book_id` 等唯一 tie-breaker：`ORDER BY price DESC, book_id`。`lag`/`lead`/累计/移动平均同样需要确定顺序。

### 错误 5：混淆 `ROWS` 与 `RANGE` 的默认行为

`OVER (ORDER BY val)` 默认是 `RANGE UNBOUNDED PRECEDING AND CURRENT ROW`，会包含所有 `val` 相同的 peers；如果希望逐行累计，使用 `ROWS` 并添加唯一 tie-breaker。反过来，如果业务上需要“包含同值行”，不要误用 `ROWS` 把它们排除。

### 错误 6：`RANGE` 带偏移量却写了多列 `ORDER BY`

```sql
SELECT order_id, sum(total_amount) OVER (
    ORDER BY ordered_at, order_id RANGE BETWEEN 1 PRECEDING AND CURRENT ROW
) FROM shop.orders;
-- ERROR: RANGE with offset PRECEDING/FOLLOWING requires exactly one ORDER BY column
```

`RANGE` 偏移量需要单一排序键；多列排序时改用 `ROWS`/`GROUPS`，或者把时间粒度预聚合到单列。

### 错误 7：忽略 `DESC` 下 NULL 默认排在最前

PostgreSQL 默认 `ASC NULLS LAST`、`DESC NULLS FIRST`。`ORDER BY rating DESC` 会把 NULL 评分排到最前，可能让 `row_number()` 把 NULL 行排成第 1。显式写 `NULLS LAST`（或 `NULLS FIRST`），并在需要时用 `WHERE rating IS NOT NULL` 排除。

### 错误 8：想用 `WHERE`/`HAVING` 直接过滤窗口结果

`WHERE` 和 `HAVING` 都早于窗口计算；`SELECT` 中定义的 `rn`、`running_total` 不能在同一层的 `WHERE`/`HAVING` 中直接过滤。把窗口查询包在 CTE/子查询中，再在外层过滤；或者把过滤条件放在窗口计算之前的子查询中。

### 错误 9：在窗口函数里嵌套窗口函数

`sum(row_number() OVER (...)) OVER (...)` 不允许。需要两层查询：内层计算排名或窗口值，外层再做聚合/窗口。嵌套时给中间列起清晰别名，并验证每一层的粒度。

### 错误 10：`count(*)` 与 `count(column)` 混用

`count(*)` 统计行数（包括 NULL 行），`count(column)` 只统计该列非 NULL 的行；在窗口分区中同样如此。需要统计非 NULL 值用 `count(column)`，需要条件统计用 `count(*) FILTER (WHERE ...)` 或 `count(column) FILTER (WHERE ...)`，不要假设两者等价。

### 错误 11：对窗口结果做 `DISTINCT` 当作去重输入

`DISTINCT` 在窗口计算之后执行，先窗口后去重不会减少窗口计算的行数，也不会改变每个分区的计数语义。若需要去重后再统计，先把去重/过滤放在子查询/CTE 中，再做窗口。

### 错误 12：忽略缺失月份与除零

按有数据的月份用 `lag` 计算变化率，会把“上一个有数据的月份”当成“上个月”；缺失月份会扭曲环比。需要严格日历时序时，生成完整日历左连接，并用 `nullif(prev, 0)` 处理除零。`date_trunc` 对 `timestamptz` 依赖会话时区，跨时区报表要显式固定时区。

---

## 9.11 练习

### 练习 1：分类内排名

对分类 7 的图书按评分从高到低排名（NULL 排最后，用 `book_id` 作为 tie-breaker），输出 `row_number`、`rank`、`dense_rank`。

**参考答案**：

```sql
SELECT title, rating,
       row_number() OVER (ORDER BY rating DESC NULLS LAST, book_id) AS rn,
       rank() OVER (ORDER BY rating DESC NULLS LAST) AS rk,
       dense_rank() OVER (ORDER BY rating DESC NULLS LAST) AS drk
FROM shop.books
WHERE category_id = 7
ORDER BY rating DESC NULLS LAST, book_id;
```

分类 7 的 6 本书评分为 4.8、4.7、4.6、4.6、4.5、4.3；`rank()` 结果为 1、2、3、3、5、6，`dense_rank()` 为 1、2、3、3、4、5，`row_number()` 为 1 到 6。

### 练习 2：每个分类价格最高的两本书

使用窗口函数，对分类 6、7、8、14 各取价格最高的两本书。

**参考答案**：

```sql
WITH ranked AS (
    SELECT category_id, title, price,
           row_number() OVER (PARTITION BY category_id ORDER BY price DESC, book_id) AS rn
    FROM shop.books
)
SELECT category_id, title, price
FROM ranked
WHERE category_id IN (6, 7, 8, 14) AND rn <= 2
ORDER BY category_id, rn;
```

结果与 9.3.3 节相同，共 8 行。

### 练习 3：每个客户的累计已完成订单金额

对客户 1 和客户 2 的已完成订单，按时间顺序计算每个客户自己的累计金额。

**参考答案**：

```sql
SELECT order_id, customer_id, ordered_at::date AS order_date, total_amount,
       sum(total_amount) OVER (
           PARTITION BY customer_id
           ORDER BY ordered_at, order_id
           ROWS BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW
       ) AS cust_running
FROM shop.orders
WHERE status = '已完成' AND customer_id IN (1, 2)
ORDER BY customer_id, ordered_at;
```

客户 1 的累计金额依次为 146.00、284.00、374.00；客户 2 依次为 200.00、538.00、796.00、970.00。

### 练习 4：前后订单对比

对客户 2 的已完成订单，计算每笔订单的上一笔金额、下一笔金额（下一笔不存在时用 0）以及相对上一笔的变化。

**参考答案**：

```sql
SELECT order_id, ordered_at::date AS order_date, total_amount,
       lag(total_amount) OVER (ORDER BY ordered_at, order_id) AS prev_amount,
       lead(total_amount, 1, 0) OVER (ORDER BY ordered_at, order_id) AS next_amount,
       total_amount - lag(total_amount) OVER (ORDER BY ordered_at, order_id) AS diff
FROM shop.orders
WHERE customer_id = 2 AND status = '已完成'
ORDER BY ordered_at, order_id;
```

订单顺序为 7、31、55、79：下一笔金额依次为 338.00、258.00、174.00、0；`diff` 依次为 NULL、138.00、-80.00、-84.00。

### 练习 5：月度销售额变化率与缺失月份

按有已完成订单的月份计算销售额和相邻月份变化率，并解释为什么结果中没有 2025-05；如果要严格按自然月计算，应如何改写？

**参考答案**：

```sql
WITH monthly AS (
    SELECT to_char(date_trunc('month', ordered_at), 'YYYY-MM') AS month,
           sum(total_amount) AS revenue
    FROM shop.orders
    WHERE status = '已完成'
    GROUP BY date_trunc('month', ordered_at)
)
SELECT month, revenue,
       lag(revenue) OVER (ORDER BY month) AS prev_revenue,
       round((revenue - lag(revenue) OVER (ORDER BY month))
             / nullif(lag(revenue) OVER (ORDER BY month), 0) * 100, 2) AS mom_pct
FROM monthly
ORDER BY month;
```

结果共 18 行；2025-05 没有已完成订单，所以不会出现在 `monthly` 中，2025-06 的 `lag` 取到 2025-04。严格自然月版本见 9.8.1 节：用 `generate_series` 生成完整月份日历，左连接 `monthly`，缺失月份用 `coalesce(..., 0)` 补 0，再用 `lag` 计算；当上月为 0 时用 `nullif` 避免除零。

### 练习 6：修复 `last_value`

查询分类 6 的图书，返回每行的价格、最贵书名和最便宜书名；要求所有行都显示完整分区的最贵和最便宜书名。

**参考答案**：

```sql
SELECT title, price,
       first_value(title) OVER (
           PARTITION BY category_id ORDER BY price DESC
           ROWS BETWEEN UNBOUNDED PRECEDING AND UNBOUNDED FOLLOWING
       ) AS most_expensive,
       last_value(title) OVER (
           PARTITION BY category_id ORDER BY price DESC
           ROWS BETWEEN UNBOUNDED PRECEDING AND UNBOUNDED FOLLOWING
       ) AS cheapest
FROM shop.books
WHERE category_id = 6
ORDER BY price DESC;
```

最贵的是“PostgreSQL 内核笔记”，最便宜的是“数据库设计实战”。`first_value` 在这里即使不加完整帧也能得到最贵书名，但显式完整帧让语义不依赖默认规则。

### 练习 7：PostgreSQL 19 的 `IGNORE NULLS`

给定事件金额序列 `(1, 100), (2, NULL), (3, 60), (4, NULL), (5, 200)`，分别计算保留 NULL 的上一行金额和忽略 NULL 的上一行非空金额。

**参考答案**：

```sql
WITH events(id, amount) AS (
    VALUES (1, 100), (2, NULL), (3, 60), (4, NULL), (5, 200)
)
SELECT id, amount,
       lag(amount) OVER (ORDER BY id) AS lag_respect,
       lag(amount) IGNORE NULLS OVER (ORDER BY id) AS lag_ignore
FROM events
ORDER BY id;
```

`lag_respect` 在第 1、3、5 行为 NULL，第 2 行为 100，第 4 行为 60；`lag_ignore` 第 1 行为 NULL，第 2、3 行为 100，第 4、5 行为 60。该语法自 PostgreSQL 19 起支持；在旧版本中需要先过滤 NULL 或使用条件聚合构造替代。

---

## 9.12 小结

本章要点：

1. **窗口函数保留行**：普通聚合把每组折叠成一行，窗口函数为每行附加分区内计算值；`OVER ()` 表示整个结果集为一个窗口。
2. **窗口三要素**：`PARTITION BY` 分区、`ORDER BY` 决定排名/前后顺序、帧决定聚合和取值函数实际看到的行范围；排名函数与 `lag`/`lead` 不受帧影响。
3. **排名函数各有语义**：`row_number` 唯一连续编号，`rank` 并列跳号，`dense_rank` 并列不跳号；`percent_rank`、`cume_dist` 表示相对位置，`ntile` 分桶。Top-N 用 `row_number` 且外层过滤；允许并列时考虑 `rank`。
4. **`lag`/`lead` 与取值函数**：`lag`/`lead` 做前后行比较并支持默认值；`first_value`/`last_value`/`nth_value` 受帧影响，`last_value` 默认帧到当前行，必须用完整帧才能取分区末尾；PostgreSQL 19 起支持 `IGNORE NULLS` 跳过 NULL。
5. **聚合窗口与帧**：`sum`、`avg`、`count` 等配合 `OVER` 做累计、移动平均、组内占比；`ROWS` 按物理行，`RANGE` 按值距离或 peers，`GROUPS` 按 peer 组；`EXCLUDE` 可排除当前行/组；`FILTER` 做条件聚合但不减少行数。
6. **执行位置**：窗口函数在 `WHERE`、`GROUP BY`、`HAVING` 之后，`DISTINCT`、`ORDER BY`、`LIMIT` 之前；只能直接出现在 `SELECT` 和 `ORDER BY`，过滤窗口结果需子查询/CTE，不能引用同一层 `SELECT` 别名，也不能嵌套窗口函数。
7. **性能与正确性**：`ORDER BY` 要确定（tie-breaker），注意 `DESC` 的 NULL 默认顺序、`RANGE`/`ROWS` 的 peers 差异、缺失月份与除零；通过 `EXPLAIN (ANALYZE, BUFFERS)` 观察 `WindowAgg`、排序和内存，再决定索引、预聚合、`LATERAL` 或 `DISTINCT ON`。

下一章将进入数据修改：`INSERT`、`UPDATE`、`DELETE`、`MERGE` 与 `RETURNING`，以及 PostgreSQL 19 中与数据修改相关的新语法和并发注意事项。