# 第 14 章 高级查询模式

前几章我们围绕单表查询、多表连接、聚合、窗口函数、DML、事务和索引展开。到了这一章，重点不再是“某个 SQL 关键字怎么用”，而是**如何把真实业务问题拆解成正确的查询结构**：行列转换、分组 Top-N、去重、留存、漏斗、时间序列补齐。这些模式在报表、增长分析、风控、运营后台中反复出现，也是面试和实际工作中区分“会写 SQL”和“能解决数据问题”的关键。

本章基于 PostgreSQL 19 编写，所有 SQL 都在 PostgreSQL 19.0 实例上实际执行过；涉及旧版本不可用的特性会明确标注版本。示例数据全部放在 `shop` schema 下，章节末尾提供清理脚本。

> 阅读建议：先运行 14.0 节建立示例表，再按小节顺序练习。高级查询往往有多种写法，本章会对比它们的语义、结果和性能差异，而不是只给一个“能跑”的答案。

## 14.0 本章示例数据

本章使用一组电商场景数据：用户、区域销售、订单、漏斗事件、用户活跃、日指标和重复事件。执行下面的脚本创建示例表：

```sql
DROP TABLE IF EXISTS shop.adv_users, shop.adv_sales, shop.adv_orders,
    shop.adv_funnel, shop.adv_activity, shop.adv_metrics, shop.adv_dedup CASCADE;

CREATE TABLE shop.adv_users (
    user_id integer PRIMARY KEY,
    full_name text NOT NULL,
    signup_date date NOT NULL,
    channel text NOT NULL
);

INSERT INTO shop.adv_users VALUES
(1, '张三', '2025-01-05', 'organic'),
(2, '李四', '2025-01-12', 'paid'),
(3, '王五', '2025-01-20', 'organic'),
(4, '赵六', '2025-02-03', 'referral'),
(5, '钱七', '2025-02-14', 'paid'),
(6, '孙八', '2025-02-25', 'organic'),
(7, '周九', '2025-03-05', 'referral'),
(8, '吴十', '2025-03-18', 'paid'),
(9, '郑一', '2025-04-02', 'organic'),
(10, '王二', '2025-04-20', 'referral'),
(11, '冯三', '2025-05-08', 'paid'),
(12, '陈四', '2025-05-25', 'organic');

CREATE TABLE shop.adv_sales (
    region text NOT NULL,
    product text NOT NULL,
    quarter text NOT NULL,
    amount numeric(12,2) NOT NULL,
    PRIMARY KEY (region, product, quarter)
);

INSERT INTO shop.adv_sales VALUES
('华东','A','Q1',1200),('华东','B','Q1',800),('华东','C','Q1',600),
('华东','A','Q2',1500),('华东','B','Q2',900),('华东','C','Q2',700),
('华东','A','Q3',1300),('华东','B','Q3',950),('华东','C','Q3',720),
('华北','A','Q1',900),('华北','B','Q1',700),('华北','C','Q1',500),
('华北','A','Q2',1100),('华北','B','Q2',800),('华北','C','Q2',600),
('华南','A','Q1',700),('华南','B','Q1',600),('华南','C','Q1',400),
('华南','A','Q2',800),('华南','B','Q2',650),('华南','C','Q2',450);

CREATE TABLE shop.adv_orders (
    order_id integer PRIMARY KEY,
    user_id integer REFERENCES shop.adv_users(user_id),
    category text NOT NULL,
    amount numeric(12,2) NOT NULL,
    ordered_at timestamptz NOT NULL
);

INSERT INTO shop.adv_orders
SELECT g,
       CASE WHEN g = 61 THEN NULL ELSE (g % 12) + 1 END,
       (ARRAY['电子产品','图书','家居','服饰'])[((g - 1) % 4) + 1],
       round((100 + ((g * 37) % 900) + (g % 5) * 0.5)::numeric, 2),
       timestamptz '2025-01-01 09:00:00+08' + (g - 1) * interval '3 days'
FROM generate_series(1, 60) AS g
UNION ALL
SELECT 61, NULL, '图书', 88.00, timestamptz '2025-06-20 10:00:00+08';

CREATE TABLE shop.adv_funnel (
    user_id integer NOT NULL,
    step smallint NOT NULL CHECK (step BETWEEN 1 AND 5),
    step_time timestamptz NOT NULL,
    PRIMARY KEY (user_id, step)
);

INSERT INTO shop.adv_funnel
SELECT u.user_id,
       s.step,
       timestamptz '2025-06-01 10:00:00+08'
         + (u.user_id - 1) * interval '1 hour'
         + (s.step - 1) * interval '10 minutes'
FROM generate_series(1, 10) AS u(user_id)
CROSS JOIN LATERAL generate_series(1, 5) AS s(step)
WHERE (u.user_id, s.step) IN (
    (1,1),(1,2),(1,3),(1,4),(1,5),
    (2,1),(2,2),(2,3),(2,4),(2,5),
    (3,1),(3,2),(3,3),(3,4),
    (4,1),(4,2),(4,3),(4,4),(4,5),
    (5,1),(5,2),(5,3),
    (6,1),(6,2),(6,3),(6,4),(6,5),
    (7,1),(7,2),
    (8,1),(8,2),(8,3),(8,4),
    (9,1),
    (10,1),(10,2),(10,3),(10,4),(10,5)
);

CREATE TABLE shop.adv_activity (
    user_id integer NOT NULL REFERENCES shop.adv_users(user_id),
    activity_date date NOT NULL,
    PRIMARY KEY (user_id, activity_date)
);

INSERT INTO shop.adv_activity VALUES
(1,'2025-01-05'),(1,'2025-02-10'),(1,'2025-03-15'),
(2,'2025-01-12'),(2,'2025-02-14'),(2,'2025-04-02'),
(3,'2025-01-20'),(3,'2025-03-05'),
(4,'2025-02-03'),(4,'2025-03-10'),(4,'2025-04-08'),
(5,'2025-02-14'),(5,'2025-04-15'),
(6,'2025-02-25'),(6,'2025-03-20'),
(7,'2025-03-05'),(7,'2025-04-06'),
(8,'2025-03-18'),
(9,'2025-04-02'),
(10,'2025-04-20'),(10,'2025-05-12'),
(11,'2025-05-08'),(11,'2025-06-10'),
(12,'2025-05-25');

CREATE TABLE shop.adv_metrics (
    metric_date date PRIMARY KEY,
    value numeric(12,2)
);

INSERT INTO shop.adv_metrics VALUES
('2025-06-01',100),('2025-06-02',120),('2025-06-03',110),
('2025-06-06',130),('2025-06-07',NULL),('2025-06-08',140),
('2025-06-09',150),('2025-06-11',160),('2025-06-12',NULL),
('2025-06-13',170),('2025-06-14',180),('2025-06-15',190);

CREATE TABLE shop.adv_dedup (
    id integer PRIMARY KEY,
    user_id integer NOT NULL,
    event_type text NOT NULL,
    payload text NOT NULL,
    created_at timestamptz NOT NULL
);

INSERT INTO shop.adv_dedup VALUES
(1, 1, 'click', 'a', '2025-06-01 10:00+08'),
(2, 1, 'click', 'a', '2025-06-01 10:05+08'),
(3, 1, 'view', 'b', '2025-06-01 10:02+08'),
(4, 2, 'click', 'c', '2025-06-01 11:00+08'),
(5, 2, 'click', 'c', '2025-06-01 11:01+08'),
(6, 3, 'view', 'd', '2025-06-01 12:00+08'),
(7, 1, 'click', 'e', '2025-06-01 10:10+08');

ANALYZE shop.adv_users;
ANALYZE shop.adv_sales;
ANALYZE shop.adv_orders;
ANALYZE shop.adv_funnel;
ANALYZE shop.adv_activity;
ANALYZE shop.adv_metrics;
ANALYZE shop.adv_dedup;
```

## 14.1 高级查询的思维：先定粒度，再选工具

写高级查询时，最常见的错误不是语法，而是**粒度混乱**：把用户级数据和订单级数据混在一起计数、在错误的阶段去重、在聚合之后才想到排序、或者把“月份”当成固定 30 天。建议遵循下面的流程：

```mermaid
flowchart LR
    A["明确业务问题与输出粒度"] --> B["准备/清洗数据: 去重、过滤、补齐"]
    B --> C["分阶段 CTE: 每步一个清晰粒度"]
    C --> D["窗口函数: 排名、累计、前值、分组"]
    D --> E["聚合/透视: GROUP BY、FILTER、ROLLUP"]
    E --> F["校验: 总数、空值、边界、重复"]
```

几个核心概念：

- **粒度（grain）**：一行代表什么？一个用户、一个订单、一个用户一天、还是一个分类一个季度？所有 `COUNT`、`SUM`、`JOIN` 都必须与粒度一致。
- **分阶段 CTE**：先算“每个用户每个事件的最早时间”，再算“每个用户是否完成步骤”，最后做转化率。每一步只解决一个问题，比把所有逻辑塞进一个 `SELECT` 更容易验证。
- **窗口函数**：适合“保留明细的同时做组内排名/累计/前后比较”；聚合函数适合“把多行压成一行”。两者可以组合，但要注意窗口函数在 `WHERE` 之后、`ORDER BY` 之前执行。
- **显式排序**：排名、Top-N、去重都要有确定性排序（加上唯一键作为 tie-breaker），否则并列值的结果可能随执行计划变化。
- **边界与空值**：缺失日期、NULL、没有活动的用户、未完成漏斗的用户，都是业务结果的一部分，不能简单用 `INNER JOIN` 丢掉。

## 14.2 行列转换

