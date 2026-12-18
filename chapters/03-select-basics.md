# 第 3 章 SELECT 基础：查询、过滤与排序

## 学习目标

1. 说清一条 `SELECT` 的逻辑执行顺序，知道别名、`WHERE` 和 `ORDER BY` 各自能引用什么。
2. 正确使用比较运算、`BETWEEN`、`IN`、`LIKE` / `ILIKE` 和布尔逻辑。
3. 理解 `NULL` 的三值逻辑，避免 `= NULL`、`NOT IN` 等经典陷阱。
4. 使用 `DISTINCT`、`DISTINCT ON` 和 `ORDER BY` 得到确定结果。
5. 理解 `LIMIT` / `OFFSET` 分页的性能问题，会写键集分页（keyset pagination）。
6. 读懂并写出可维护的 SQL 格式，识别常见语法错误。

## 3.1 SELECT 的语法骨架

一条查询通常由以下子句组成，书写顺序固定：

```sql
SELECT [ALL | DISTINCT [ON (...)]]
    select_list
FROM table_expression
[WHERE condition]
[GROUP BY ...]
[HAVING ...]
[WINDOW ...]
[ORDER BY ...]
[LIMIT ...] [OFFSET ...]
[FETCH FIRST ... ROWS ONLY]
[FOR UPDATE | FOR SHARE ...];
```

本章只覆盖单表的 `SELECT`、`WHERE`、`ORDER BY` 和分页；`GROUP BY` 在第 7 章，窗口函数在第 9 章，连接在第 6 章。

### 3.1.1 逻辑执行顺序

数据库优化器不一定会按字面顺序执行，但**语义**按下面的逻辑阶段求值：

```mermaid
flowchart LR
    A[FROM / JOIN<br/>确定行来源] --> B[WHERE<br/>逐行过滤]
    B --> C[GROUP BY<br/>分组]
    C --> D[HAVING<br/>过滤分组]
    D --> E[WINDOW<br/>计算窗口函数]
    E --> F[SELECT<br/>计算输出列与别名]
    F --> G[DISTINCT<br/>去重]
    G --> H[ORDER BY<br/>排序]
    H --> I[LIMIT / OFFSET<br/>截断]
```

几个直接推论：

- `WHERE` 在 `SELECT` 之前执行，所以**不能**在 `WHERE` 中引用输出列的别名：

  ```sql
  -- 错误：column "total" does not exist
  SELECT price * 1.06 AS total FROM shop.books WHERE total > 100;
  ```

  正确写法是重复表达式，或者用子查询/CTE 包一层：

  ```sql
  SELECT * FROM (
      SELECT book_id, title, round(price * 1.06, 2) AS total
      FROM shop.books
  ) AS b
  WHERE total > 100;
  ```

- `ORDER BY` 在 `SELECT` 之后，通常可以引用输出别名：`ORDER BY total DESC`。
- `GROUP BY` 在 PostgreSQL 中也可以引用输出别名，但标准 SQL 不允许，可移植性差，建议在 `GROUP BY` 中写原始表达式。
- `LIMIT` 在最后执行，所以 `ORDER BY` 决定留下哪些行。

### 3.1.2 最简查询与无表查询

```sql
SELECT 1 AS one, 'hello' AS greeting, 2 + 3 AS five;
```

输出：

```text
 one | greeting | five
-----+----------+------
   1 | hello    |    5
```

`SELECT` 不写 `FROM` 可以计算常量、调用函数、验证表达式。这是 PostgreSQL 和多数 SQL 数据库的合法语法：

```sql
SELECT current_date, current_timestamp, version();
SELECT 'PostgreSQL' || ' 19' AS banner;
SELECT upper('abc'), length('数据库'), substring('PostgreSQL' FROM 1 FOR 4);
```

## 3.2 选择列：投影与表达式

### 3.2.1 列清单与 `*`

```sql
SELECT book_id, title, price FROM shop.books;
SELECT * FROM shop.books;
```

