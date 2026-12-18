# 第 7 章 聚合、分组与汇总

> 本章示例在 PostgreSQL 19.0 的 `pgbook` 示例库上验证。`FILTER` 子句和有序集聚合自 PostgreSQL 9.4 起支持，`GROUPING SETS`、`ROLLUP`、`CUBE` 自 PostgreSQL 9.5 起支持，并行聚合自 PostgreSQL 9.6 起支持。聚合结果会受 **NULL、排序规则、连接粒度和业务口径** 影响；本章不仅教语法，也会解释“这个数字为什么是这样”。

## 学习目标

1. 理解聚合查询的逻辑执行顺序：先连接和过滤行，再分组、过滤组，最后计算输出。
2. 熟练使用 `count`、`sum`、`avg`、`min`、`max`、`bool_and`、`bool_or`、`string_agg`、`array_agg`、`json_agg` 等聚合函数。
3. 掌握 `GROUP BY`、`HAVING`、`FILTER` 子句，能写出清晰的条件聚合与“行转列”报表。
4. 理解 `NULL` 在聚合函数中的行为，避免 `count(列)`、`sum` 空集、`avg` 分母等常见陷阱。
5. 掌握 `ROLLUP`、`CUBE`、`GROUPING SETS` 与 `GROUPING()`，能生成小计和总计。
6. 会使用 `percentile_cont`、`percentile_disc`、`mode` 等有序集聚合，以及 `stddev`、`corr`、`regr_*` 等统计聚合。
7. 能识别连接导致的行粒度膨胀（fan-out）对 `sum`、`count` 的影响，并用预聚合修正。
8. 能阅读 `HashAggregate`、`GroupAggregate` 等执行计划，建立聚合查询的性能排查思路。

---

## 7.1 从明细到汇总：聚合是什么

前面的章节主要回答“有哪些行”。聚合查询回答的是另一类问题：

- 一共有多少笔订单？
- 每家门店的订单总额是多少？
- 每种订单状态各有多少笔？
- 订单金额的中位数和 90 分位是多少？
- 哪些分类的图书平均价格超过 80 元？

聚合的本质是：**把一个行集合（group）压缩成一个标量值，或者压缩成由多个聚合结果组成的一行**。`GROUP BY` 决定如何把行分成多个集合；如果没有 `GROUP BY`，整个输入就是一个集合，聚合查询最多返回一行。

理解聚合查询，最重要的是记住它的逻辑执行顺序（物理执行计划可能不同，但语义顺序固定）：

```mermaid
flowchart LR
    A["FROM / JOIN<br/>组合出原始行"] --> B["WHERE<br/>过滤原始行"]
    B --> C["GROUP BY<br/>把行分成组"]
    C --> D["HAVING<br/>过滤组"]
    D --> E["SELECT<br/>对每组计算聚合和输出列"]
    E --> F["ORDER BY / LIMIT<br/>排序和截断"]
```

这个顺序解释了很多规则：

- `WHERE` 在分组前执行，所以不能写 `WHERE count(*) > 5`。
- `HAVING` 在分组后执行，所以可以写 `HAVING count(*) > 5`。
- `SELECT` 里定义的列别名通常在 `HAVING` 中不可见，但在 `ORDER BY` 中可见。
- 聚合之后，一行代表一个组，不再代表原表中的某一条明细。

### 7.1.1 第一个聚合报表

查询每家门店的订单数、已完成订单数、总金额、平均金额、最小金额和最大金额：

```sql
SELECT s.store_id, s.name AS store,
       count(*) AS order_count,
       count(*) FILTER (WHERE o.status = '已完成') AS completed_count,
       sum(o.total_amount) AS total_amount,
       round(avg(o.total_amount), 2) AS avg_amount,
       min(o.total_amount) AS min_amount,
       max(o.total_amount) AS max_amount
FROM shop.stores s
LEFT JOIN shop.orders o ON o.store_id = s.store_id
GROUP BY s.store_id, s.name
ORDER BY s.store_id;
```

PostgreSQL 19.0 上的结果：

```text
 store_id |   store    | order_count | completed_count | total_amount | avg_amount | min_amount | max_amount
----------+------------+-------------+-----------------+--------------+------------+------------+------------
        1 | 北京朝阳店 |          19 |              10 |      4583.00 |     241.21 |      35.00 |     427.00
        2 | 上海徐汇店 |          20 |               3 |      3521.00 |     176.05 |      49.00 |     342.00
        3 | 广州天河店 |          20 |              14 |      4490.00 |     224.50 |      52.00 |     419.00
        4 | 成都高新店 |          21 |               6 |      5101.00 |     242.90 |      79.00 |     449.00
(4 rows)
```

这里出现了 `count(*)` 和 `count(*) FILTER (...)` 两种计数方式。`FILTER` 自 PostgreSQL 9.4 起支持，它让一个聚合函数只处理满足条件的行，相当于给这个聚合加了一个“局部 WHERE”。本章 7.5 节会详细展开。

> **口径提醒：状态和完成时间是两个不同的字段。**
>
> 在 `shop.orders` 中，`completed_at` 非空的订单有 40 笔，而 `status = '已完成'` 的订单只有 33 笔。两者相差 7 笔，是因为 7 笔“已退款”订单在退款前曾经完成过，`completed_at` 保留了它们完成的历史时间。因此：
>
> - 统计“当前处于已完成状态的订单”应使用 `status = '已完成'`；
> - 统计“历史上曾经完成过的订单”可以使用 `completed_at IS NOT NULL`；
> - 两个口径都能回答有价值的问题，但绝不能混用。
>
> 真实业务中，“完成”“退款”“取消”之间的关系往往比教科书复杂。写报表前先确认业务定义，比优化 SQL 更重要。

---

## 7.2 常用聚合函数

### 7.2.1 `count` 的三种形态

`count` 是最常用也最容易用错的聚合函数：

| 写法 | 统计什么 | 是否统计 NULL | 返回类型 |
|---|---|---|---|
| `count(*)` | 输入行数 | 是，每一行都算 | `bigint` |
| `count(表达式)` | 表达式非 NULL 的行数 | 否 | `bigint` |
| `count(DISTINCT 表达式)` | 表达式去重后的非 NULL 值个数 | 否 | `bigint` |

用一个包含 NULL 的小例子验证：

```sql
SELECT count(*) AS count_star,
       count(x) AS count_x,
       count(DISTINCT x) AS count_distinct_x,
       sum(x) AS sum_x,
       avg(x) AS avg_x,
       min(x) AS min_x,
       max(x) AS max_x
FROM (VALUES (1), (2), (2), (NULL)) AS t(x);
```

结果：

| count_star | count_x | count_distinct_x | sum_x | avg_x | min_x | max_x |
|---:|---:|---:|---:|---:|---:|---:|
| 4 | 3 | 2 | 5 | 1.6666666666666667 | 1 | 2 |

可以看到：