行列转换（Pivot / Unpivot）是报表中的高频需求：把“行里的季度”变成“列里的 Q1/Q2/Q3”，或者反过来把宽表拆成窄表。PostgreSQL 没有内置的 `PIVOT` 关键字，但可以用条件聚合、`crosstab()` 扩展和 JSONB 聚合实现。

### 14.2.1 静态透视：`FILTER` 条件聚合

最通用、最可控的透视方式是用 `CASE` 或 `FILTER` 配合 `GROUP BY`：

```sql
SELECT product,
       sum(amount) FILTER (WHERE quarter = 'Q1') AS q1,
       sum(amount) FILTER (WHERE quarter = 'Q2') AS q2,
       sum(amount) FILTER (WHERE quarter = 'Q3') AS q3
FROM shop.adv_sales
GROUP BY product
ORDER BY product;
```

本机输出：

```text
 product |   q1    |   q2    |   q3    
---------+---------+---------+---------
 A       | 2800.00 | 3400.00 | 1300.00
 B       | 2100.00 | 2350.00 |  950.00
 C       | 1500.00 | 1750.00 |  720.00
(3 rows)
```

`FILTER (WHERE ...)` 自 PostgreSQL 9.4 起支持；它只把满足条件的行传给聚合函数，不满足的行不参与计算，语义上等价于 `sum(CASE WHEN ... THEN amount END)`，但更清晰，也更容易让优化器识别。没有匹配行的聚合返回 `NULL`；如果希望显示 0，使用 `coalesce(sum(...) FILTER (...), 0)`。

**适用场景**：列名固定且数量可控（如季度、月份、固定状态）。**局限**：新增一个季度/分类就要改 SQL；列太多时查询会变得难维护。

### 14.2.2 `crosstab()` 扩展：按行值生成列

`tablefunc` 扩展提供 `crosstab()`，可以把“行值”旋转成列。先创建扩展：

```sql
CREATE EXTENSION IF NOT EXISTS tablefunc;
```

`crosstab` 的源查询必须**先聚合到“行标识 + 列标识”唯一一行**，并按行标识、列标识排序。一个常见错误是直接把原始明细表丢给 `crosstab`，导致同一单元格出现多行时只取到其中一行（取决于源查询顺序），结果看起来“少算了”却没有任何报错：

```sql
SELECT * FROM crosstab(
    'SELECT product, quarter, sum(amount) FROM shop.adv_sales GROUP BY 1, 2 ORDER BY 1, 2',
    'SELECT DISTINCT quarter FROM shop.adv_sales ORDER BY 1'
) AS ct(product text, q1 numeric, q2 numeric, q3 numeric);
```

本机输出：

```text
 product |   q1    |   q2    |   q3    
---------+---------+---------+---------
 A       | 2800.00 | 3400.00 | 1300.00
 B       | 2100.00 | 2350.00 |  950.00
 C       | 1500.00 | 1750.00 |  720.00
(3 rows)
```

`crosstab` 的第二个参数是列分类查询，返回的每个值对应结果中的一列；结果列必须在 `AS ct(...)` 中显式声明，列数、类型、顺序都要匹配。分类值来自数据，但**列定义仍然是静态的**：如果数据新增 `Q4`，要么修改 `AS ct(...)`，要么查询会忽略/报错（取决于列定义与分类值的匹配情况）。因此 `crosstab` 适合列集合稳定的报表，不适合完全动态的透视表。

### 14.2.3 动态透视：`jsonb_object_agg`

如果列集合不固定，可以把透视结果放进 JSONB，由应用层或前端动态渲染：

如果直接按 `product` 分组并对原始明细行调用 `jsonb_object_agg(quarter, amount)`，同一产品同一季度有多个区域行，同一个 JSON key 会冲突；`jsonb_object_agg` 对重复 key 只保留其中一行，得到的是某个区域的值而不是汇总值，结果不可靠。正确做法是先按 `product, quarter` 聚合，再按 `product` 做 JSONB 聚合：

```sql
WITH per_quarter AS (
    SELECT product, quarter, sum(amount) AS amount
    FROM shop.adv_sales
    GROUP BY product, quarter
)
SELECT product,
       jsonb_object_agg(quarter, amount ORDER BY quarter) AS by_quarter
FROM per_quarter
GROUP BY product
ORDER BY product;
```

本机输出：

```text
 product |                  by_quarter                  
---------+----------------------------------------------
 A       | {"Q1": 2800.00, "Q2": 3400.00, "Q3": 1300.00}
 B       | {"Q1": 2100.00, "Q2": 2350.00, "Q3": 950.00}
 C       | {"Q1": 1500.00, "Q2": 1750.00, "Q3": 720.00}
(3 rows)
```

这个例子也说明了高级查询中“先聚合到正确粒度”的重要性。`jsonb_object_agg` 自 PostgreSQL 9.4（JSONB 引入）起可用；它不保证 key 顺序，`ORDER BY` 只影响构造过程，输出显示顺序由 JSONB 内部结构决定。

### 14.2.4 逆透视：`VALUES` + `LATERAL`

逆透视是把宽表的多列展开成多行。PostgreSQL 可以用 `CROSS JOIN LATERAL (VALUES (...), (...))` 实现：

```sql
WITH pivoted AS (
    SELECT product,
           sum(amount) FILTER (WHERE quarter = 'Q1') AS q1,
           sum(amount) FILTER (WHERE quarter = 'Q2') AS q2,
           sum(amount) FILTER (WHERE quarter = 'Q3') AS q3
    FROM shop.adv_sales
    GROUP BY product
)
SELECT product, v.quarter, v.amount
FROM pivoted p
CROSS JOIN LATERAL (
    VALUES ('Q1', p.q1), ('Q2', p.q2), ('Q3', p.q3)
) AS v(quarter, amount)
ORDER BY product, v.quarter;
```

本机输出：

```text
 product | quarter | amount  
---------+---------+---------
 A       | Q1      | 2800.00
 A       | Q2      | 3400.00
 A       | Q3      | 1300.00
 B       | Q1      | 2100.00
 B       | Q2      | 2350.00
 B       | Q3      |  950.00
 C       | Q1      | 1500.00
 C       | Q2      | 1750.00
 C       | Q3      |  720.00
(9 rows)
```

`LATERAL` 自 PostgreSQL 9.3 起支持。这里 `VALUES` 每一行可以引用左侧 `p` 的列，因此不需要写三次 `UNION ALL`。如果某些列为 `NULL`，`VALUES` 仍会生成一行；如果希望跳过 NULL，可以在 `WHERE v.amount IS NOT NULL` 中过滤，但要注意“NULL 表示无数据”还是“NULL 表示真实值 0”的业务语义。

### 14.2.5 分组小计：`GROUPING SETS`、`ROLLUP`、`CUBE`

报表经常需要“明细 + 小计 + 总计”。PostgreSQL 9.5 起支持 `GROUPING SETS`、`ROLLUP`、`CUBE` 和 `GROUPING()`：

```sql
SELECT region, product, sum(amount) AS total,
       GROUPING(region, product) AS grouping_bits
FROM shop.adv_sales
GROUP BY ROLLUP (region, product)
ORDER BY region NULLS LAST, product NULLS LAST;
```

本机输出：

```text
 region | product |  total   | grouping_bits 
--------+---------+----------+---------------
 华东   | A       |  4000.00 |             0
 华东   | B       |  2650.00 |             0
 华东   | C       |  2020.00 |             0
 华东   |         |  8670.00 |             1
 华北   | A       |  2000.00 |             0
 华北   | B       |  1500.00 |             0
 华北   | C       |  1100.00 |             0
 华北   |         |  4600.00 |             1
 华南   | A       |  1500.00 |             0
 华南   | B       |  1250.00 |             0
 华南   | C       |   850.00 |             0
 华南   |         |  3600.00 |             1
        |         | 16870.00 |             3
(13 rows)
```

`ROLLUP (region, product)` 依次生成 `(region, product)`、`(region)`、`()` 三组小计；`GROUPING(region, product)` 的位掩码表示哪些列被“聚合掉”了：明细为 0，按 region 小计为 1，总计为 3。`GROUPING()` 的作用是区分“真实的 NULL”与“小计产生的 NULL”；如果直接看 `region IS NULL`，无法区分“该行 region 本来为空”与“这是总计行”。

`GROUPING SETS` 可以精确指定需要的组合，例如只要区域小计和总计：

```sql
SELECT region, sum(amount) AS total, GROUPING(region) AS is_total
FROM shop.adv_sales
GROUP BY GROUPING SETS ((region), ())
ORDER BY GROUPING(region), region;
```

本机输出：

```text
 region |  total   | is_total 
--------+----------+----------
 华东   |  8670.00 |        0
 华北   |  4600.00 |        0
 华南   |  3600.00 |        0
        | 16870.00 |        1
(4 rows)
```

`CUBE (region, product)` 会生成所有 2 的 n 次方种组合（这里 4 种：`(region, product)`、`(region)`、`(product)`、`()`），适合需要交叉小计的场景；`ROLLUP` 只生成层级前缀组合，适合“区域 → 产品”这种层级维度。

### 14.2.6 字符串与数组聚合

`string_agg` 和 `array_agg` 常用来把多行合并成一个字符串或数组：

```sql
SELECT region,
       string_agg(DISTINCT product, ', ' ORDER BY product) AS products,
       array_agg(DISTINCT product ORDER BY product) AS product_array
FROM shop.adv_sales
GROUP BY region
ORDER BY region;
```

本机输出：

```text
 region | products | product_array 
--------+----------+---------------
 华东   | A, B, C  | {A,B,C}
 华北   | A, B, C  | {A,B,C}
 华南   | A, B, C  | {A,B,C}
(3 rows)
```