`SELECT *` 在交互探索和数据导入导出时很方便，但在应用代码和视图中应避免：

- 表加列会让结果集列数变化，可能破坏依赖位置索引的代码。
- 不需要的大列（如长 `description`、JSONB）会被读出，浪费 I/O 和网络。
- 视图定义中的 `*` 在创建时展开，之后基表新增列不会自动出现在视图里；这通常是期望行为，但需要明确。

### 3.2.2 列别名与 `AS`

```sql
SELECT
    title AS 书名,
    price AS 定价,
    round(price * 1.06, 2) AS 含税价
FROM shop.books
WHERE price > 80
ORDER BY price DESC
LIMIT 5;
```

输出：

```text
      书名        | 定价   | 含税价
------------------+--------+--------
 深入理解操作系统 | 139.00 | 147.34
 PostgreSQL 内核笔记 | 128.00 | 135.68
 机器学习方法与实践 | 118.00 | 125.08
 Rust 系统编程    | 115.00 | 121.90
 从零构建推荐系统 | 109.00 | 115.54
```

要点：

- 别名中如果包含空格、大写或特殊字符，需要双引号：`AS "Book Title"`。
- 中文别名不加引号也可用，但跨客户端编码时可能出现显示问题；生产查询更推荐英文蛇形别名，展示层再本地化。
- `AS` 可以省略，但建议始终写出，避免 `SELECT price tax` 被误读。

### 3.2.3 表达式与运算符

常用算术运算：`+ - * / %`、幂 `^`、绝对值 `abs()`、取整 `round()`、向上/向下取整 `ceil()` / `floor()`、截断 `trunc()`。

```sql
SELECT
    title,
    price,
    round(price * 0.8, 2) AS sale_price,
    price - cost AS gross_margin,
    round((price - cost) / NULLIF(price, 0) * 100, 1) AS margin_pct
FROM shop.books
WHERE is_active
ORDER BY gross_margin DESC
LIMIT 5;
```

注意 `NULLIF(price, 0)` 防止除零；如果 `price` 为 0，`NULLIF` 返回 `NULL`，整个除法得到 `NULL`，而不是报错。

字符串拼接用 `||`：

```sql
SELECT title || '（' || format || '）' AS display_name FROM shop.books LIMIT 3;
```

`||` 遇到 `NULL` 会返回 `NULL`。需要忽略空值时用 `concat()` 或 `concat_ws()`：

```sql
SELECT concat_ws(' / ', title, subtitle) AS full_title FROM shop.books LIMIT 3;
```

`concat_ws` 会跳过 `NULL` 参数，不会留下多余的分隔符。

## 3.3 WHERE：行级过滤

`WHERE` 接收一个布尔表达式，返回 `true` 的行被保留，`false` 和 `NULL` 的行都被丢弃。

```sql
SELECT book_id, title, price, stock
FROM shop.books
WHERE price >= 50
  AND stock > 0
  AND is_active
ORDER BY price DESC;
```

`WHERE is_active` 等价于 `WHERE is_active = true`，但更简洁；要过滤 `false` 用 `WHERE NOT is_active`。

### 3.3.1 比较运算符

| 运算符 | 含义 |
|---|---|
| `=` | 等于 |
| `<>` 或 `!=` | 不等于 |
| `<`、`>`、`<=`、`>=` | 大小比较 |
| `BETWEEN a AND b` | 闭区间 `a <= x AND x <= b` |
| `IN (...)` | 等于列表中的任意一个 |
| `IS NULL` / `IS NOT NULL` | 空值判断 |
| `IS DISTINCT FROM` / `IS NOT DISTINCT FROM` | NULL 安全的不等/相等比较 |

文本比较受数据库排序规则（collation）影响。示例库使用默认排序规则，中文按字典序比较：

```sql
SELECT title FROM shop.books WHERE title >= 'S' ORDER BY title LIMIT 5;
```

在跨库、跨语言场景中，排序规则差异会影响 `ORDER BY`、`BETWEEN` 和唯一约束，第 19 章会讨论 `COLLATE`。