- 输入有 4 行，所以 `count(*) = 4`；
- 只有一个 NULL，所以 `count(x) = 3`；
- 非 NULL 的值是 `1, 2, 2`，去重后是 `1, 2`，所以 `count(DISTINCT x) = 2`；
- `sum` 和 `avg` 都忽略 NULL；`avg` 的分母是 3 个非 NULL 值，而不是 4 行。

**外连接后的计数陷阱**：如果使用 `LEFT JOIN`，没有匹配的右表行会被补成 NULL。此时 `count(*)` 会把这些“补出来的行”也算进去，而 `count(右表主键)` 不会。例如：

```sql
SELECT c.name,
       count(*) AS cnt_all,
       count(b.book_id) AS cnt_books
FROM shop.categories c
LEFT JOIN shop.books b ON b.category_id = c.category_id
GROUP BY c.category_id, c.name
ORDER BY cnt_books, c.category_id
LIMIT 5;
```

在 `pgbook` 中，`文学`、`计算机`、`历史`、`商业` 四个分类没有任何图书，它们的 `cnt_all` 都是 1（外连接补出的那一行），而 `cnt_books` 是 0。若想统计“每个分类真正的图书数”，应该使用 `count(b.book_id)`；若想统计“每个分类在连接结果中有多少行”，才使用 `count(*)`。

### 7.2.2 `sum`、`avg`、`min`、`max`

这四个函数处理 NULL 的规则相同：**忽略 NULL 输入**。由此产生几个重要结论：

1. 所有输入都是 NULL，或者没有任何输入行时，`sum`、`avg`、`min`、`max` 返回 NULL，而不是 0。
2. `avg(x)` 不是 `sum(x) / count(*)`，而是 `sum(x) / count(x)`（只按非 NULL 值的个数平均）。如果 NULL 表示“未填写”，忽略 NULL 是否合理取决于业务；如果 NULL 应该按 0 参与平均，应该先用 `COALESCE` 转换。
3. 空结果集上的聚合查询仍然返回一行：`count` 返回 0，其他函数返回 NULL。

```sql
SELECT count(*) AS c,
       sum(total_amount) AS s,
       avg(total_amount) AS a,
       min(total_amount) AS min,
       max(total_amount) AS max
FROM shop.orders
WHERE false;
```

```text
 c | s | a | min | max
---+---+---+-----+-----
 0 |   |   |     |
(1 row)
```

如果报表要求“没有订单的门店显示 0.00”，应该显式处理空值：

```sql
SELECT coalesce(sum(total_amount), 0.00) AS total_amount
FROM shop.orders
WHERE false;
```

**返回类型**也很重要，尤其是做除法、取整和与应用程序交互时：

| 表达式 | 返回类型 | 说明 |
|---|---|---|
| `sum(integer)` | `bigint` | 避免累加溢出到 32 位 |
| `sum(numeric)` | `numeric` | 精确小数，适合金额 |
| `avg(integer)` | `numeric` | 不是整数除法，也不是 `double` |
| `avg(numeric)` | `numeric` | 金额平均常用 |
| `avg(double precision)` | `double precision` | 浮点精度 |
| `count(*)` | `bigint` | 大表计数不会受 32 位限制 |

> **`round` 的一个常见报错**
>
> 在 PostgreSQL 中，`round(double precision, integer)` 不存在；两参数 `round` 只接受 `numeric`：
>
> ```text
> ERROR:  function round(double precision, integer) does not exist
> DETAIL:  No function of that name accepts the given argument types.
> HINT:  You might need to add explicit type casts.
> ```
>
> 因此 `round(avg(total_amount), 2)` 可以运行，因为 `avg(numeric)` 返回 `numeric`；但 `round(corr(price, stock), 3)` 会失败，因为 `corr` 返回 `double precision`。写成 `round(corr(price, stock)::numeric, 3)` 即可。

### 7.2.3 布尔、文本和数组聚合

除了数值聚合，PostgreSQL 还提供许多处理布尔值、文本和数组的聚合：

- `bool_and(x)`：所有非 NULL 输入都为真时返回 `true`，否则返回 `false`；没有非 NULL 输入时返回 NULL。
- `bool_or(x)`：至少一个非 NULL 输入为真时返回 `true`；没有非 NULL 输入时返回 NULL。
- `string_agg(表达式, 分隔符 [ORDER BY ...])`：把非 NULL 文本拼接成一个字符串，忽略 NULL。
- `array_agg(表达式 [ORDER BY ...])`：把值收集成数组；**会保留 NULL**。
- `json_agg(表达式 [ORDER BY ...])`：把值收集成 JSON 数组；**会保留 NULL**，NULL 变成 JSON 的 `null`。

看一个空值示例：

```sql
SELECT bool_and(x), bool_or(x), count(x), array_agg(x), json_agg(x)
FROM (VALUES (NULL::boolean)) AS t(x);
```

```text
 bool_and | bool_or | count | array_agg | json_agg
----------+---------+-------+-----------+----------
          |         |     0 | {NULL}    | [null]
(1 row)
```

这说明 `array_agg` 和 `json_agg` 的“保留 NULL”与 `string_agg` 的“忽略 NULL”不同。若希望 `array_agg` 过滤 NULL，可以写 `array_agg(x) FILTER (WHERE x IS NOT NULL)`，或者先用 `WHERE x IS NOT NULL` 过滤（注意后者会影响整个查询的行集）。

`string_agg` 常用于“把多对多关系的一侧合并成一行”。例如列出有至少两位作者的图书，并按作者 ID 排序拼接作者名：

```sql
SELECT b.title,
       string_agg(a.name, '、' ORDER BY a.author_id) AS authors,
       count(*) AS author_count
FROM shop.books b
JOIN shop.book_authors ba ON ba.book_id = b.book_id
JOIN shop.authors a ON a.author_id = ba.author_id
GROUP BY b.book_id, b.title
HAVING count(*) >= 2
ORDER BY b.book_id
LIMIT 8;
```

在 `pgbook` 中返回 6 行：

```text
        title        |   authors    | author_count
---------------------+--------------+--------------
 SQL 进阶之路        | 陈默、林知远 |            2
 PostgreSQL 内核笔记 | 陈默、赵衡   |            2
 机器学习方法与实践  | 顾言、李明   |            2
 Python 数据分析手册 | 苏晴、王简   |            2
 小狐狸的四季        | 白露、何夕   |            2
 亲子阅读指南        | 梁一苇、白露 |            2
(6 rows)
```

`GROUP BY b.book_id, b.title` 中，`b.book_id` 是主键，因此 `b.title` 实际上由主键唯一决定；写成两个列是为了清晰和可移植。`string_agg` 里的 `ORDER BY a.author_id` 保证拼接顺序稳定——没有排序的聚合，其输入顺序在并行执行、索引变化时可能改变，不要依赖“碰巧的顺序”。

### 7.2.4 统计聚合

PostgreSQL 内置了常用的描述统计和回归统计函数：