`DISTINCT` 和 `ORDER BY` 可以组合在聚合函数中；如果省略 `ORDER BY`，字符串拼接顺序不确定。`string_agg` 的输入必须是文本类型，非文本需要 `::text`；`array_agg` 保留原类型。聚合结果可能很长，报表层要控制返回大小。

### 14.2.7 行列转换的选型

| 方案 | 列是否固定 | 优点 | 局限 |
|---|---|---|---|
| `FILTER`/`CASE` 条件聚合 | 固定 | 标准 SQL、可读、易优化 | 新增列要改 SQL |
| `crosstab()` | 固定 | 自动按分类值旋转、结果直观 | 需 `tablefunc` 扩展；源查询必须先聚合排序；列需声明 |
| `jsonb_object_agg` | 动态 | 列集合可变、适合 API/前端 | 类型统一为 JSONB；顺序不保证；应用层需解析 |
| `VALUES` + `LATERAL` | 固定 | 宽转窄简洁 | 列多时 SQL 较长 |
| `GROUPING SETS`/`ROLLUP`/`CUBE` | 固定层级 | 一次扫描出多级小计 | 结果行数增加，需用 `GROUPING()` 区分 NULL |

## 14.3 分组 Top-N

“每个分类取金额最高的 N 条订单”是典型的 Top-N per group 问题。常见错误是直接 `ORDER BY amount DESC LIMIT N`，那只能得到全局 Top-N，不是每个分类的 Top-N。

### 14.3.1 `ROW_NUMBER()`：最常用的分组排名

```sql
WITH ranked AS (
    SELECT order_id, user_id, category, amount, ordered_at,
           row_number() OVER (PARTITION BY category ORDER BY amount DESC, order_id) AS rn
    FROM shop.adv_orders
)
SELECT category, rn, order_id, user_id, amount
FROM ranked
WHERE rn <= 2
ORDER BY category, rn;
```

本机输出（分类顺序取决于数据库排序规则）：

```text
 category | rn | order_id | user_id | amount 
----------+----+----------+---------+--------
 图书     |  1 |       22 |      11 | 915.00
 图书     |  2 |       46 |      11 | 902.50
 家居     |  1 |       23 |      12 | 952.50
 家居     |  2 |       47 |      12 | 940.00
 服饰     |  1 |       24 |       1 | 990.00
 服饰     |  2 |       48 |       1 | 977.50
 电子产品 |  1 |       21 |      10 | 877.50
 电子产品 |  2 |       45 |      10 | 865.00
(8 rows)
```

关键点：

- `PARTITION BY category` 在每个分类内独立编号。
- `ORDER BY amount DESC, order_id` 保证并列金额时有确定性的第二排序键；如果只按 `amount DESC`，金额相同的行谁排第一可能随执行计划变化。
- 先在外层 `WHERE rn <= 2`，不能在同一个 `SELECT` 的 `WHERE` 中直接引用窗口函数别名（窗口函数在 `WHERE` 之后计算）；所以需要 CTE 或子查询。
- 如果希望并列金额都保留，用 `RANK()` 或 `DENSE_RANK()` 而不是 `ROW_NUMBER()`。

`RANK()` 与 `DENSE_RANK()` 的区别：金额 `[100, 100, 90]` 时，`RANK()` 返回 `1,1,3`，`DENSE_RANK()` 返回 `1,1,2`；`ROW_NUMBER()` 返回 `1,2,3`。选择哪个取决于业务：“并列第 1 名”还是“只取两条记录”。

### 14.3.2 `DISTINCT ON`：每个分类取 Top-1

如果只需要每组第一行，PostgreSQL 扩展的 `DISTINCT ON` 非常简洁：

```sql
SELECT DISTINCT ON (category) category, order_id, amount
FROM shop.adv_orders
ORDER BY category, amount DESC, order_id;
```

本机输出：

```text
 category | order_id | amount 
----------+----------+--------
 图书     |       22 | 915.00
 家居     |       23 | 952.50
 服饰     |       24 | 990.00
 电子产品 |       21 | 877.50
(4 rows)
```

`DISTINCT ON (category)` 的语义是：按 `ORDER BY` 排序后，每个 `category` 取第一行。`ORDER BY` 必须以 `DISTINCT ON` 的表达式开头，否则会报错；如果写成 `ORDER BY amount DESC`，PostgreSQL 会提示 `SELECT DISTINCT ON expressions must match initial ORDER BY expressions`。它的优点是写法短、只需要 Top-1；缺点是不够通用（Top-N 要配合 `row_number` 或 `LATERAL`），并且需要排序。

### 14.3.3 `LATERAL` + `LIMIT`：利用索引做 Top-N

当每个分组很多、只需要少量行时，`LATERAL` 可以针对每个分类单独执行一个带 `LIMIT` 的子查询，配合 `(category, amount DESC)` 索引通常更高效：

```sql
SELECT c.category, t.order_id, t.amount
FROM (SELECT DISTINCT category FROM shop.adv_orders) c
CROSS JOIN LATERAL (
    SELECT o.order_id, o.amount
    FROM shop.adv_orders o
    WHERE o.category = c.category
    ORDER BY o.amount DESC, o.order_id
    LIMIT 2
) t
ORDER BY c.category, t.amount DESC, t.order_id;
```

本机输出：

```text
 category | order_id | amount 
----------+----------+--------
 图书     |       22 | 915.00
 图书     |       46 | 902.50
 家居     |       23 | 952.50
 家居     |       47 | 940.00
 服饰     |       24 | 990.00
 服饰     |       48 | 977.50
 电子产品 |       21 | 877.50
 电子产品 |       45 | 865.00
(8 rows)
```

`CROSS JOIN LATERAL` 与 `INNER JOIN LATERAL ... ON true` 等价；如果某个分类没有任何订单，`CROSS JOIN LATERAL` 会丢掉该分类，而 `LEFT JOIN LATERAL ... ON true` 会保留分类并返回 NULL。`LATERAL` 子查询可以引用左侧的 `c.category`，因此能使用 `(category, amount DESC)` 索引，在每个分类内快速取前 N 条。对于分组数不多、每组行数很大的场景，这通常比全表窗口排序更省资源；对于分组数很多、每组行数很少的场景，`row_number` 一次扫描可能更合适，应以 `EXPLAIN (ANALYZE, BUFFERS)` 为准。

### 14.3.4 Top-N 的边界问题

- **并列值**：使用 `RANK()` 保留并列；使用 `ROW_NUMBER()` 需要额外的 tie-breaker（如 `order_id`）保证结果稳定。
- **NULL 排序**：PostgreSQL 默认 `ASC NULLS LAST`、`DESC NULLS FIRST`。如果金额可能为 NULL，`ORDER BY amount DESC` 会把 NULL 排在最前；通常应写 `ORDER BY amount DESC NULLS LAST`。
- **Top-N 与分页**：`LIMIT N OFFSET M` 在大偏移量时仍需扫描/丢弃前 M 行；深分页可以考虑键集分页（`WHERE (amount, order_id) < (?, ?)`），但这会改变“绝对排名”的语义。
- **确定性**：排序键不唯一时，结果可能在不同执行计划/并行度下变化；生产查询应加唯一键作为最后排序键。

## 14.4 去重

去重看似简单，实际包含三个问题：**按什么键去重**、**保留哪一行**、**如何去重且不丢业务信息**。

### 14.4.1 `DISTINCT` 与 `DISTINCT ON`

`SELECT DISTINCT` 对整行结果去重；`DISTINCT ON (key)` 对指定键去重并保留排序后的第一行：

```sql
SELECT DISTINCT ON (user_id, event_type) user_id, event_type, payload, created_at
FROM shop.adv_dedup
ORDER BY user_id, event_type, created_at DESC, id DESC;
```

本机输出：

```text
 user_id | event_type | payload |       created_at       
---------+------------+---------+------------------------
       1 | click      | e       | 2025-06-01 10:10:00+08
       1 | view       | b       | 2025-06-01 10:02:00+08
       2 | click      | c       | 2025-06-01 11:01:00+08
       3 | view       | d       | 2025-06-01 12:00:00+08
(4 rows)
```

这里按 `(user_id, event_type)` 去重，`ORDER BY ... created_at DESC, id DESC` 保证保留最新一条；`id DESC` 是 tie-breaker。注意 `DISTINCT ON` 的 `ORDER BY` 必须以去重键开头，否则语义不明确/会报错。

### 14.4.2 `ROW_NUMBER()`：保留更多列或做复杂过滤

`DISTINCT ON` 只能取第一行；如果要去重后保留多列、或者按条件选择保留哪一行（例如“保留最新一条非空记录”），用 `row_number()` 更灵活：

```sql
WITH ranked AS (
    SELECT id, user_id, event_type, payload, created_at,
           row_number() OVER (PARTITION BY user_id, event_type ORDER BY created_at DESC, id DESC) AS rn
    FROM shop.adv_dedup
)
SELECT id, user_id, event_type, payload, created_at
FROM ranked
WHERE rn = 1
ORDER BY user_id, event_type;
```

本机输出：

```text
 id | user_id | event_type | payload |       created_at       
----+---------+------------+---------+------------------------
  7 |       1 | click      | e       | 2025-06-01 10:10:00+08
  3 |       1 | view       | b       | 2025-06-01 10:02:00+08
  5 |       2 | click      | c       | 2025-06-01 11:01:00+08
  6 |       3 | view       | d       | 2025-06-01 12:00:00+08
(4 rows)
```