### 3.3.2 BETWEEN 的边界与时间陷阱

`BETWEEN` 两端都包含：

```sql
SELECT order_no, total_amount
FROM shop.orders
WHERE total_amount BETWEEN 200 AND 300
ORDER BY total_amount
LIMIT 5;
```

输出：

```text
       order_no       | total_amount
----------------------+--------------
 SO202502280007       |       200.00
 SO202610150073       |       203.00
 SO202505200016       |       207.00
 SO202507030019       |       225.00
 SO202505070011       |       238.00
```

对时间戳使用 `BETWEEN` 要非常小心：

```sql
-- 不推荐：只查到 2026-01-31 00:00:00，漏掉当天其余时间
WHERE ordered_at BETWEEN '2026-01-01' AND '2026-01-31';

-- 推荐：左闭右开区间
WHERE ordered_at >= '2026-01-01'
  AND ordered_at <  '2026-02-01';
```

字符串 `'2026-01-31'` 在比较时会隐式转换为 `timestamp`（当天零点）。对 `timestamptz` 还涉及时区转换，使用明确的 `timestamptz` 字面量或 `AT TIME ZONE` 更安全。

### 3.3.3 IN 与 NOT IN

```sql
SELECT order_no, status, total_amount
FROM shop.orders
WHERE status IN ('已付款', '已发货')
ORDER BY ordered_at;
```

`IN` 等价于一组 `OR` 比较：

```sql
WHERE status = '已付款' OR status = '已发货'
```

**`NOT IN` 与 NULL 的陷阱**：

```sql
-- 如果子查询返回任何 NULL，结果永远为空
SELECT * FROM shop.books
WHERE book_id NOT IN (SELECT book_id FROM shop.reviews);
```

如果 `reviews.book_id` 允许 `NULL` 且存在 `NULL`，`x NOT IN (1, 2, NULL)` 等价于 `x <> 1 AND x <> 2 AND x <> NULL`，最后一项是 `NULL`，整个表达式不返回 `true`。`reviews.book_id` 在示例库中是 `NOT NULL`，但这个陷阱在别的表上很常见。安全写法：

- 在子查询中加 `WHERE book_id IS NOT NULL`；
- 用 `NOT EXISTS`（第 8 章）；
- 用集合差 `EXCEPT`（第 14 章）。

另外，列表里直接写 `IN ('a', NULL)` 不会报错，但同样永远无法匹配 `NULL`。

### 3.3.4 LIKE、ILIKE 与正则

`LIKE` 做模式匹配：

- `%` 匹配任意长度（包括零）的字符串。
- `_` 匹配单个字符。
- 默认转义符是反斜杠 `\`；要匹配字面 `%` 或 `_`，写成 `\%`、`\_`，或指定 `ESCAPE`。
- `LIKE` 区分大小写；`ILIKE` 不区分大小写（PostgreSQL 扩展）。
- 在非 C 排序规则下，`ILIKE` 和索引的配合需要 `pg_trgm` 或 `citext` 等方案，第 13、21 章展开。

```sql
SELECT title
FROM shop.books
WHERE title LIKE '%PostgreSQL%'
ORDER BY book_id;
```

输出：

```text
       title
--------------------
 PostgreSQL 内核笔记
```

```sql
-- 不区分大小写
SELECT title FROM shop.books WHERE title ILIKE '%sql%' ORDER BY title;

-- 匹配以 "SQL" 开头的标题
SELECT title FROM shop.books WHERE title LIKE 'SQL%';

-- 匹配第二个字符为 "S" 的四字标题（示例）
SELECT 'xSyz' LIKE '_S__';