| 函数 | 含义 |
|---|---|
| `stddev_samp(x)` / `stddev(x)` | 样本标准差（分母 n−1） |
| `stddev_pop(x)` | 总体标准差（分母 n） |
| `var_samp(x)` / `variance(x)` | 样本方差 |
| `var_pop(x)` | 总体方差 |
| `corr(Y, X)` | 皮尔逊相关系数，范围 [-1, 1] |
| `covar_samp(Y, X)` / `covar_pop(Y, X)` | 样本/总体协方差 |
| `regr_slope(Y, X)` | 线性回归 Y 对 X 的斜率 |
| `regr_intercept(Y, X)` | 线性回归截距 |
| `regr_count(Y, X)` | 两个参数都非 NULL 的观测数 |
| `regr_r2(Y, X)` | 决定系数 R² |

按门店统计订单金额的样本/总体标准差和方差：

```sql
SELECT s.name AS store,
       count(*) AS n,
       round(stddev_samp(o.total_amount), 2) AS sd_samp,
       round(stddev_pop(o.total_amount), 2) AS sd_pop,
       round(var_samp(o.total_amount), 2) AS var_samp,
       round(var_pop(o.total_amount), 2) AS var_pop
FROM shop.stores s
JOIN shop.orders o ON o.store_id = s.store_id
GROUP BY s.store_id, s.name
ORDER BY s.store_id;
```

```text
   store    | n  | sd_samp | sd_pop | var_samp | var_pop
------------+----+---------+--------+----------+----------
 北京朝阳店 | 19 |  115.33 | 112.25 | 13300.73 | 12600.69
 上海徐汇店 | 20 |   96.10 |  93.66 |  9234.37 |  8772.65
 广州天河店 | 20 |   99.61 |  97.08 |  9921.42 |  9425.35
 成都高新店 | 21 |  101.26 |  98.82 | 10253.59 |  9765.32
(4 rows)
```

`stddev_samp` 和 `stddev_pop` 的差别在分母：样本统计用 n−1，总体统计用 n。数据量小时差别明显（如北京 19 笔：115.33 vs 112.25）；数据量大时两者接近。选哪一种取决于你把当前数据看作“样本”还是“总体”，不是 SQL 语法问题，而是统计口径问题。

再看图书定价和库存的相关性：

```sql
SELECT count(*) AS books,
       round(corr(price, stock)::numeric, 3) AS corr_price_stock,
       round(regr_slope(price, stock)::numeric, 3) AS slope_price_per_stock,
       round(regr_intercept(price, stock)::numeric, 2) AS intercept
FROM shop.books;
```

```text
 books | corr_price_stock | slope_price_per_stock | intercept
-------+------------------+-----------------------+-----------
    32 |           -0.441 |                -0.246 |     96.90
(1 row)
```

`corr(price, stock)` 为 -0.441，表示在这 32 本图书中，价格与库存呈中等偏弱的负相关；`regr_slope(price, stock)` 为 -0.246，表示库存每增加 1 本，平均而言价格下降约 0.246 元。注意：

- 相关不等于因果；样本只有 32 本，不能据此得出业务结论。
- 输入包含 NULL 时，统计函数会忽略 NULL 对；如果有效观测太少，结果可能不可靠。
- 当所有输入相同（方差为 0）时，`corr` 返回 NULL（0 除以 0），而不是报错。
- 对于 `double precision` 结果，需要 `round` 时先转换为 `numeric`。

---

## 7.3 `GROUP BY`：按组汇总

### 7.3.1 分组的基本含义

`GROUP BY` 把输入行按照一个或多个分组表达式分成若干组；每个组在输出中变成一行。`SELECT` 列表中的非聚合列必须满足以下条件之一：

1. 出现在 `GROUP BY` 中；
2. 出现在某个聚合函数中；
3. 在 PostgreSQL 中，函数依赖于 `GROUP BY` 中某个基表的主键（功能依赖）。

按订单状态统计：

```sql
SELECT status, count(*) AS order_count, sum(total_amount) AS total_amount
FROM shop.orders
GROUP BY status
ORDER BY order_count DESC, status;
```

```text
 status | order_count | total_amount
--------+-------------+--------------
 已完成 |          33 |      8265.00
 已付款 |          13 |      1036.00
 已发货 |          13 |      3799.00
 已取消 |           7 |      2074.00
 已退款 |           7 |       882.00
 待付款 |           7 |      1639.00
(6 rows)
```

输出的每一行是一个状态组；30 多行明细被压缩成 6 行。金额是按状态汇总的，不能把某个状态的 `total_amount` 误认为一笔订单的金额。

### 7.3.2 NULL 分组和分组表达式

`GROUP BY` 把所有的 NULL 视为同一个组，而不是每个 NULL 单独成组。例如分类表中的根分类 `parent_id` 为 NULL，它们会组成一个“NULL 组”。这与 SQL 中 `=` 比较的“NULL 不等于 NULL”不同；分组是一个特殊操作。

分组表达式可以是函数或任意标量表达式：

```sql
SELECT date_trunc('month', ordered_at AT TIME ZONE 'Asia/Shanghai')::date AS month,
       count(*) AS order_count,
       sum(total_amount) AS total_amount
FROM shop.orders
WHERE ordered_at >= '2026-01-01+08' AND ordered_at < '2027-01-01+08'
GROUP BY 1
ORDER BY 1;
```

```text
    month    | order_count | total_amount
-------------+-------------+--------------
 2026-01-01  |           3 |       849.00
 2026-02-01  |           3 |       527.00
 2026-03-01  |           4 |       759.00
 2026-04-01  |           3 |       716.00
 2026-05-01  |           3 |       674.00
 2026-06-01  |           4 |       715.00
 2026-07-01  |           3 |       743.00
 2026-08-01  |           4 |      1055.00
 2026-09-01  |           3 |       499.00
 2026-10-01  |           3 |       717.00
 2026-11-01  |           4 |       881.00
 2026-12-01  |           2 |       532.00
(12 rows)
```

这里 `GROUP BY 1` 表示按 `SELECT` 列表的第 1 个表达式分组；也可以把表达式完整重复一遍：

```sql
GROUP BY date_trunc('month', ordered_at AT TIME ZONE 'Asia/Shanghai')
```

建议在复杂查询中写出完整表达式，因为修改 `SELECT` 列表时位置编号容易错位。PostgreSQL 也允许 `GROUP BY` 使用输出列别名：

```sql
SELECT store_id AS sid, count(*) AS n
FROM shop.orders
GROUP BY sid
ORDER BY n DESC
LIMIT 2;
```

```text
 sid | n
-----+----
   4 | 21
   2 | 20
(2 rows)
```

但这是 PostgreSQL 的扩展便利，不是所有数据库都支持；别名与输入列同名时还可能产生歧义。**可移植性优先时，在 `GROUP BY` 中写原始列或表达式。**

### 7.3.3 功能依赖：为什么只按主键分组也能选其他列

如果按一个表的主键分组，那么该表的其他列在每个组内只有一个确定值，PostgreSQL 允许在 `SELECT` 中直接使用它们：

```sql
SELECT s.store_id, s.name, count(*) AS orders
FROM shop.stores s
JOIN shop.orders o ON o.store_id = s.store_id
GROUP BY s.store_id
ORDER BY s.store_id;
```