如果要去重后**物理删除**重复行，可以在 CTE 中计算 `rn`，然后 `DELETE ... WHERE id IN (SELECT id FROM ranked WHERE rn > 1)`；执行前先用 `SELECT` 验证待删除集合，并在事务中操作。

### 14.4.3 `NOT IN` 的 NULL 陷阱

反连接（anti-join）用于“找出在 A 中但不在 B 中的行”。`NOT IN` 遇到子查询返回 NULL 时，整个条件会变成 UNKNOWN，导致查询返回 0 行：

```sql
SELECT count(*) AS not_in_count
FROM shop.adv_users
WHERE user_id NOT IN (SELECT user_id FROM shop.adv_orders WHERE category = '图书');
```

本机输出：

```text
 not_in_count 
--------------
            0
(1 row)
```

原因是 `adv_orders` 中有一条 `category='图书'` 且 `user_id IS NULL` 的订单，`NOT IN (..., NULL)` 对任何 `user_id` 都无法确定为真。改成 `NOT EXISTS` 或过滤掉 NULL 后结果才符合直觉：

```sql
SELECT count(*) AS not_exists_count
FROM shop.adv_users u
WHERE NOT EXISTS (
    SELECT 1 FROM shop.adv_orders o
    WHERE o.category = '图书' AND o.user_id = u.user_id
);
```

本机输出：

```text
 not_exists_count 
------------------
                9
(1 row)
```

同样，`NOT IN` 子查询加 `AND user_id IS NOT NULL` 也会返回 9。**生产建议**：反连接优先用 `NOT EXISTS`；如果必须用 `NOT IN`，确认子查询列非空（`NOT NULL` 约束或显式 `IS NOT NULL`）。`NOT EXISTS` 的语义是“不存在匹配行”，不受 NULL 影响，而且优化器通常能把它转成 anti-join。

### 14.4.4 集合运算：`UNION`、`INTERSECT`、`EXCEPT`

集合运算适合“比较两个查询结果集”而不是“按业务键去重”：

- `UNION` 去重，`UNION ALL` 保留重复（通常更快，除非确实需要去重）。
- `INTERSECT` 返回两个结果集的交集；`EXCEPT` 返回第一个结果集有而第二个没有的行。
- 集合运算把 NULL 视为相等（与 `=` 不同），所以 `SELECT NULL EXCEPT SELECT NULL` 返回 0 行；这与 `NOT IN` 的 NULL 陷阱不同。

```sql
SELECT count(*) AS except_count
FROM (
    SELECT user_id FROM shop.adv_users
    EXCEPT
    SELECT user_id FROM shop.adv_orders WHERE category = '图书'
) t;
```

本机输出：

```text
 except_count 
--------------
            9
(1 row)
```

集合运算的列数、类型必须兼容，且结果列名来自第一个查询；它会对整个行做比较，不能指定“按某列保留最新一行”的规则。业务去重通常还是 `DISTINCT ON` 或 `row_number()` 更合适。

### 14.4.5 去重的业务校验

去重前后必须核对：

- 去重键是否唯一？是否允许 NULL？PostgreSQL 中 `UNIQUE` 默认允许 NULL，多个 NULL 不冲突；如果要“NULL 也视为相等”，使用 `UNIQUE NULLS NOT DISTINCT`（PostgreSQL 15+）。
- 保留哪一行？最新、最早、金额最大、状态优先级最高？排序规则要写清楚。
- 去重后总数是否符合预期？例如原表 7 行，按 `(user_id,event_type)` 去重后应为 4 行；可以用 `GROUP BY ... HAVING count(*) > 1` 查看重复组。
- 是否需要保留被丢弃行的信息？如果业务需要审计，先写入备份表或增加 `is_duplicate` 标记，不要直接删除。
- 去重和 `DISTINCT` 不同：`SELECT DISTINCT` 只改变结果集，不删除底层数据；`DELETE` 才会改变数据，必须谨慎。

## 14.5 留存分析

留存（Retention）回答的是：“某个时间加入的用户，在之后第 N 个时间单位还有多少人在活跃？”它由三个要素组成：

1. **分组（cohort）**：按注册/首次行为时间把用户分组，例如 2025 年 1 月注册的用户。
2. **活跃定义**：什么算活跃？登录、下单、访问页面、产生收入？必须事先定义清楚。
3. **时间窗口**：按天、周还是月观察？观察窗口有多长？

### 14.5.1 计算 cohort 与月份偏移

```sql
WITH cohorts AS (
    SELECT user_id, date_trunc('month', signup_date)::date AS cohort_month
    FROM shop.adv_users
),
activity AS (
    SELECT a.user_id,
           c.cohort_month,
           (date_part('year', age(date_trunc('month', a.activity_date), c.cohort_month)) * 12
            + date_part('month', age(date_trunc('month', a.activity_date), c.cohort_month)))::int AS month_offset
    FROM shop.adv_activity a
    JOIN cohorts c USING (user_id)
)
SELECT c.cohort_month,
       count(DISTINCT c.user_id) AS cohort_size,
       count(DISTINCT a.user_id) FILTER (WHERE a.month_offset = 0) AS m0,
       count(DISTINCT a.user_id) FILTER (WHERE a.month_offset = 1) AS m1,
       count(DISTINCT a.user_id) FILTER (WHERE a.month_offset = 2) AS m2,
       count(DISTINCT a.user_id) FILTER (WHERE a.month_offset = 3) AS m3
FROM cohorts c
LEFT JOIN activity a ON a.user_id = c.user_id
GROUP BY c.cohort_month
ORDER BY c.cohort_month;
```

本机输出：

```text
 cohort_month | cohort_size | m0 | m1 | m2 | m3 
--------------+-------------+----+----+----+----
 2025-01-01   |           3 |  3 |  2 |  2 |  1
 2025-02-01   |           3 |  3 |  2 |  2 |  0
 2025-03-01   |           2 |  2 |  1 |  0 |  0
 2025-04-01   |           2 |  2 |  1 |  0 |  0
 2025-05-01   |           2 |  2 |  1 |  0 |  0
(5 rows)
```

关键点：

- `cohorts` 的粒度是“每个用户一行”；`activity` 的粒度是“每个用户每个月/每次活跃一行”。在最终查询中 `count(DISTINCT c.user_id)` 才能正确计算 cohort 人数，避免因一个用户多个月活跃而重复计数。
- `LEFT JOIN activity` 保留没有活跃记录的 cohort 成员；如果使用 `INNER JOIN`，没有活跃的用户会消失，导致 cohort_size 变小。
- `date_trunc('month', signup_date)` 得到月初日期；`age()` 计算两个日期/时间戳之间的 interval；用年份差 * 12 + 月份差得到 `month_offset`。
- `FILTER (WHERE month_offset = N)` 只对指定月份偏移的活跃用户计数；`m0` 通常是注册当月，`m1` 是注册后第 1 个月，依此类推。

### 14.5.2 留存率

把人数换成百分比：

```sql
WITH cohorts AS (
    SELECT user_id, date_trunc('month', signup_date)::date AS cohort_month
    FROM shop.adv_users
),
activity AS (
    SELECT a.user_id,
           c.cohort_month,
           (date_part('year', age(date_trunc('month', a.activity_date), c.cohort_month)) * 12
            + date_part('month', age(date_trunc('month', a.activity_date), c.cohort_month)))::int AS month_offset
    FROM shop.adv_activity a
    JOIN cohorts c USING (user_id)
)
SELECT c.cohort_month,
       count(DISTINCT c.user_id) AS cohort_size,
       round(100.0 * count(DISTINCT a.user_id) FILTER (WHERE a.month_offset = 0) / count(DISTINCT c.user_id), 1) AS m0_pct,
       round(100.0 * count(DISTINCT a.user_id) FILTER (WHERE a.month_offset = 1) / count(DISTINCT c.user_id), 1) AS m1_pct,
       round(100.0 * count(DISTINCT a.user_id) FILTER (WHERE a.month_offset = 2) / count(DISTINCT c.user_id), 1) AS m2_pct
FROM cohorts c
LEFT JOIN activity a ON a.user_id = c.user_id
GROUP BY c.cohort_month
ORDER BY c.cohort_month;
```

本机输出：

```text
 cohort_month | cohort_size | m0_pct | m1_pct | m2_pct 
--------------+-------------+--------+--------+--------
 2025-01-01   |           3 |  100.0 |   66.7 |   66.7
 2025-02-01   |           3 |  100.0 |   66.7 |   66.7
 2025-03-01   |           2 |  100.0 |   50.0 |    0.0
 2025-04-01   |           2 |  100.0 |   50.0 |    0.0
 2025-05-01   |           2 |  100.0 |   50.0 |    0.0
(5 rows)
```

注意：

- 分母是 `cohort_size`，不是“当月活跃用户数”；否则得到的不是留存率，而是“活跃用户中该 cohort 的占比”。
- 对于观察窗口尚未结束的 cohort（例如 5 月注册的用户还没有 6 月数据），`m1` 可能显示 0 或 NULL；报表应标注“未到期/数据不完整”，不要把未到期误读为流失。
- 如果 cohort 没有活跃记录，`count(DISTINCT a.user_id)` 返回 0；如果希望区分“没有数据”和“留存为 0”，可以使用 `LEFT JOIN` 后检查 `a.user_id IS NULL` 或保留 `NULL`。
- `round(100.0 * ...)` 中 `100.0` 是 numeric 字面量，避免整数除法截断；在 PostgreSQL 中 `100 * 1 / 3` 是整数除法（结果为 33），而 `100.0 * 1 / 3` 得到 `33.333...`。

### 14.5.3 周留存与滚动留存