-- 转义：查找含下划线的名称
SELECT 'a_b' LIKE 'a\_b' ESCAPE '\';
```

PostgreSQL 还支持：

- `SIMILAR TO`：SQL 标准的正则风格模式，功能弱于 POSIX 正则，使用较少。
- `~`：POSIX 正则匹配，区分大小写。
- `~*`：POSIX 正则匹配，不区分大小写。
- `!~` / `!~*`：反向匹配。

```sql
SELECT title FROM shop.books WHERE title ~ '^PostgreSQL';
SELECT title FROM shop.books WHERE title ~* '(sql|数据库)';
```

正则匹配通常无法直接使用普通 B-tree 索引；数据量大时考虑 `pg_trgm` 的 GIN/GiST 索引或全文检索。

### 3.3.5 布尔逻辑与优先级

`AND` 的优先级高于 `OR`，`NOT` 最高。混合时务必加括号：

```sql
-- 危险：等价于 status = '已完成' OR (status = '已付款' AND total_amount > 300)
WHERE status = '已完成' OR status = '已付款' AND total_amount > 300;

-- 清楚：括号明确意图
WHERE (status = '已完成' OR status = '已付款')
  AND total_amount > 300;
```

## 3.4 NULL：三值逻辑

SQL 使用三值逻辑：`TRUE`、`FALSE`、`UNKNOWN`（通常由 `NULL` 产生）。`NULL` 不是 0，也不是空字符串，它表示“未知”或“不适用”。

### 3.4.1 真值表

`AND`：

| AND | TRUE | FALSE | NULL |
|---|---|---|---|
| TRUE | TRUE | FALSE | NULL |
| FALSE | FALSE | FALSE | FALSE |
| NULL | NULL | FALSE | NULL |

`OR`：

| OR | TRUE | FALSE | NULL |
|---|---|---|---|
| TRUE | TRUE | TRUE | TRUE |
| FALSE | TRUE | FALSE | NULL |
| NULL | TRUE | NULL | NULL |

`NOT`：

| x | NOT x |
|---|---|
| TRUE | FALSE |
| FALSE | TRUE |
| NULL | NULL |

因此：

```sql
SELECT TRUE AND NULL;   -- NULL
SELECT TRUE OR NULL;    -- TRUE
SELECT NOT NULL;        -- NULL
SELECT NULL = NULL;     -- NULL，不是 TRUE
SELECT NULL <> NULL;    -- NULL
```

### 3.4.2 判断空值

必须使用 `IS NULL` / `IS NOT NULL`：

```sql
SELECT order_id, order_no, shipped_at
FROM shop.orders
WHERE shipped_at IS NULL
ORDER BY ordered_at
LIMIT 5;
```

不要写 `= NULL` 或 `<> NULL`；它们永远不产生 `TRUE`。

### 3.4.3 IS DISTINCT FROM

`IS DISTINCT FROM` 把 `NULL` 当作一个普通值比较：

```sql
SELECT 1 IS DISTINCT FROM NULL;        -- true
SELECT NULL IS DISTINCT FROM NULL;     -- false
SELECT 1 IS NOT DISTINCT FROM 1;       -- true
```

真实场景：比较两列，其中任一可能为空。

```sql
SELECT title
FROM shop.books
WHERE rating IS DISTINCT FROM 5.0
ORDER BY book_id;
```

在 `CHECK` 约束和条件更新中，`IS DISTINCT FROM` 比 `<>` 更安全。

### 3.4.4 COALESCE 与 NULLIF

- `COALESCE(a, b, c, ...)` 返回第一个非 `NULL` 参数；全为 `NULL` 时返回 `NULL`。
- `NULLIF(a, b)` 在 `a = b` 时返回 `NULL`，否则返回 `a`。

```sql
SELECT
    title,
    COALESCE(subtitle, '（无副标题）') AS subtitle_display,
    NULLIF(discount_amount, 0) AS actual_discount