```text
 store_id |    name    | orders
----------+------------+--------
        1 | 北京朝阳店 |     19
        2 | 上海徐汇店 |     20
        3 | 广州天河店 |     20
        4 | 成都高新店 |     21
(4 rows)
```

因为 `stores.store_id` 是主键，PostgreSQL 知道 `s.name` 函数依赖于它，所以不需要把 `s.name` 也写进 `GROUP BY`。这项功能依赖识别自 PostgreSQL 9.1 起支持。不过，为了可读性和跨数据库可移植性，显式写 `GROUP BY s.store_id, s.name` 也完全正确。

注意，功能依赖识别只适用于基表的主键等情况，不能指望优化器理解任意业务规则（比如“订单号前缀决定门店”）。如果查询涉及子查询、视图或复杂表达式，最稳妥的做法仍是将所有非聚合列写进 `GROUP BY`。

### 7.3.4 分组列的选择与数据粒度

`GROUP BY` 的列决定了输出的粒度。按 `status` 分组得到“每种状态一行”；按 `store_id, status` 分组得到“每家门店每种状态一行”。如果选择了错误的粒度，结果可能看起来合理，实际却重复或遗漏。写查询前先问：

- 结果中的一行代表什么实体或事件？
- 这个粒度下，哪些列是维度，哪些指标要聚合？
- 是否有多个事实表连接导致粒度变细？

这些问题的答案，往往比选哪个聚合函数更重要。

---

## 7.4 `HAVING`：过滤分组

`WHERE` 过滤行，`HAVING` 过滤组。例如，找出图书数不少于 3 且平均价格不低于 60 元的分类：

```sql
SELECT b.category_id, c.name, count(*) AS book_count, round(avg(b.price), 2) AS avg_price
FROM shop.books b
JOIN shop.categories c ON c.category_id = b.category_id
GROUP BY b.category_id, c.name
HAVING count(*) >= 3 AND round(avg(b.price), 2) >= 60
ORDER BY book_count DESC, b.category_id;
```

```text
 category_id |   name   | book_count | avg_price
-------------+----------+------------+-----------
           7 | 编程语言 |          6 |    100.50
           6 | 数据库   |          3 |     98.67
           8 | 人工智能 |          3 |    100.33
          14 | 经济     |          3 |     71.67
(4 rows)
```

`HAVING` 中可以引用没有出现在 `SELECT` 中的聚合表达式，也可以引用分组列。常见错误及报错如下。

**错误 1：在 `WHERE` 中使用聚合函数**

```sql
SELECT store_id, count(*)
FROM shop.orders
WHERE count(*) > 5
GROUP BY store_id;
```

```text
ERROR:  aggregate functions are not allowed in WHERE
LINE 1: SELECT store_id, count(*) FROM shop.orders WHERE count(*) > ...
                                                        ^
```

修复：把条件移到 `HAVING`。

**错误 2：在 `HAVING` 中引用 `SELECT` 列别名**

```sql
SELECT store_id, count(*) AS n
FROM shop.orders
GROUP BY store_id
HAVING n > 10;
```

```text
ERROR:  column "n" does not exist
LINE 1: ...nt(*) AS n FROM shop.orders GROUP BY store_id HAVING n > 10;
                                                                ^
```

原因是 `HAVING` 在逻辑上先于 `SELECT` 计算。修复：在 `HAVING` 中重复聚合表达式 `HAVING count(*) > 10`，或把查询包在子查询/CTE 中再过滤别名列。

**错误 3：`SELECT` 中出现既未分组又未聚合的列**

```sql
SELECT store_id, customer_id, count(*)
FROM shop.orders
GROUP BY store_id;
```

```text
ERROR:  column "orders.customer_id" must appear in the GROUP BY clause or be used in an aggregate function
LINE 1: SELECT store_id, customer_id, count(*) FROM shop.orders GROU...
                         ^
```

因为同一门店的一个组里可能有很多 `customer_id`，数据库无法决定显示哪一个；必须把它加入 `GROUP BY`，或者用 `count`、`min`、`max` 等聚合函数包起来。

| 对比项 | `WHERE` | `HAVING` |
|---|---|---|
| 执行阶段 | 分组之前 | 分组之后 |
| 作用对象 | 行 | 组 |
| 能否使用聚合函数 | 不能 | 能 |
| 能否使用 `SELECT` 别名 | 不能（逻辑上未生成） | 不能（逻辑上尚未生成） |
| 典型用途 | 过滤不需要的明细行 | 过滤聚合结果 |

---

## 7.5 `FILTER`：条件聚合与行转列

`FILTER (WHERE 条件)` 是聚合函数的子句，自 PostgreSQL 9.4 起支持。它让同一个查询在一次扫描中计算多个条件指标，比多次子查询或 `UNION ALL` 更清晰，也通常更高效。

例如按门店统计订单数、已完成订单数、已完成金额和完成率：

```sql
SELECT s.name AS store,
       count(*) AS order_count,
       count(*) FILTER (WHERE o.status = '已完成') AS completed_count,
       sum(o.total_amount) FILTER (WHERE o.status = '已完成') AS completed_amount,
       round(100.0 * count(*) FILTER (WHERE o.status = '已完成') / count(*), 1) AS completed_pct
FROM shop.stores s
LEFT JOIN shop.orders o ON o.store_id = s.store_id
GROUP BY s.store_id, s.name
ORDER BY s.store_id;
```

```text
   store    | order_count | completed_count | completed_amount | completed_pct
------------+-------------+-----------------+------------------+---------------
 北京朝阳店 |          19 |              10 |          2474.00 |          52.6
 上海徐汇店 |          20 |               3 |           869.00 |          15.0
 广州天河店 |          20 |              14 |          3641.00 |          70.0
 成都高新店 |          21 |               6 |          1281.00 |          28.6
(4 rows)
```

注意，完成率的分母是 `count(*)`；如果某个门店没有订单，`LEFT JOIN` 仍会产生一行，此时 `count(*) = 1`，完成率为 0%，但“订单数”应该定义为 `count(o.order_id) = 0`。是否会出现这种情况取决于数据；在更完整的报表中，建议使用 `count(o.order_id)` 作为订单数，并用 `nullif(count(o.order_id), 0)` 防止除以零。

`FILTER` 也可以和其他聚合函数、其他过滤条件组合，在一个查询中同时算出多个口径：

```sql
SELECT count(*) AS n,
       round(avg(total_amount), 2) AS avg_all,
       round(avg(total_amount) FILTER (WHERE status = '已完成'), 2) AS avg_completed,
       round(100.0 * sum(total_amount) FILTER (WHERE status = '已完成') / sum(total_amount), 1) AS pct_amount_completed
FROM shop.orders;
```

```text
 n  | avg_all | avg_completed | pct_amount_completed
----+---------+---------------+----------------------
 80 |  221.19 |        250.45 |                 46.7
(1 row)
```

这比“分别查四次再在应用层拼结果”少扫很多次表，也避免多次查询之间数据变化导致口径不一致。

`FILTER` 与 `CASE` 的逻辑等价：