周留存只需把 `date_trunc('month', ...)` 换成 `date_trunc('week', ...)`。PostgreSQL 的 `date_trunc('week', date)` 以 ISO 周（周一开始）对齐；跨年时要注意 ISO 周编号，报表最好直接使用周起始日期而不是周编号。

周偏移可以这样计算：

下面的表达式可用于计算周偏移（它本身不是完整查询，需要放进 `SELECT` 列表，并先准备用户注册日期和周活跃日期）：

```text
-- 以周为单位的偏移（7 天 = 1 周）
(date_part('day', date_trunc('week', a.activity_date) - date_trunc('week', u.signup_date)) / 7)::int AS week_offset
```

滚动留存（rolling retention）是另一种口径：“注册后第 N 天及之后仍然活跃”，而不是“恰好在第 N 天活跃”。两者回答的问题不同：经典留存看“是否在某个时间窗口回来”，滚动留存看“是否还在持续使用”。报表中必须标明口径，否则团队会得出不同结论。

### 14.5.4 留存分析的常见误区

- **把注册当月算作第 1 个月**：常见做法是注册当月为 m0；如果业务要求“完整自然月后的第 1 个月”，需要调整偏移和观察窗口。
- **把活跃事件等同于用户活跃**：一个用户一天内多次下单只算一个活跃用户；用 `count(DISTINCT user_id)`，不要用 `count(*)`。
- **没有排除内部/测试账号**：在 `adv_users` 或事件表中过滤 `is_internal` 等标记。
- **观察窗口不完整**：新 cohort 的后续月份还没发生，留存率不能直接与老 cohort 比较。
- **只看留存率不看绝对人数**：2 个用户留存 50% 与 2000 个用户留存 50% 的业务含义完全不同；同时展示 cohort_size 和活跃人数。

## 14.6 漏斗分析

漏斗（Funnel）描述用户从第一步到最终转化步骤的流失过程，例如“访问 → 注册 → 浏览商品 → 加购 → 支付”。正确漏斗必须满足：

1. **步骤有序**：后一步必须发生在前一步之后；不能只看“用户是否曾经做过每一步”。
2. **每步取最早/最合适的一次**：通常取用户第一次完成该步骤的时间，避免重复事件干扰。
3. **明确时间窗口**：例如“访问后 24 小时内完成支付”，而不是无限期。
4. **分母清晰**：通常以第 1 步用户数为分母，计算整体转化率；也可以看相邻步骤转化率。

### 14.6.1 有序漏斗：每个用户每个步骤的最早时间

```sql
WITH step_times AS (
    SELECT user_id,
           min(step_time) FILTER (WHERE step = 1) AS t1,
           min(step_time) FILTER (WHERE step = 2) AS t2,
           min(step_time) FILTER (WHERE step = 3) AS t3,
           min(step_time) FILTER (WHERE step = 4) AS t4,
           min(step_time) FILTER (WHERE step = 5) AS t5
    FROM shop.adv_funnel
    GROUP BY user_id
),
qualified AS (
    SELECT user_id,
           t1 IS NOT NULL AS s1,
           t1 IS NOT NULL AND t2 > t1 AS s2,
           t1 IS NOT NULL AND t2 > t1 AND t3 > t2 AS s3,
           t1 IS NOT NULL AND t2 > t1 AND t3 > t2 AND t4 > t3 AS s4,
           t1 IS NOT NULL AND t2 > t1 AND t3 > t2 AND t4 > t3 AND t5 > t4 AS s5
    FROM step_times
)
SELECT count(*) FILTER (WHERE s1) AS step1_users,
       count(*) FILTER (WHERE s2) AS step2_users,
       count(*) FILTER (WHERE s3) AS step3_users,
       count(*) FILTER (WHERE s4) AS step4_users,
       count(*) FILTER (WHERE s5) AS step5_users,
       round(100.0 * count(*) FILTER (WHERE s2) / count(*) FILTER (WHERE s1), 1) AS step1_to_2_pct,
       round(100.0 * count(*) FILTER (WHERE s3) / count(*) FILTER (WHERE s1), 1) AS step1_to_3_pct,
       round(100.0 * count(*) FILTER (WHERE s4) / count(*) FILTER (WHERE s1), 1) AS step1_to_4_pct,
       round(100.0 * count(*) FILTER (WHERE s5) / count(*) FILTER (WHERE s1), 1) AS step1_to_5_pct
FROM qualified;
```

本机输出：

```text
 step1_users | step2_users | step3_users | step4_users | step5_users | step1_to_2_pct | step1_to_3_pct | step1_to_4_pct | step1_to_5_pct 
-------------+-------------+-------------+-------------+-------------+----------------+----------------+----------------+----------------
          10 |           9 |           8 |           7 |           5 |           90.0 |           80.0 |           70.0 |           50.0
(1 row)
```

这里的 `step_times` 先为每个用户压缩成一行（每个步骤的最早时间）；`qualified` 再判断每一步是否满足“前一步存在且时间严格递增”。最终对用户计数，得到每步到达人数。`min(step_time)` 的用法假设同一用户同一步骤可能有多条事件，取最早一次；如果业务要求“最后一次”或“去重后的首次”，需相应调整。

**分母为 0 的风险**：如果 `step1_users = 0`，`count(*) FILTER (WHERE s1)` 为 0，除法会报错；生产查询应使用 `NULLIF(count(*) FILTER (WHERE s1), 0)`，或者先判断是否有数据。

### 14.6.2 分渠道漏斗

把用户属性关联进来，可以比较不同渠道的转化差异：

```sql
WITH step_times AS (
    SELECT user_id,
           min(step_time) FILTER (WHERE step = 1) AS t1,
           min(step_time) FILTER (WHERE step = 2) AS t2,
           min(step_time) FILTER (WHERE step = 3) AS t3,
           min(step_time) FILTER (WHERE step = 4) AS t4,
           min(step_time) FILTER (WHERE step = 5) AS t5
    FROM shop.adv_funnel
    GROUP BY user_id
),
qualified AS (
    SELECT user_id,
           t1 IS NOT NULL AS s1,
           t1 IS NOT NULL AND t2 > t1 AS s2,
           t1 IS NOT NULL AND t2 > t1 AND t3 > t2 AS s3,
           t1 IS NOT NULL AND t2 > t1 AND t3 > t2 AND t4 > t3 AS s4,
           t1 IS NOT NULL AND t2 > t1 AND t3 > t2 AND t4 > t3 AND t5 > t4 AS s5
    FROM step_times
)
SELECT u.channel,
       count(*) FILTER (WHERE q.s1) AS s1,
       count(*) FILTER (WHERE q.s2) AS s2,
       count(*) FILTER (WHERE q.s3) AS s3,
       count(*) FILTER (WHERE q.s4) AS s4,
       count(*) FILTER (WHERE q.s5) AS s5
FROM qualified q
JOIN shop.adv_users u USING (user_id)
GROUP BY u.channel
ORDER BY u.channel;
```

本机输出：

```text
 channel  | s1 | s2 | s3 | s4 | s5 
----------+----+----+----+----+----
 organic  |  4 |  3 |  3 |  3 |  2
 paid     |  3 |  3 |  3 |  2 |  1
 referral |  3 |  3 |  2 |  2 |  2
(3 rows)
```

分渠道后样本量变小，转化率的波动会变大；不要只看百分比，要同时展示每步人数和样本量。如果某个渠道没有第 1 步用户，应使用 `LEFT JOIN` 保留渠道并显示 0/NULL，而不是让该渠道消失。

### 14.6.3 时间窗口漏斗

“有序”还不够，业务通常要求“在限定时间内完成”。例如要求每一步都在第 1 步后 1 小时内完成：

```sql
WITH step_times AS (
    SELECT user_id,
           min(step_time) FILTER (WHERE step = 1) AS t1,
           min(step_time) FILTER (WHERE step = 2) AS t2,
           min(step_time) FILTER (WHERE step = 3) AS t3,
           min(step_time) FILTER (WHERE step = 4) AS t4,
           min(step_time) FILTER (WHERE step = 5) AS t5
    FROM shop.adv_funnel
    GROUP BY user_id
),
qualified AS (
    SELECT user_id,
           t1 IS NOT NULL AS s1,
           t1 IS NOT NULL AND t2 > t1 AND t2 <= t1 + interval '1 hour' AS s2,
           t1 IS NOT NULL AND t2 > t1 AND t2 <= t1 + interval '1 hour'
             AND t3 > t2 AND t3 <= t1 + interval '1 hour' AS s3,
           t1 IS NOT NULL AND t2 > t1 AND t2 <= t1 + interval '1 hour'
             AND t3 > t2 AND t3 <= t1 + interval '1 hour'
             AND t4 > t3 AND t4 <= t1 + interval '1 hour' AS s4,
           t1 IS NOT NULL AND t2 > t1 AND t2 <= t1 + interval '1 hour'
             AND t3 > t2 AND t3 <= t1 + interval '1 hour'
             AND t4 > t3 AND t4 <= t1 + interval '1 hour'
             AND t5 > t4 AND t5 <= t1 + interval '1 hour' AS s5
    FROM step_times
)
SELECT count(*) FILTER (WHERE s1) AS s1,
       count(*) FILTER (WHERE s2) AS s2,
       count(*) FILTER (WHERE s3) AS s3,
       count(*) FILTER (WHERE s4) AS s4,
       count(*) FILTER (WHERE s5) AS s5
FROM qualified;
```