FROM shop.books b
LEFT JOIN shop.order_items oi ON oi.book_id = b.book_id
LIMIT 5;
```

（这里用到第 6 章的 `LEFT JOIN`，只作语法预览；实际查询会多行重复，需要加 DISTINCT 或改用标量子查询。）

`COALESCE` 是 SQL 标准函数，等价于 `CASE WHEN a IS NOT NULL THEN a WHEN b IS NOT NULL THEN b ... END`。它是“空值兜底”的首选，类型需要兼容；PostgreSQL 会按类型优先级解析参数类型。

### 3.4.5 NULL 与聚合、排序

- `count(*)` 统计行数；`count(column)` 只统计该列非 `NULL` 的行数。
- `sum`、`avg`、`max`、`min` 忽略 `NULL`；所有值都是 `NULL` 时返回 `NULL`。
- `ORDER BY` 默认：`ASC` 时 `NULLS LAST`，`DESC` 时 `NULLS FIRST`。可以显式写 `NULLS FIRST` 或 `NULLS LAST`。
- `GROUP BY` 将 `NULL` 视为相等的一组（与 `=` 不同）。
- `UNIQUE` 约束默认允许多个 `NULL`（将 `NULL` 视为互不相同），PostgreSQL 15+ 支持 `UNIQUE NULLS NOT DISTINCT`。

```sql
SELECT book_id, title, rating
FROM shop.books
ORDER BY rating DESC NULLS LAST, book_id
LIMIT 5;
```

## 3.5 DISTINCT 与 DISTINCT ON

### 3.5.1 标准 DISTINCT

`DISTINCT` 对**整个选择列表**去重，不是只对第一列去重：

```sql
SELECT DISTINCT city FROM shop.customers ORDER BY city;
```

输出 13 个城市：

```text
上海
北京
南京
厦门
天津
广州
成都
昆明
杭州
武汉
深圳
贵阳
重庆
```

```sql
-- 按“城市 + 会员等级”组合去重
SELECT DISTINCT city, tier
FROM shop.customers
ORDER BY city, tier;
```

`DISTINCT` 无法返回“每个城市一个代表顾客”这种需求；那需要 `DISTINCT ON` 或窗口函数。

### 3.5.2 PostgreSQL 扩展：DISTINCT ON

`DISTINCT ON (表达式...)` 在按指定表达式排序后，只保留每组第一行。要求 `ORDER BY` 以相同的表达式开头，否则结果不确定。

```sql
-- 每个城市消费总额最高的顾客
SELECT DISTINCT ON (c.city)
    c.city, c.customer_id, c.full_name, sum(o.total_amount) AS spent
FROM shop.customers c
JOIN shop.orders o USING (customer_id)
WHERE o.status IN ('已完成', '已发货')
GROUP BY c.city, c.customer_id, c.full_name
ORDER BY c.city, spent DESC, c.customer_id;
```

等价写法是窗口函数 `row_number() OVER (PARTITION BY city ORDER BY spent DESC)`，第 9 章会展开。`DISTINCT ON` 简洁但 PostgreSQL 专有，跨数据库移植性差。

### 3.5.3 去重与性能

`DISTINCT` 通常需要排序或哈希。对大结果集去重时：

- 先 `WHERE` 过滤再 `DISTINCT`，不要先取出全部行再应用层去重。
- 只选择需要的列，避免 `DISTINCT` 因包含大文本/JSONB 而变慢。
- 如果逻辑上应该“每行唯一”，优先用键约束和正确的连接条件，而不是靠 `DISTINCT` 掩盖重复。

## 3.6 ORDER BY 排序

### 3.6.1 排序方向与稳定性

```sql
SELECT book_id, title, price
FROM shop.books
ORDER BY price DESC, book_id;
```

- 默认 `ASC`（升序）。
- `DESC`（降序）。
- `NULLS FIRST` / `NULLS LAST` 显式控制空值位置。
- 可以按表达式或别名排序：`ORDER BY round(price * 1.06, 2)`。
- 可以按列位置排序：`ORDER BY 2 DESC`，但**强烈不推荐**，因为改选择列表会悄悄改排序。

排序不一定稳定：价格相同的行在没有第二个排序键时，相对顺序可能随执行计划、并行度、数据变化而改变。**分页查询必须在最后加上唯一列作为决胜键**，例如 `ORDER BY ordered_at DESC, order_id DESC`。

### 3.6.2 排序规则与中文

文本排序依赖列的排序规则：

```sql
SELECT datname, datcollate, datctype FROM pg_database WHERE datname = current_database();
```

如果数据库使用 `en_US.UTF-8` 或 `C.UTF-8`，中文按 Unicode 码点或区域规则排序。需要中文拼音排序时，可以：

```sql
-- 需要安装 ICU 并确保有对应 collation；以下为示意
SELECT title FROM shop.books ORDER BY title COLLATE "zh-x-icu";
```

可用排序规则通过 `SELECT * FROM pg_collation WHERE collname LIKE '%zh%';` 查看。不要假设每台服务器都安装了相同 ICU collation；可移植做法是在应用层或额外列保存排序键。

## 3.7 LIMIT、OFFSET 与分页

### 3.7.1 基本用法

```sql
-- 第一页，每页 10 条
SELECT order_no, ordered_at, total_amount
FROM shop.orders
ORDER BY ordered_at DESC, order_id DESC
LIMIT 10 OFFSET 0;