```sql
-- 两种写法对“已完成”订单数等价
count(*) FILTER (WHERE status = '已完成')
count(CASE WHEN status = '已完成' THEN 1 END)
```

不过 `FILTER` 的意图更直接，而且 PostgreSQL 可以对同一次扫描中的多个 `FILTER` 聚合做更统一的处理。对于 `sum` 等聚合，注意 `CASE` 的 `ELSE 0` 会改变空集语义：`sum(CASE WHEN ... THEN amount ELSE 0 END)` 在没有匹配行时返回 0，而 `sum(amount) FILTER (WHERE ...)` 返回 NULL。二者不一定等价。

---

## 7.6 `DISTINCT`、去重计数与聚合

### 7.6.1 `count(DISTINCT ...)`

`count(DISTINCT expr)` 统计非 NULL 的唯一值数量。例如每家门店下单的不同顾客数和人均订单数：

```sql
SELECT s.name AS store,
       count(*) AS order_count,
       count(DISTINCT o.customer_id) AS customer_count,
       round(count(*)::numeric / count(DISTINCT o.customer_id), 2) AS orders_per_customer
FROM shop.stores s
JOIN shop.orders o ON o.store_id = s.store_id
GROUP BY s.store_id, s.name
ORDER BY s.store_id;
```

```text
   store    | order_count | customer_count | orders_per_customer
------------+-------------+----------------+---------------------
 北京朝阳店 |          19 |              6 |                3.17
 上海徐汇店 |          20 |              6 |                3.33
 广州天河店 |          20 |              6 |                3.33
 成都高新店 |          21 |              6 |                3.50
(4 rows)
```

两家门店可能由同一顾客下过单，因此“按门店统计的不同顾客数”和“全表不同顾客数”不是同一个指标。一个查询中也可以同时放多个不同列的 `DISTINCT` 聚合：

```sql
SELECT count(DISTINCT store_id) AS stores,
       count(DISTINCT customer_id) AS customers,
       count(*) AS orders
FROM shop.orders;
```

```text
 stores | customers | orders
--------+-----------+--------
      4 |        24 |     80
(1 row)
```

PostgreSQL 支持这种写法，但每个 `count(DISTINCT ...)` 都可能需要单独的排序或哈希去重；在大表上同时计算多个不同列的精确去重会消耗更多 CPU 和内存，必要时先做分组预聚合，或者评估业务上能否近似去重。

### 7.6.2 `DISTINCT` 与 `GROUP BY` 的关系

对于不包含聚合的查询，`SELECT DISTINCT store_id FROM shop.orders` 和 `SELECT store_id FROM shop.orders GROUP BY store_id` 在这里返回相同的 4 行。可以粗略理解为：

- `DISTINCT`：对输出行去重；
- `GROUP BY`：先分组，然后可以为每组计算聚合；`GROUP BY` 的输出列也天然是唯一的。

`DISTINCT` 执行在 `SELECT` 之后（严格逻辑顺序中位于窗口函数之后、`ORDER BY` 之前）。它不能替代分组聚合，也不能用于修正错误连接产生的重复金额——如果连接已经导致行数膨胀，`DISTINCT` 只会让结果看起来“少了重复”，但聚合值早已被重复计算。

PostgreSQL 还提供扩展语法 `DISTINCT ON`（见第 4 章），用于每组取第一条；它不是 SQL 标准语法，和这里的 `SELECT DISTINCT` 也不是同一个概念。

---

## 7.7 `ROLLUP`、`CUBE` 与 `GROUPING SETS`

普通的 `GROUP BY` 只输出各分组的结果。报表常常还需要“小计”和“总计”。PostgreSQL 自 9.5 起支持 SQL 标准的三种分组集写法：

| 语法 | 等价于 | 适合场景 |
|---|---|---|
| `GROUPING SETS ((a), (b), ())` | 显式列出要计算的组 | 任意的汇总组合 |
| `ROLLUP (a, b)` | `GROUPING SETS ((a,b), (a), ())` | 有层级关系的维度：门店→状态、年→月→日 |
| `CUBE (a, b)` | `GROUPING SETS ((a,b), (a), (b), ())` | 需要所有维度组合的交叉汇总 |

### 7.7.1 `ROLLUP`：按层级汇总

为了输出短一些，这里限定只看“已完成”和“已取消”两种状态。查询每家门店的状态小计以及全部门店总计：

```sql
SELECT coalesce(s.name, '全部门店') AS store,
       coalesce(o.status, '小计') AS status,
       grouping(s.name) AS g_store,
       grouping(o.status) AS g_status,
       count(*) AS order_count,
       sum(o.total_amount) AS total_amount
FROM shop.orders o
JOIN shop.stores s ON s.store_id = o.store_id
WHERE o.status IN ('已完成', '已取消')
GROUP BY ROLLUP (s.name, o.status)
ORDER BY s.name NULLS LAST, o.status NULLS LAST;
```

```text
   store    | status | g_store | g_status | order_count | total_amount
------------+--------+---------+----------+-------------+--------------
 上海徐汇店 | 已完成 |       0 |        0 |           3 |       869.00
 上海徐汇店 | 小计   |       0 |        1 |           3 |       869.00
 北京朝阳店 | 已取消 |       0 |        0 |           3 |       905.00
 北京朝阳店 | 已完成 |       0 |        0 |          10 |      2474.00
 北京朝阳店 | 小计   |       0 |        1 |          13 |      3379.00
 广州天河店 | 已完成 |       0 |        0 |          14 |      3641.00
 广州天河店 | 小计   |       0 |        1 |          14 |      3641.00
 成都高新店 | 已取消 |       0 |        0 |           4 |      1169.00
 成都高新店 | 已完成 |       0 |        0 |           6 |      1281.00
 成都高新店 | 小计   |       0 |        1 |          10 |      2450.00
 全部门店   | 小计   |       1 |        1 |          40 |     10339.00
(11 rows)
```

观察输出：

- 明细行 `g_store = 0, g_status = 0`，表示两个维度都参与了分组；
- 门店小计行 `g_store = 0, g_status = 1`，`status` 被聚合掉，显示为 `COALESCE` 生成的“小计”；
- 总计行 `g_store = 1, g_status = 1`，两个维度都被聚合掉；
- 由于查询加了 `WHERE status IN ('已完成', '已取消')`，总计是 40 笔、10339.00 元，而不是全表 80 笔、17695.00 元。

`GROUPING()` 返回一个整数位图，用来**区分“真正的 NULL 值”和“ROLLUP 生成的小计占位 NULL”**。不要用 `status IS NULL` 判断小计行，因为业务数据本身也可能有 NULL。位图的具体数值：每个参数对应一位，1 表示该列在当前行被聚合掉了；两个参数时 `g_store=1` 表示门店维度汇总，`g_status=1` 表示状态维度汇总。不同数据库的位顺序可能不同，跨数据库迁移时不要写死数值，使用 `GROUPING()` 表达式本身即可。

### 7.7.2 `GROUPING SETS`：显式指定分组集