本机示例数据的所有步骤间隔都是 10 分钟，因此结果与不限制窗口时相同（10, 9, 8, 7, 5）。实际业务中，窗口应从“进入漏斗的时间”还是“上一步完成时间”起算，需要产品定义；上面的写法是“所有步骤都必须在第 1 步后 1 小时内完成”。如果要求“相邻步骤间隔不超过 1 小时”，则把每个 `<= t1 + interval '1 hour'` 改成 `<= 上一步时间 + interval '1 hour'`。

### 14.6.4 漏斗与事件乱序、重复

真实事件表可能出现：

- **乱序到达**：事件时间戳正确，但入库顺序不同；用事件时间排序/比较，不要依赖自增 ID。
- **重复上报**：同一用户同一步骤有多条相同事件；用 `min(step_time)` 或先去重。
- **步骤回退**：用户先支付后浏览（可能因为日志延迟或业务异常）；严格 `t2 > t1` 会过滤掉这类记录，是否合理取决于业务。
- **步骤缺失**：用户直接从第 1 步跳到第 3 步，没有第 2 步；严格漏斗要求每步都有记录，宽松漏斗可以只看“是否到达第 3 步”。两者要区分。

## 14.7 时间序列补齐

时间序列分析常见问题：源数据在某些日期/小时没有记录，直接 `GROUP BY` 会缺失行；缺失行会导致移动平均、同比/环比、图表横轴不正确。补齐（gap filling）就是先生成完整时间轴，再左连接实际数据。

### 14.7.1 用 `generate_series` 生成日历

```sql
WITH calendar AS (
    SELECT gs::date AS metric_date
    FROM generate_series('2025-06-01'::date, '2025-06-15'::date, interval '1 day') AS gs
)
SELECT c.metric_date, m.value
FROM calendar c
LEFT JOIN shop.adv_metrics m USING (metric_date)
ORDER BY c.metric_date;
```

本机输出：

```text
 metric_date | value  
-------------+--------
 2025-06-01  | 100.00
 2025-06-02  | 120.00
 2025-06-03  | 110.00
 2025-06-04  |       
 2025-06-05  |       
 2025-06-06  | 130.00
 2025-06-07  |       
 2025-06-08  | 140.00
 2025-06-09  | 150.00
 2025-06-10  |       
 2025-06-11  | 160.00
 2025-06-12  |       
 2025-06-13  | 170.00
 2025-06-14  | 180.00
 2025-06-15  | 190.00
(15 rows)
```

`generate_series(start, stop, step)` 对日期/时间戳返回时间戳集合；`gs::date` 转成日期。缺失日期显示 NULL；如果业务上缺失表示 0，使用 `coalesce(m.value, 0)`，但要注意“无数据”和“真实值为 0”的语义区别。`generate_series` 的起止范围要受控，避免一次生成几百万个时间点。

### 14.7.2 缺失值填充：`IGNORE NULLS`（PostgreSQL 19）

PostgreSQL 19 为窗口函数新增了 `IGNORE NULLS` / `RESPECT NULLS` 语法。下面的查询用“最后一个非 NULL 值”做 LOCF（Last Observation Carried Forward，前值填充）：

```sql
WITH calendar AS (
    SELECT gs::date AS metric_date
    FROM generate_series('2025-06-01'::date, '2025-06-15'::date, interval '1 day') AS gs
)
SELECT c.metric_date,
       m.value,
       last_value(m.value) IGNORE NULLS OVER (ORDER BY c.metric_date) AS value_locf
FROM calendar c
LEFT JOIN shop.adv_metrics m USING (metric_date)
ORDER BY c.metric_date;
```

本机输出：

```text
 metric_date | value  | value_locf 
-------------+--------+------------
 2025-06-01  | 100.00 |     100.00
 2025-06-02  | 120.00 |     120.00
 2025-06-03  | 110.00 |     110.00
 2025-06-04  |        |     110.00
 2025-06-05  |        |     110.00
 2025-06-06  | 130.00 |     130.00
 2025-06-07  |        |     130.00
 2025-06-08  | 140.00 |     140.00
 2025-06-09  | 150.00 |     150.00
 2025-06-10  |        |     150.00
 2025-06-11  | 160.00 |     160.00
 2025-06-12  |        |     160.00
 2025-06-13  | 170.00 |     170.00
 2025-06-14  | 180.00 |     180.00
 2025-06-15  | 190.00 |     190.00
(15 rows)
```

`last_value(...) IGNORE NULLS` 的默认窗口帧是 `RANGE BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW`，所以它会取“当前行及之前最后一个非 NULL 值”。`IGNORE NULLS` 是 PostgreSQL 19 的新语法；在 PostgreSQL 18 及更早版本中会报语法错误，需要用下面的经典分组技巧模拟：

```sql
WITH calendar AS (
    SELECT gs::date AS metric_date
    FROM generate_series('2025-06-01'::date, '2025-06-15'::date, interval '1 day') AS gs
),
filled AS (
    SELECT c.metric_date, m.value,
           count(m.value) OVER (ORDER BY c.metric_date) AS grp
    FROM calendar c
    LEFT JOIN shop.adv_metrics m USING (metric_date)
)
SELECT metric_date, value,
       max(value) OVER (PARTITION BY grp) AS value_locf
FROM filled
ORDER BY metric_date;
```

原理：`count(value)` 忽略 NULL，所以每个非 NULL 值会把 `grp` 增加 1；NULL 行与它前面最近的非 NULL 行共享同一个 `grp`；再按 `grp` 分区取 `max(value)`，就得到前值填充。这个技巧在旧版本和 PostgreSQL 19 中都能运行，结果与上面的 `IGNORE NULLS` 输出相同。

### 14.7.3 时间分桶：`date_bin`

PostgreSQL 14 起支持 `date_bin(stride, source, origin)`，把时间戳按固定步长对齐到桶起点：

```sql
SELECT date_bin('1 hour', step_time, timestamptz '2025-06-01 00:00:00+08') AS bucket,
       count(*) AS events
FROM shop.adv_funnel
GROUP BY 1
ORDER BY 1;
```

本机输出：

```text
         bucket         | events 
------------------------+--------
 2025-06-01 10:00:00+08 |      5
 2025-06-01 11:00:00+08 |      5
 2025-06-01 12:00:00+08 |      4
 2025-06-01 13:00:00+08 |      5
 2025-06-01 14:00:00+08 |      3
 2025-06-01 15:00:00+08 |      5
 2025-06-01 16:00:00+08 |      2
 2025-06-01 17:00:00+08 |      4
 2025-06-01 18:00:00+08 |      1
 2025-06-01 19:00:00+08 |      5
(10 rows)
```

`date_bin` 的第三个参数是桶起点（origin），决定对齐方式；例如按 15 分钟、1 小时、1 天分桶时，origin 不同会导致边界不同。对于按天分桶，`date_trunc('day', ts)` 也可以，但 `date_bin` 支持任意步长（如 15 分钟、5 天），且可以显式指定 origin。`date_bin` 只支持时间戳/interval 组合，不能直接对 date 做任意月/年步长；按月/季度/年用 `date_trunc` 更合适。

### 14.7.4 月度补零

按月的报表同样要补齐没有订单的月份：

```sql
WITH months AS (
    SELECT gs::date AS month_start
    FROM generate_series('2025-01-01'::date, '2025-08-01'::date, interval '1 month') AS gs
),
monthly AS (
    SELECT date_trunc('month', ordered_at AT TIME ZONE 'Asia/Shanghai')::date AS month_start,
           count(*) AS order_count,
           sum(amount) AS revenue
    FROM shop.adv_orders
    GROUP BY 1
)
SELECT m.month_start,
       coalesce(o.order_count, 0) AS order_count,
       coalesce(o.revenue, 0) AS revenue
FROM months m
LEFT JOIN monthly o USING (month_start)
ORDER BY m.month_start;
```

本机输出：

```text
 month_start | order_count | revenue 
-------------+-------------+---------
 2025-01-01  |          11 | 3552.50
 2025-02-01  |           9 | 6237.50
 2025-03-01  |          10 | 5045.00
 2025-04-01  |          10 | 5145.00
 2025-05-01  |          11 | 7232.50
 2025-06-01  |          10 | 3445.50
 2025-07-01  |           0 |       0
 2025-08-01  |           0 |       0
(8 rows)
```

这里 7 月、8 月没有订单，但日历表仍保留月份并补 0。注意 `generate_series('2025-01-01'::date, '2025-08-01'::date, interval '1 month')` 包含起点和终点；如果不想包含终点，把结束值减一个月，或使用 `generate_series(..., '2025-07-01', ...)`。时区方面，`ordered_at` 是 `timestamptz`，直接 `date_trunc('month', ordered_at)` 会依赖会话时区；这里显式 `AT TIME ZONE 'Asia/Shanghai'` 转成当地本地时间，再截断月份，避免跨时区订单落到错误月份。

### 14.7.5 移动平均：`ROWS` 与 `RANGE` 的陷阱

计算“7 天移动平均”时，最常见的错误是直接对稀疏数据使用 `ROWS BETWEEN 6 PRECEDING AND CURRENT ROW`：

```sql
WITH daily AS (
    SELECT (ordered_at AT TIME ZONE 'Asia/Shanghai')::date AS day,
           count(*) AS orders,
           sum(amount) AS revenue
    FROM shop.adv_orders
    GROUP BY 1
)
SELECT day, orders, revenue,
       round(avg(revenue) OVER (ORDER BY day ROWS BETWEEN 6 PRECEDING AND CURRENT ROW), 2) AS ma7
FROM daily
ORDER BY day
LIMIT 10;
```

本机输出（前 10 行）：