-- 第三页
SELECT order_no, ordered_at, total_amount
FROM shop.orders
ORDER BY ordered_at DESC, order_id DESC
LIMIT 10 OFFSET 20;
```

`LIMIT` 和 `OFFSET` 是 PostgreSQL 语法（也广泛被其他数据库支持）。SQL 标准写法是：

```sql
SELECT ...
ORDER BY ...
OFFSET 20 ROWS FETCH FIRST 10 ROWS ONLY;
```

`LIMIT` 后可以写 `ALL` 表示不限制；`OFFSET` 省略时为 0；`OFFSET` 也可以只写数字。

### 3.7.2 OFFSET 分页的问题

`OFFSET 100000 LIMIT 10` 不是“直接跳到第 10 万行”，而是：

1. 按 `ORDER BY` 生成全部有序结果。
2. 丢弃前 100000 行。
3. 返回接下来的 10 行。

翻到后面页码时，数据库仍然要处理前面所有行；深度分页会变慢。同时：

- 翻页期间如果有新订单插入，`OFFSET` 会导致重复或漏行。
- 并发修改会破坏页边界。

### 3.7.3 键集分页

键集分页（keyset pagination，也称 seek 方法）用“上一页最后一行的排序键”作为下一页起点：

```sql
-- 第一页
SELECT order_id, order_no, ordered_at
FROM shop.orders
ORDER BY ordered_at DESC, order_id DESC
LIMIT 10;

-- 假设上一页最后一行为 ordered_at = '2026-10-15 10:00:00+08', order_id = 73
SELECT order_id, order_no, ordered_at
FROM shop.orders
WHERE (ordered_at, order_id) < ('2026-10-15 10:00:00+08'::timestamptz, 73)
ORDER BY ordered_at DESC, order_id DESC
LIMIT 10;
```

行值比较 `(a, b) < (x, y)` 等价于 `a < x OR (a = x AND b < y)`。当 `ORDER BY` 方向混合时，要写成：

```sql
WHERE ordered_at <= '2026-10-15 10:00:00+08'
  AND (ordered_at < '2026-10-15 10:00:00+08' OR order_id < 73)
```

客户端需要保存并传递游标（排序键值）。键集分页的优点是每页代价基本稳定，适合无限滚动和大量数据；缺点是不能直接跳页、需要稳定且唯一的排序键。网页后台“跳到第 N 页”的少量页码场景可以继续用 OFFSET，但对深页应限制或改用键集。

### 3.7.4 索引与排序

如果 `ORDER BY` 列上有匹配索引，数据库可以直接按索引顺序读取，避免排序：

```sql
CREATE INDEX orders_ordered_at_id_idx ON shop.orders (ordered_at DESC, order_id DESC);
```

键集分页的 `WHERE` 条件也能利用该索引快速定位。验证方法见第 13 章的 `EXPLAIN`。

## 3.8 CASE 与条件表达式

`CASE` 有两种形式：

```sql
-- 简单 CASE：只做相等比较
CASE status
    WHEN '已完成' THEN '完成'
    WHEN '已发货' THEN '运输中'
    ELSE '其他'