如果不需要同一行的多级层次，而是需要“按门店汇总”和“按状态汇总”放在同一个结果里，可以使用 `GROUPING SETS`：

```sql
SELECT coalesce(s.name, '全部门店') AS store,
       coalesce(o.status, '全部状态') AS status,
       grouping(s.name) AS g_store,
       grouping(o.status) AS g_status,
       count(*) AS n,
       sum(o.total_amount) AS amount
FROM shop.orders o
JOIN shop.stores s ON s.store_id = o.store_id
WHERE o.status IN ('已完成', '已取消')
GROUP BY GROUPING SETS ((s.name), (o.status), ())
ORDER BY g_store, s.name, g_status, o.status;
```

```text
   store    |  status  | g_store | g_status | n  |  amount
------------+----------+---------+----------+----+----------
 上海徐汇店 | 全部状态 |       0 |        1 |  3 |   869.00
 北京朝阳店 | 全部状态 |       0 |        1 | 13 |  3379.00
 广州天河店 | 全部状态 |       0 |        1 | 14 |  3641.00
 成都高新店 | 全部状态 |       0 |        1 | 10 |  2450.00
 全部门店   | 已取消   |       1 |        0 |  7 |  2074.00
 全部门店   | 已完成   |       1 |        0 | 33 |  8265.00
 全部门店   | 全部状态 |       1 |        1 | 40 | 10339.00
(7 rows)
```

这里的 7 行 = 四种门店小计 + 两种状态小计 + 一个总计。`GROUPING SETS` 是生成自定义汇总报表最灵活的工具。

### 7.7.3 `CUBE`：所有维度组合

把上面的 `ROLLUP (s.name, o.status)` 换成 `CUBE (s.name, o.status)`，会得到：

- 每个门店每种状态的明细；
- 每个门店的小计；
- 每种状态的全局小计；
- 全部门店总计。

在同样的“已完成/已取消”过滤条件下，这个查询返回 13 行。需要特别理解：**`CUBE` 生成的是分组集，不会凭空为没有数据的组合制造行**。例如上海徐汇店没有“已取消”订单，因此结果中没有“上海徐汇店 / 已取消”这一行；报表如果需要固定显示所有组合，需要在应用层或使用维度表左连接补齐。

另外，`ROLLUP`、`CUBE`、`GROUPING SETS` 都可以和 `FILTER`、`HAVING` 一起使用，但 `HAVING` 过滤的是分组后的结果，`WHERE` 过滤的是原始行；汇总报表里要特别注意过滤条件对小计、总计的影响。

---

## 7.8 有序集聚合：中位数、分位数和众数

普通聚合函数不关心输入行的顺序；有序集聚合则通过 `WITHIN GROUP (ORDER BY ...)` 指定排序。PostgreSQL 自 9.4 起提供常用的有序集聚合：

- `percentile_cont(fraction) WITHIN GROUP (ORDER BY expr)`：连续分位数，必要时在两个相邻值之间线性插值，返回 `double precision`。
- `percentile_disc(fraction) WITHIN GROUP (ORDER BY expr)`：离散分位数，返回输入集合中实际存在的值。
- `mode() WITHIN GROUP (ORDER BY expr)`：众数，即出现次数最多的值。

按门店统计订单金额的中位数、90 分位和离散 90 分位：

```sql
SELECT s.name AS store,
       count(*) AS orders,
       round((percentile_cont(0.5) WITHIN GROUP (ORDER BY o.total_amount))::numeric, 2) AS median,
       round((percentile_cont(0.9) WITHIN GROUP (ORDER BY o.total_amount))::numeric, 2) AS p90,
       percentile_disc(0.9) WITHIN GROUP (ORDER BY o.total_amount) AS p90_disc
FROM shop.stores s
JOIN shop.orders o ON o.store_id = s.store_id
GROUP BY s.store_id, s.name
ORDER BY s.store_id;
```

```text
   store    | orders | median |  p90   | p90_disc
------------+--------+--------+--------+----------
 北京朝阳店 |     19 | 258.00 | 359.20 |   396.00
 上海徐汇店 |     20 | 153.50 | 318.60 |   317.00
 广州天河店 |     20 | 222.00 | 330.10 |   327.00
 成都高新店 |     21 | 248.00 | 346.00 |   346.00
(4 rows)
```

几个观察：

- 上海徐汇店有 20 笔订单，中位数恰好是第 10、11 个值的平均，所以是 `153.50`；这体现了 `percentile_cont` 的插值语义。
- 北京朝阳店的 90 分位连续值为 `359.20`，离散值为 `396.00`：前者是插值结果，后者是原数据中实际出现的订单金额。
- `percentile_cont` 返回 `double precision`，所以如果要对结果做精确小数取整，先 `::numeric`；这也呼应了 7.2.2 节的 `round` 报错。
- 所有有序集聚合都会忽略 NULL 输入；没有有效输入时返回 NULL。

众数示例：

```sql
SELECT mode() WITHIN GROUP (ORDER BY status) AS most_common_status,
       count(*) AS n
FROM shop.orders;
```

```text
 most_common_status | n
--------------------+----
 已完成             | 80
(1 row)
```

`mode()` 只返回一个值；如果多个值出现次数并列最多，PostgreSQL 任选其中一个，结果可能不稳定。如果需要确定性并列处理，请使用 `GROUP BY status` 加 `ORDER BY count(*) DESC, status` 自己实现。

---

## 7.9 聚合的执行计划与性能

聚合查询的物理执行方式主要有两种：

- **HashAggregate**：先扫描输入行，用哈希表维护每个分组的状态；适合分组数可控、内存足够的场景。分组数过多时会分成多个 `Batches`，超出内存的部分写入临时文件。
- **GroupAggregate**：要求输入按分组键排序（数据库可能使用索引，也可能显式 Sort），然后顺序扫描、遇到新组就输出上一组；适合输入已经有序或分组数很多的场景。

### 7.9.1 HashAggregate 示例

```sql
EXPLAIN (ANALYZE, BUFFERS, COSTS OFF, TIMING OFF)
SELECT s.name, count(*), sum(o.total_amount)
FROM shop.orders o
JOIN shop.stores s ON s.store_id = o.store_id
GROUP BY s.store_id, s.name;
```

```text
                            QUERY PLAN
-------------------------------------------------------------------
 HashAggregate (actual rows=4.00 loops=1)
   Group Key: s.name
   Batches: 1  Memory Usage: 32kB
   Buffers: shared hit=6
   ->  Hash Join (actual rows=80.00 loops=1)
         Hash Cond: (o.store_id = s.store_id)
         Buffers: shared hit=6
         ->  Seq Scan on orders o (actual rows=80.00 loops=1)
               Buffers: shared hit=5
         ->  Hash (actual rows=4.00 loops=1)
               Buckets: 1024  Batches: 1  Memory Usage: 9kB
               Buffers: shared hit=1
               ->  Seq Scan on stores s (actual rows=4.00 loops=1)
                     Buffers: shared hit=1
 Planning:
   Buffers: shared hit=13
 Planning Time: 0.045 ms
 Execution Time: 0.029 ms
(18 rows)
```