```text
    day     | orders | revenue |  ma7   
------------+--------+---------+--------
 2025-01-01 |      1 |  137.50 | 137.50
 2025-01-04 |      1 |  175.00 | 156.25
 2025-01-07 |      1 |  212.50 | 175.00
 2025-01-10 |      1 |  250.00 | 193.75
 2025-01-13 |      1 |  285.00 | 212.00
 2025-01-16 |      1 |  322.50 | 230.42
 2025-01-19 |      1 |  360.00 | 248.93
 2025-01-22 |      1 |  397.50 | 286.07
 2025-01-25 |      1 |  435.00 | 323.21
 2025-01-28 |      1 |  470.00 | 360.00
(10 rows)
```

因为数据每隔 3 天才有订单，`ROWS BETWEEN 6 PRECEDING` 实际上覆盖了 21 个日历日，而不是 7 天；`2025-01-04` 的 `ma7 = 156.25` 只是两行（137.50 和 175.00）的平均，不是 7 个自然日的平均。正确做法是先补齐日历，再用 `ROWS` 或 `RANGE`：

```sql
WITH calendar AS (
    SELECT gs::date AS day
    FROM generate_series('2025-01-01'::date, '2025-01-15'::date, interval '1 day') AS gs
),
daily AS (
    SELECT (ordered_at AT TIME ZONE 'Asia/Shanghai')::date AS day,
           sum(amount) AS revenue
    FROM shop.adv_orders
    GROUP BY 1
),
filled AS (
    SELECT c.day, coalesce(d.revenue, 0) AS revenue
    FROM calendar c
    LEFT JOIN daily d USING (day)
)
SELECT day, revenue,
       round(avg(revenue) OVER (
           ORDER BY day
           RANGE BETWEEN INTERVAL '6 days' PRECEDING AND CURRENT ROW
       ), 2) AS ma7
FROM filled
ORDER BY day;
```

本机输出（节选前 7 天）：

```text
    day     | revenue |  ma7   
------------+---------+--------
 2025-01-01 |  137.50 | 137.50
 2025-01-02 |       0 |  68.75
 2025-01-03 |       0 |  45.83
 2025-01-04 |  175.00 |  78.13
 2025-01-05 |       0 |  62.50
 2025-01-06 |       0 |  52.08
 2025-01-07 |  212.50 |  75.00
(7 rows)
```

补齐后，每一天都有一行，`RANGE BETWEEN INTERVAL '6 days' PRECEDING` 按日期值计算 7 个自然日窗口；`ROWS` 则是按行数计算。选择哪一个取决于业务：“过去 7 个自然日”用 `RANGE` + interval（或补齐后用 `ROWS`）；“最近 7 条记录”用 `ROWS`。

### 14.7.6 时区与时间序列

时间序列查询中最容易出错的是时区：

- `timestamptz` 存储的是 UTC 时间点，显示时按会话时区转换；`date_trunc('day', timestamptz)` 使用的是会话时区，不是业务时区。
- 报表按“北京时间的一天”聚合时，显式写 `(ts AT TIME ZONE 'Asia/Shanghai')::date` 或 `date_trunc('day', ts AT TIME ZONE 'Asia/Shanghai')`，不要依赖服务器默认时区。
- 跨夏令时的地区，按天/周聚合时要确认业务时区规则；`AT TIME ZONE` 对 `timestamptz` 返回本地 `timestamp`，对 `timestamp` 返回 `timestamptz`，方向不要写反。
- `generate_series` 生成时间戳时，步长 `interval '1 day'` 与 `interval '24 hours'` 在夏令时切换日可能不同；按本地日历日生成时，最好用 `date` 类型再转 `timestamp`，或明确使用 UTC。

## 14.8 综合实战：月度经营 KPI

把补齐、聚合、窗口函数组合起来，生成一张月度经营 KPI 表：

```sql
WITH months AS (
    SELECT gs::date AS month_start
    FROM generate_series('2025-01-01'::date, '2025-06-01'::date, interval '1 month') AS gs
),
orders AS (
    SELECT date_trunc('month', ordered_at AT TIME ZONE 'Asia/Shanghai')::date AS month_start,
           count(*) AS order_count,
           sum(amount) AS revenue
    FROM shop.adv_orders
    GROUP BY 1
),
new_users AS (
    SELECT date_trunc('month', signup_date)::date AS month_start,
           count(*) AS new_users
    FROM shop.adv_users
    GROUP BY 1
),
kpi AS (
    SELECT m.month_start,
           coalesce(o.order_count, 0) AS order_count,
           coalesce(o.revenue, 0) AS revenue,
           coalesce(n.new_users, 0) AS new_users
    FROM months m
    LEFT JOIN orders o USING (month_start)
    LEFT JOIN new_users n USING (month_start)
)
SELECT month_start,
       order_count,
       revenue,
       new_users,
       round(sum(revenue) OVER (ORDER BY month_start), 2) AS cumulative_revenue,
       round(100.0 * (revenue - lag(revenue) OVER (ORDER BY month_start))
             / NULLIF(lag(revenue) OVER (ORDER BY month_start), 0), 1) AS mom_pct
FROM kpi
ORDER BY month_start;
```

本机输出：

```text
 month_start | order_count | revenue | new_users | cumulative_revenue | mom_pct 
-------------+-------------+---------+-----------+--------------------+---------
 2025-01-01  |          11 | 3552.50 |         3 |            3552.50 |        
 2025-02-01  |           9 | 6237.50 |         3 |            9790.00 |    75.6
 2025-03-01  |          10 | 5045.00 |         2 |           14835.00 |   -19.1
 2025-04-01  |          10 | 5145.00 |         2 |           19980.00 |     2.0
 2025-05-01  |          11 | 7232.50 |         2 |           27212.50 |    40.6
 2025-06-01  |          10 | 3445.50 |         0 |           30658.00 |   -52.4
(6 rows)
```

这个查询展示了几个重要技巧：

- `months` 提供完整时间轴；即使某个月没有订单，也会保留。
- `orders` 和 `new_users` 各自先聚合到“月份”粒度，再与 `months` 左连接；不要在连接后再 `SUM(amount)`，否则会因一对多连接产生重复计算。
- `cumulative_revenue` 使用 `sum(...) OVER (ORDER BY month_start)` 做累计；默认窗口帧是 `RANGE ... CURRENT ROW`，月份唯一时等价于逐行累计。
- `mom_pct` 使用 `lag(revenue)` 取上月收入，`NULLIF(..., 0)` 避免除零；第一个月没有上月，结果为 NULL。
- 实际报表还应加入：订单数环比、客单价（revenue / order_count）、退款/取消率、按渠道/区域拆分；但核心结构不变：**先定粒度，再聚合，再连接，最后做窗口计算**。

## 14.9 性能与可维护性

高级查询很容易写得“结果正确但很慢”。下面是一些实用建议：

### 14.9.1 CTE 与物化

PostgreSQL 12 起，CTE 默认可以被内联（`NOT MATERIALIZED` 行为），但也支持显式 `MATERIALIZED` 强制物化：

```sql
WITH monthly AS MATERIALIZED (
    SELECT date_trunc('month', ordered_at AT TIME ZONE 'Asia/Shanghai')::date AS month_start,
           sum(amount) AS revenue
    FROM shop.adv_orders
    GROUP BY 1
)
SELECT * FROM monthly ORDER BY month_start;
```

- 如果一个 CTE 被引用多次、且计算昂贵，`MATERIALIZED` 可以避免重复计算；但物化会阻止谓词下推，可能让扫描更多数据。
- 如果 CTE 只是一次性简单过滤，默认内联通常更好；用 `EXPLAIN` 检查 CTE 是否被内联、是否重复扫描。
- 递归 CTE 不受 `MATERIALIZED`/`NOT MATERIALIZED` 影响（递归 CTE 总是物化/迭代执行）；生成日历优先用 `generate_series`，除非需要复杂递归逻辑。

### 14.9.2 窗口函数与排序

窗口函数通常需要按 `PARTITION BY`/`ORDER BY` 排序，可能产生 Sort 或 Incremental Sort。索引 `(category, amount DESC)` 可以帮助 `row_number() OVER (PARTITION BY category ORDER BY amount DESC)` 避免排序，但窗口函数还需要扫描所有行（除非配合过滤/分区裁剪）。如果只需要每组 Top-N 且每组很大，`LATERAL` + 索引 + `LIMIT` 往往更高效；如果需要对全量数据做排名/累计，窗口函数一次扫描更合适。

### 14.9.3 `LATERAL` 与索引

`LATERAL` 子查询如果包含 `WHERE o.category = c.category ORDER BY o.amount DESC LIMIT N`，配合 `(category, amount DESC)` 索引可以变成“每个分类一次索引查找”。如果没有索引，每个分类都会全表扫描，性能可能比一次窗口排序更差。使用前用 `EXPLAIN (ANALYZE, BUFFERS)` 验证，并注意 `LEFT JOIN LATERAL` 与 `CROSS JOIN LATERAL` 的语义差异。

### 14.9.4 减少重复扫描与数据膨胀

- 多个报表查询重复扫描大表时，考虑物化视图（第 12 章）或汇总表；但要有刷新策略和数据新鲜度要求。
- `GROUPING SETS`/`ROLLUP` 一次扫描生成多级小计，比多次 `UNION ALL` 更高效，但结果集行数会增加。
- `FILTER` 在单次聚合中完成多个条件统计，避免多次扫描；但条件很多时 SQL 可读性会下降，可权衡使用 `CASE` 或拆分查询。
- `generate_series` 生成日历后与事实表左连接时，确保事实表的时间列有索引或先按时间范围过滤，避免全表扫描后再连接。
- 深分页/大偏移量 `OFFSET` 会扫描并丢弃大量行；考虑键集分页或基于游标的增量导出。