END

-- 搜索 CASE：每个 WHEN 是独立布尔表达式
CASE
    WHEN rating >= 4.5 THEN '高'
    WHEN rating >= 4.0 THEN '中'
    ELSE '低'
END
```

示例：

```sql
SELECT
    order_no,
    total_amount,
    CASE
        WHEN total_amount >= 300 THEN '大额'
        WHEN total_amount >= 100 THEN '中额'
        ELSE '小额'
    END AS amount_level
FROM shop.orders
WHERE status = '已完成'
ORDER BY total_amount DESC
LIMIT 5;
```

`CASE` 从上到下求值，只返回第一个成立的分支；不要假设所有分支都会计算。由于 PostgreSQL 的计划器可以重排表达式，只有在表达式确实可能因为顺序出错时才需要嵌套 `CASE`（例如先判断 `price <> 0` 再做除法）。

`CASE` 的结果类型是所有 `THEN` / `ELSE` 分支的公共类型；分支类型不一致会报错或发生隐式转换。应用层逻辑如果只是简单映射，也可以放在数据库外，减少 SQL 复杂度。

## 3.9 SQL 书写规范与常见错误

### 3.9.1 标识符与字符串

- **字符串**用单引号：`'PostgreSQL'`。字符串中的单引号写成两个：`'it''s'`。
- **标识符**（表名、列名）不加引号时会被折叠为小写；`"Title"` 是区分大小写的标识符，`Title` 等价于 `title`。建表时坚持小写蛇形，查询时就不用到处加引号。
- 不能把双引号当字符串用：`SELECT "hello"` 会把 `hello` 当作列名，结果是 `column "hello" does not exist`。
- 美元引号可以避免大量转义：

  ```sql
  SELECT $$it's a 'quoted' string$$;
  SELECT $tag$多行字符串，不需要转义 '' $tag$;
  ```

- 注释：`--` 单行注释；`/* ... */` 块注释，可以嵌套（PostgreSQL 支持嵌套块注释）。

### 3.9.2 格式化约定

```sql
SELECT
    b.book_id,
    b.title,
    b.price,
    CASE
        WHEN b.price >= 100 THEN '高价'
        ELSE '普通'
    END AS price_level
FROM shop.books AS b
WHERE b.is_active
  AND b.price > 0
ORDER BY b.price DESC, b.book_id
LIMIT 10;
```

- 关键字大写，标识符小写。
- 每个选择列表项一行，逗号在行尾。
- `FROM` 表起别名（简短有意义），列加别名前缀，尤其是多表连接时避免歧义。
- `WHERE` 每个条件一行，`AND`/`OR` 开头对齐。
- 不要在 SQL 中拼接用户输入；用参数化查询（`$1`、`$2`），第 22 章会演示。

### 3.9.3 常见错误速查

| 错误写法 | 问题 | 正确写法 |
|---|---|---|
| `WHERE price = NULL` | 结果永远为空 | `WHERE price IS NULL` |
| `WHERE NOT rating IN (NULL, 4)` | 三值逻辑导致无结果 | 子查询加 `IS NOT NULL` 或用 `NOT EXISTS` |
| `WHERE total > 100`（`total` 是别名） | 别名在 `WHERE` 不可见 | 重复表达式或子查询 |
| `WHERE date BETWEEN '2026-01-01' AND '2026-01-31'` | 漏掉 1 月 31 日非零点数据 | 用 `>=` 和 `< 下月1日` |
| `SELECT price "P", title FROM ... ORDER BY 1` | 依赖位置排序，改选择列表会出错 | 显式写 `ORDER BY price` |
| `SELECT DISTINCT city, tier` 想按城市去重 | `DISTINCT` 作用于整行 | `DISTINCT ON (city)` 或窗口函数 |
| `LIMIT 10 OFFSET 100000` | 深分页慢且不稳定 | 键集分页 |
| 字符串用双引号 | 被当作标识符 | 字符串用单引号 |
| `SELECT *` 写入视图/应用 | 列变化导致破坏 | 显式列清单 |

## 3.10 本章实践

### 练习 1

从 `shop.books` 查询标题包含“数据库”或“SQL”的书（不区分大小写），输出 `book_id, title, price`，按价格从高到低排序，价格相同按 `book_id` 升序。

参考答案：

```sql
SELECT book_id, title, price
FROM shop.books
WHERE title ~* '(数据库|sql)'
ORDER BY price DESC, book_id;
```

或者用 `ILIKE` 配合 `OR`：

```sql
WHERE title ILIKE '%数据库%' OR title ILIKE '%sql%'
```

注意 `OR` 与 `AND` 组合时要加括号。

### 练习 2

从 `shop.orders` 查询 2026 年 1 月已支付（`paid_at IS NOT NULL`）的订单，输出订单号、支付时间和金额，按支付时间升序。要求边界正确包含 1 月 31 日当天。

参考答案：

```sql
SELECT order_no, paid_at, total_amount
FROM shop.orders
WHERE paid_at >= '2026-01-01 00:00:00+08'
  AND paid_at <  '2026-02-01 00:00:00+08'