解释：

- 计划先在 `orders`、`stores` 上做 Hash Join，得到 80 行；
- 然后 HashAggregate 按 `s.name` 分组，输出 4 组；
- `Batches: 1` 表示所有分组都在内存中完成，`Memory Usage: 32kB` 很小；
- 这里的 `Group Key: s.name` 而不是 `s.store_id, s.name`，是因为 `stores.name` 有唯一约束，且 `store_id` 是主键；在这个查询里两者都是唯一标识，优化器选择了文本列作为分组键，结果等价。不要因为看到计划里少了一列就以为 SQL 写错了。

如果分组数远超内存，你会在 `EXPLAIN (ANALYZE, BUFFERS)` 中看到类似：

```text
Batches: 4  Memory Usage: 4097kB  Disk Usage: 12345kB
```

此时可以评估增大 `work_mem`、先过滤数据、按高基数列预聚合，或使用更适合的索引/查询改写。`work_mem` 是会话/实例级参数，调整前要了解并发连接的内存总量，不能盲目调大。

### 7.9.2 GroupAggregate 与索引

```sql
EXPLAIN (ANALYZE, BUFFERS, COSTS OFF, TIMING OFF)
SELECT customer_id, count(*)
FROM shop.orders
GROUP BY customer_id;
```

```text
                                        QUERY PLAN
------------------------------------------------------------------------------------------
 GroupAggregate (actual rows=24.00 loops=1)
   Group Key: customer_id
   Buffers: shared hit=2
   ->  Index Only Scan using orders_customer_id_idx on orders (actual rows=80.00 loops=1)
         Heap Fetches: 0
         Index Searches: 1
         Buffers: shared hit=2
 Planning:
   Buffers: shared hit=3
 Planning Time: 0.023 ms
 Execution Time: 0.015 ms
(11 rows)
```

这里 `orders_customer_id_idx` 已经按 `customer_id` 有序，因此查询可以直接做 Index Only Scan，再流式做 GroupAggregate，不需要额外的 Sort，也不需要哈希表。`Heap Fetches: 0` 表示所有需要的列都能从索引中取得，且页面的可见性映射允许跳过回表。

这给我们的启示是：

- 如果查询经常按某列分组且只用到该列和少量索引列，索引可能同时加速过滤、排序和分组；
- 低基数列（如 `status` 只有 6 个值）上的分组通常用 HashAggregate 更合适，索引的排序收益不明显；
- 分组查询的排序/索引选择由优化器根据统计信息决定，`EXPLAIN (ANALYZE, BUFFERS)` 比猜测可靠。

### 7.9.3 并行聚合与高基数去重

**并行聚合**自 PostgreSQL 9.6 起支持：大表上的聚合可能被拆成 `Partial HashAggregate`（并行 worker 各自预聚合）、`Gather`（汇总部分结果）和 `Finalize HashAggregate`（最终合并）等节点。是否并行取决于表大小、成本估算、并行度设置和查询本身的并行安全性；小表通常不会触发并行。

对于 `count(DISTINCT ...)`，尤其是多列不同值计数，数据库需要额外的去重结构或排序，可能比普通 `count(*)` 贵很多。实际工作中可以：

1. 先确认业务是否真的需要精确去重；
2. 把过滤条件写在 `WHERE` 中，减少进入聚合的行数；
3. 对重复的大表先做分组预聚合，再在较小结果集上聚合；
4. 对复杂报表拆成多个清晰查询，避免一个查询同时扫描大表多次；
5. 用 `EXPLAIN (ANALYZE, BUFFERS)` 查看实际行数、内存、批次和临时文件使用情况。

---

## 7.10 常见错误与陷阱

### 错误 1：把 `count(*)` 当成“右表匹配行数”

`LEFT JOIN` 中，未匹配的左表行会在右表侧补 NULL，`count(*)` 仍然计算这一行。要统计右表匹配数，使用 `count(右表主键)` 或 `count(*) FILTER (WHERE 右表主键 IS NOT NULL)`。本章 7.2.1 节的分类查询就是例子。

### 错误 2：混淆 `completed_at` 和 `status`

`shop.orders` 中 7 笔已退款订单的 `completed_at` 非空，导致：

```text
count(*) FILTER (WHERE status = '已完成') = 33
count(completed_at)                     = 40
```

一个统计“当前状态”，一个统计“历史完成事件”。做报表前必须确认业务口径，并在字段命名和注释中写清楚。

### 错误 3：在 `WHERE` 中过滤聚合

```sql
WHERE count(*) > 5  -- ERROR: aggregate functions are not allowed in WHERE
```

改为 `HAVING count(*) > 5`。如果条件本身是行级条件（例如状态、日期），应放在 `WHERE`，不要放进 `HAVING`；否则会先对全部行分组再丢弃组，既慢又可能改变结果。

### 错误 4：在 `HAVING` 中引用输出别名

`HAVING n > 10` 会报 `column "n" does not exist`；应写 `HAVING count(*) > 10`，或在子查询/CTE 中先命名再过滤。

### 错误 5：非聚合列没有分组

```sql
SELECT store_id, customer_id, count(*) FROM shop.orders GROUP BY store_id;
-- ERROR: column "orders.customer_id" must appear in the GROUP BY clause ...
```

先想清楚每行代表什么：如果每行是门店，就不能直接显示某个顾客 ID；应把顾客数作为聚合指标，或把 `customer_id` 加入分组粒度。

### 错误 6：连接导致行粒度膨胀，`sum` 被重复计算

订单表每条订单有一个 `total_amount`，订单明细表每条明细有 `quantity * unit_price`。如果直接连接后对订单金额求和，订单会按明细条数重复：

```sql
SELECT count(*) AS joined_rows,
       round(sum(o.total_amount), 2) AS inflated_total
FROM shop.orders o
JOIN shop.order_items oi ON oi.order_id = o.order_id;
```

```text
 joined_rows | inflated_total
-------------+----------------
         161 |       41413.00
(1 row)
```

正确做法一：如果只统计订单金额，不要连接明细表：

```sql
SELECT round(sum(total_amount), 2) AS correct_total
FROM shop.orders;
-- 17695.00
```

正确做法二：先按订单聚合明细，再与订单表连接：

```sql
SELECT round(sum(o.total_amount), 2) AS aggregated_total
FROM shop.orders o
JOIN (SELECT order_id, sum(quantity * unit_price) AS item_total
      FROM shop.order_items
      GROUP BY order_id) x ON x.order_id = o.order_id;
-- 17695.00
```

要牢记：**先确定事实表的粒度，再决定聚合的位置**。当查询同时需要订单金额和明细金额时，分别按订单预聚合两条链路，再按订单号连接，往往比“大宽表连接后硬聚合”更安全。

### 错误 7：空集上 `sum` 返回 NULL，进而导致报表空白

空集查询 `SELECT sum(total_amount) FROM shop.orders WHERE false` 返回 NULL。报表层需要显示 0 时，使用 `coalesce(sum(total_amount), 0)`，不要假设 `sum` 一定返回 0。同理，`avg` 为空时也是 NULL，除法前使用 `nullif(count(*), 0)` 或先判断。