### 14.9.5 版本与兼容性速查

| 特性 | 起始版本/说明 |
|---|---|
| `LATERAL` | PostgreSQL 9.3 |
| `FILTER` 子句 | PostgreSQL 9.4 |
| `jsonb_object_agg` | PostgreSQL 9.4（JSONB 引入） |
| `GROUPING SETS`/`ROLLUP`/`CUBE`/`GROUPING()` | PostgreSQL 9.5 |
| `date_bin` | PostgreSQL 14 |
| CTE `MATERIALIZED`/`NOT MATERIALIZED` | PostgreSQL 12 |
| `UNIQUE NULLS NOT DISTINCT` | PostgreSQL 15 |
| 窗口函数 `IGNORE NULLS`/`RESPECT NULLS` | PostgreSQL 19 |
| `crosstab()` | `tablefunc` 扩展，不是核心内置函数 |
| `DISTINCT ON` | PostgreSQL 扩展语法（长期支持） |

## 14.10 本章小结

- 高级查询的第一步是明确**输出粒度**；用分阶段 CTE 把“清洗、去重、排名、聚合、补齐”拆开，比一个巨型 SQL 更容易验证。
- 行列转换可以用 `FILTER`/`CASE`（固定列）、`crosstab()`（固定分类）、`jsonb_object_agg`（动态列）和 `VALUES` + `LATERAL`（逆透视）；`GROUPING SETS`/`ROLLUP`/`CUBE` 用于多级小计，`GROUPING()` 区分真实 NULL 与小计 NULL。
- 分组 Top-N 优先考虑 `row_number()`（通用）、`DISTINCT ON`（Top-1）和 `LATERAL` + `LIMIT`（可利用索引）；排序必须有确定性 tie-breaker，并注意 NULL 默认排序。
- 去重要明确去重键和保留规则；`DISTINCT ON`/`row_number()` 用于结果集去重，物理删除要谨慎；反连接优先 `NOT EXISTS`，警惕 `NOT IN` 的 NULL 陷阱。
- 留存分析要固定 cohort、活跃定义和时间窗口；使用 `count(DISTINCT user_id)` 和 `FILTER` 计算各月留存，保留没有活跃的 cohort 成员。
- 漏斗分析必须保证步骤有序、明确时间窗口和分母；`min(step_time) FILTER (...)` 按步骤压缩后逐级判断，是清晰且可扩展的写法。
- 时间序列先补日历再计算；PostgreSQL 19 的 `IGNORE NULLS` 可以直接做 LOCF，旧版本可用 `count(value)` 分组技巧；`date_bin` 适合固定步长分桶；移动平均注意 `ROWS`（行数）与 `RANGE`（时间范围）的区别。
- 性能上关注 CTE 内联/物化、窗口排序、`LATERAL` 索引、重复扫描和时区；所有复杂查询都应在真实数据规模上 `EXPLAIN (ANALYZE, BUFFERS)` 验证。

## 14.11 练习

1. 把 `shop.adv_sales` 按 `region` 透视成 `Q1/Q2/Q3` 三列（每个 region 一行），写出两种写法：`FILTER` 条件聚合和 `crosstab()`；说明 `crosstab()` 源查询为什么必须先聚合。

2. 查询每个 `category` 金额最高的 2 条订单；分别用 `row_number()` 和 `LATERAL` 实现，并说明并列金额时如何保证结果稳定。

3. `shop.adv_dedup` 按 `(user_id, event_type)` 去重保留最新一条；如果要求保留“payload 非空的最新一条”，SQL 应如何修改？

4. 解释为什么 `WHERE user_id NOT IN (SELECT user_id FROM shop.adv_orders WHERE category='图书')` 返回 0 行；给出两种修复方式。

5. 基于 `adv_users` 和 `adv_activity`，计算 2025-01 cohort 的 m0、m1、m2 留存人数和留存率；如果某个用户没有活跃记录，`LEFT JOIN` 和 `INNER JOIN` 的结果差异是什么？

6. 漏斗步骤为 1→2→3→4→5。写出判断用户是否“有序完成第 5 步”的条件；如果要限制“每一步都在第 1 步后 1 小时内完成”，条件如何修改？

7. 用 `generate_series` 补齐 `2025-06-01` 到 `2025-06-15` 的日历，并用 `last_value(...) IGNORE NULLS` 做 LOCF；再写出 PostgreSQL 18 及更早版本的替代写法。

8. 为什么对稀疏日数据直接使用 `avg(revenue) OVER (ORDER BY day ROWS BETWEEN 6 PRECEDING AND CURRENT ROW)` 不是“7 天移动平均”？给出正确做法。

### 练习答案

1. `FILTER` 写法：
   ```sql
   SELECT region,
          sum(amount) FILTER (WHERE quarter = 'Q1') AS q1,
          sum(amount) FILTER (WHERE quarter = 'Q2') AS q2,
          sum(amount) FILTER (WHERE quarter = 'Q3') AS q3
   FROM shop.adv_sales
   GROUP BY region
   ORDER BY region;
   ```
   `crosstab` 写法：
   ```sql
   SELECT * FROM crosstab(
       'SELECT region, quarter, sum(amount) FROM shop.adv_sales GROUP BY 1, 2 ORDER BY 1, 2',
       'SELECT DISTINCT quarter FROM shop.adv_sales ORDER BY 1'
   ) AS ct(region text, q1 numeric, q2 numeric, q3 numeric);
   ```
   `crosstab` 对每个 `(region, quarter)` 单元格只取一行；如果源查询返回多个明细行，它不会自动求和，可能取到任意一行，所以必须先在源查询中 `GROUP BY region, quarter` 聚合并排序。

2. `row_number()` 写法：在 CTE 中按 `PARTITION BY category ORDER BY amount DESC, order_id` 计算 `rn`，外层 `WHERE rn <= 2`。`LATERAL` 写法：对每个分类 `CROSS JOIN LATERAL (SELECT ... WHERE category = c.category ORDER BY amount DESC, order_id LIMIT 2)`。并列金额时加上唯一键 `order_id` 作为最后排序键，保证结果确定；如果业务要保留所有并列，用 `RANK() <= 2` 而不是 `row_number()`。

3. 在 `row_number()` 的 `ORDER BY` 前先用 `CASE WHEN payload IS NOT NULL THEN 0 ELSE 1 END` 把非空排前面，或者先过滤 `WHERE payload IS NOT NULL` 再去重；例如：
   ```text
   row_number() OVER (
       PARTITION BY user_id, event_type
       ORDER BY (payload IS NULL), created_at DESC, id DESC
   ) AS rn
   ```
   `(payload IS NULL)` 在 PostgreSQL 中布尔排序 `false` 在 `true` 前，因此非空优先；同时保留 `created_at DESC, id DESC` 作为时间/tie-breaker。

4. 因为子查询返回了 `user_id IS NULL` 的行，`NOT IN (..., NULL)` 对任何值都返回 UNKNOWN，`WHERE` 过滤后没有行。修复：① 改用 `NOT EXISTS`；② 子查询加 `WHERE user_id IS NOT NULL`。也可以使用 `EXCEPT`，但要注意集合运算的 NULL 语义与业务语义不同。

5. 2025-01 cohort 为 3 个用户；m0 活跃 3 人（100.0%），m1 活跃 2 人（66.7%），m2 活跃 2 人（66.7%）。`LEFT JOIN` 保留没有活跃记录的用户，cohort_size 仍为 3；`INNER JOIN` 会丢掉从未活跃的用户，cohort_size 变小，留存率会被高估。

6. 有序完成第 5 步：`t1 IS NOT NULL AND t2 > t1 AND t3 > t2 AND t4 > t3 AND t5 > t4`。限制每一步都在第 1 步后 1 小时内：在每个步骤条件中加 `AND t2 <= t1 + interval '1 hour'`、`AND t3 <= t1 + interval '1 hour'` 等；如果要限制相邻步骤间隔，改为 `t3 <= t2 + interval '1 hour'` 等。

7. 见 14.7.1 和 14.7.2 的查询；`IGNORE NULLS` 写法使用 `last_value(m.value) IGNORE NULLS OVER (ORDER BY c.metric_date)`；旧版本写法使用 `count(m.value) OVER (ORDER BY c.metric_date)` 生成分组号，再 `max(value) OVER (PARTITION BY grp)`。

8. `ROWS` 按行数计算，稀疏数据中 7 行可能跨 21 天；应先 `generate_series` 补齐日历，用 `LEFT JOIN` 补 0，再用 `RANGE BETWEEN INTERVAL '6 days' PRECEDING AND CURRENT ROW` 或补齐后的 `ROWS` 计算 7 个自然日窗口。

## 14.12 清理

学习完成后可以清理本章示例表：

```sql
DROP TABLE IF EXISTS shop.adv_users, shop.adv_sales, shop.adv_orders,
    shop.adv_funnel, shop.adv_activity, shop.adv_metrics, shop.adv_dedup CASCADE;

-- 验证清理结果（全部应为 NULL）
SELECT to_regclass('shop.adv_users') AS adv_users,
       to_regclass('shop.adv_sales') AS adv_sales,
       to_regclass('shop.adv_orders') AS adv_orders,
       to_regclass('shop.adv_funnel') AS adv_funnel,
       to_regclass('shop.adv_activity') AS adv_activity,
       to_regclass('shop.adv_metrics') AS adv_metrics,
       to_regclass('shop.adv_dedup') AS adv_dedup;
```

> 本章使用了 `tablefunc` 扩展；如果其他章节或应用还需要它，请保留。确认不再需要时，可以执行 `DROP EXTENSION IF EXISTS tablefunc;`。