ORDER BY paid_at, order_id;
```

### 练习 3

按 `ordered_at DESC, order_id DESC` 实现订单键集分页，每页 5 条。先查询第一页，再把第一页最后一行作为游标查询第二页。验证两页没有重复且没有漏行。

参考答案（游标值以实际查询结果为准）：

```sql
-- 第一页
SELECT order_id, order_no, ordered_at
FROM shop.orders
ORDER BY ordered_at DESC, order_id DESC
LIMIT 5;

-- 第二页：将上面的 last 值替换为实际值
SELECT order_id, order_no, ordered_at
FROM shop.orders
WHERE (ordered_at, order_id) < ('2026-10-20 12:00:00+08'::timestamptz, 80)
ORDER BY ordered_at DESC, order_id DESC
LIMIT 5;
```

### 练习 4

编写一个查询，显示每个订单的订单号、金额和金额等级（`>= 300` 大额，`>= 100` 中额，其余小额）。只查询 `已完成` 和 `已发货` 的订单，按金额降序，金额相同时按订单号升序。

参考答案：

```sql
SELECT
    order_no,
    total_amount,
    CASE
        WHEN total_amount >= 300 THEN '大额'
        WHEN total_amount >= 100 THEN '中额'
        ELSE '小额'
    END AS amount_level
FROM shop.orders
WHERE status IN ('已完成', '已发货')
ORDER BY total_amount DESC, order_no;
```

## 3.11 本章小结

- `SELECT` 的逻辑顺序是 `FROM → WHERE → GROUP BY → HAVING → WINDOW → SELECT → DISTINCT → ORDER BY → LIMIT`；`WHERE` 不能引用 `SELECT` 别名。
- 过滤条件要关注 `NULL` 的三值逻辑：用 `IS NULL`，慎用 `NOT IN`，必要时用 `IS DISTINCT FROM`。
- `BETWEEN` 是闭区间，时间范围推荐用左闭右开。
- `LIKE` 区分大小写，`ILIKE` 不区分；正则用 `~` / `~*`；大表模糊搜索要考虑索引方案。
- `DISTINCT` 作用于整个选择列表；`DISTINCT ON` 是 PostgreSQL 扩展，按指定列取每组第一行。
- 排序必须考虑稳定性；分页查询要有唯一决胜列，深分页用键集分页而不是大 `OFFSET`。
- `CASE` 是 SQL 内条件表达式的标准写法，按从上到下的顺序短路求值。
- SQL 格式、命名和参数化查询是可维护性的基础；不要把用户输入直接拼进 SQL。

下一章进入 PostgreSQL 的数据类型体系：数字、字符、时间、布尔、数组、JSONB、枚举、范围、网络地址和 UUID，理解它们的存储、运算、索引能力与适用场景。