### 错误 8：对 `double precision` 使用两参数 `round`

如前所述：

```text
ERROR:  function round(double precision, integer) does not exist
```

`percentile_cont`、`corr`、`regr_*`、部分浮点聚合都返回 `double precision`；需要小数位时显式 `::numeric`。

### 错误 9：用 `IS NULL` 识别 `ROLLUP` 小计行

`ROLLUP` 产生的小计行用 NULL 占位，但真实数据也可能有 NULL。应使用 `GROUPING(列)` 来判断该列是否被聚合掉；展示时用 `CASE WHEN GROUPING(col) = 1 THEN '总计' ELSE col::text END` 或 `COALESCE`，不要把 NULL 与“小计”混为一谈。

### 错误 10：用 `DISTINCT` 掩盖连接重复

`SELECT DISTINCT` 可以让输出看起来没有重复值，但它不会撤销连接造成的重复计数。例如连接订单和明细后 `sum(total_amount)` 已经是 41413.00，再加 `DISTINCT` 也不会变成 17695.00。先修复粒度或预聚合，再用 `DISTINCT` 做真正的结果去重。

---

## 7.11 聚合查询检查清单

写聚合查询时，可以按下面的顺序自检：

1. **粒度**：结果一行代表什么？维度列是否都写入了 `GROUP BY`？
2. **数据源**：是否连接了多个事实表？连接是否让行数膨胀？
3. **过滤时机**：行级条件写在 `WHERE`；组级条件写在 `HAVING`；条件指标可以用 `FILTER`。
4. **NULL 口径**：使用 `count(*)` 还是 `count(列)`？NULL 应该忽略、按 0 处理，还是单独分组？
5. **空集**：`sum`、`avg`、`min`、`max` 可能返回 NULL；需要时用 `COALESCE`。
6. **类型和精度**：金额使用 `numeric`；`double precision` 结果取整前先转 `numeric`；注意整数除法。
7. **业务定义**：状态、完成时间、退款、取消等字段的语义是否与报表口径一致？
8. **可读性**：`FILTER`、CTE、子查询和预聚合是否让逻辑更清晰，而不是把所有逻辑塞进一个巨大 `SELECT`？
9. **验证**：用小数据集、空集、有 NULL 的数据、边界值分别验证结果。
10. **性能**：用 `EXPLAIN (ANALYZE, BUFFERS)` 查看实际行数、循环次数、聚合批次、内存、临时文件与缓存命中。

---

## 7.12 练习

### 练习 1：订单状态统计

按 `status` 统计订单数和金额，按订单数降序、状态升序排序。

**参考答案**：

```sql
SELECT status, count(*) AS order_count, sum(total_amount) AS total_amount
FROM shop.orders
GROUP BY status
ORDER BY order_count DESC, status;
```

结果见 7.3.1 节（6 行，`已完成` 33 笔、8265.00 元）。

### 练习 2：门店状态矩阵

统计每家门店的已完成、已取消和已退款订单数，按 `store_id` 排序。

**参考答案**：

```sql
SELECT s.store_id, s.name,
       count(*) FILTER (WHERE o.status = '已完成') AS completed,
       count(*) FILTER (WHERE o.status = '已取消') AS cancelled,
       count(*) FILTER (WHERE o.status = '已退款') AS refunded
FROM shop.stores s
LEFT JOIN shop.orders o ON o.store_id = s.store_id
GROUP BY s.store_id, s.name
ORDER BY s.store_id;
```

```text
 store_id |    name    | completed | cancelled | refunded
----------+------------+-----------+-----------+----------
        1 | 北京朝阳店 |        10 |         3 |        0
        2 | 上海徐汇店 |         3 |         0 |        3
        3 | 广州天河店 |        14 |         0 |        0
        4 | 成都高新店 |         6 |         4 |        4
(4 rows)
```

### 练习 3：高价值分类筛选

找出图书数不少于 3 本、平均价格不低于 60 元的分类，输出分类名、图书数和平均价格（保留两位小数），按图书数降序、分类 ID 升序排列。

**参考答案**：参见 7.4 节的 `HAVING` 示例，结果有 4 行：编程语言（6 本，100.50）、数据库（3 本，98.67）、人工智能（3 本，100.33）、经济（3 本，71.67）。

### 练习 4：2026 年下半年月度销售

按月份统计 2026 年 7–12 月的订单数和金额，月份按时间升序显示为日期。

**参考答案**：

```sql
SELECT date_trunc('month', ordered_at AT TIME ZONE 'Asia/Shanghai')::date AS month,
       count(*) AS order_count,
       sum(total_amount) AS total_amount
FROM shop.orders
WHERE ordered_at >= '2026-07-01+08' AND ordered_at < '2027-01-01+08'
GROUP BY 1
ORDER BY 1;
```

```text
    month    | order_count | total_amount
-------------+-------------+--------------
 2026-07-01  |           3 |       743.00
 2026-08-01  |           4 |      1055.00
 2026-09-01  |           3 |       499.00
 2026-10-01  |           3 |       717.00
 2026-11-01  |           4 |       881.00
 2026-12-01  |           2 |       532.00
(6 rows)
```

### 练习 5：多位作者的图书

列出有至少两位作者的图书，书名、按作者 ID 排序拼接的作者名（用顿号分隔）和作者数，按 `book_id` 升序取前 8 行。

**参考答案**：参见 7.2.3 节的 `string_agg` 示例，返回 6 行。

### 练习 6：门店与状态汇总报表

只考虑“已完成”和“已取消”两种状态，使用 `GROUPING SETS` 输出：按门店的小计、按状态的小计，以及总计。输出门店、状态、`grouping` 标记、订单数和金额。

**参考答案**：参见 7.7.2 节的 `GROUPING SETS` 示例，返回 7 行：4 个门店小计、2 个状态小计和 1 个总计。若换成 `ROLLUP (s.name, o.status)`，则返回 11 行，包含每家门店下各状态明细和门店小计。

---

## 7.13 小结

本章的核心可以概括为四句话：

1. **聚合改变粒度**：`GROUP BY` 定义每行代表的组；连接后的粒度决定聚合值是否正确。
2. **NULL 是语义的一部分**：`count(*)`、`count(列)`、`sum`、`avg` 对 NULL 的处理不同；空集上 `sum` 返回 NULL；`array_agg`/`json_agg` 会保留 NULL。
3. **过滤有层次**：`WHERE` 过滤行，`HAVING` 过滤组，`FILTER` 过滤单个聚合的输入；三者解决的问题不同。
4. **报表需要明确的汇总范围**：`ROLLUP`、`CUBE`、`GROUPING SETS` 产生小计和总计，但过滤条件、NULL 分组和无数据组合都会影响结果，必须结合业务口径验证。

下一章将进入子查询和 CTE，看看如何把复杂聚合拆成可读、可复用的查询步骤，以及 `EXISTS`、`IN`、相关子查询和递归查询的适用场景。