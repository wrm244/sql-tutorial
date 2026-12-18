# 第 5 章 函数与条件表达式

> **本章运行环境**：PostgreSQL 19。未特别标注的示例已在 PostgreSQL 18.6 上实际执行；`[PG 19]` 表示该语法或函数从 PostgreSQL 19 才开始提供。涉及 `timestamptz` 的输出，如无特别说明，测试会话时区为 `UTC`，因此显示为 `+00`；需要按北京时间查看时，先执行 `SET TIME ZONE 'Asia/Shanghai';`。

本章继续使用 `shop` 示例库。前四章我们主要把 SQL 当作“查询语言”使用；从这一章开始，要把 SQL 当作“表达式语言”使用。同一个业务规则，可以用 `CASE` 写，可以用函数封装，也可以用集合返回函数展开成多行。把这些工具选对，后面的聚合、窗口函数、JSON 和 PL/pgSQL 都会轻松很多。

## 学习目标

完成本章后，你应当能够：

1. 理解 PostgreSQL 函数的调用方式、重载解析和 `search_path` 对函数查找的影响。
2. 区分 `IMMUTABLE`、`STABLE`、`VOLATILE` 三种易变性，并知道它们为什么会影响索引、生成列和执行计划。
3. 熟练使用常用的字符串、数值、日期时间函数，避开浮点舍入、整数除法、时区解析等常见坑。
4. 用 `CASE`、`COALESCE`、`NULLIF`、`GREATEST`、`LEAST` 写出清晰的条件逻辑。
5. 正确理解序列函数与 identity 列的关系，知道序列为什么会产生空洞。
6. 在 `FROM` 中使用 `generate_series`、`unnest` 等集合返回函数，了解 `WITH ORDINALITY` 和 `LATERAL` 的用途。
7. 编写简单的 SQL 用户函数，并为其选择正确的易变性和空值处理方式。

---

## 5.1 函数调用与函数解析

### 5.1.1 基本调用形式

SQL 函数调用看起来和大多数编程语言相似：

```sql
SELECT length('PostgreSQL') AS len,
       upper('PostgreSQL') AS upper,
       round(12.345, 2) AS rounded;
```

```text
len | upper      | rounded
----+------------+---------
10  | POSTGRESQL |   12.35
```

函数可以出现在 `SELECT` 列表、`WHERE`、`ORDER BY`、`GROUP BY`、`HAVING`、`JOIN ON`、默认值、检查约束、生成列和索引表达式中。只要该位置要求一个标量表达式，就基本可以调用函数。

PostgreSQL 还支持两种特殊调用写法。

**命名参数**：使用 `=>` 指定参数名。参数名来自函数定义，而不是调用者随意起的名字。内置 C 函数很多没有暴露参数名，因此命名参数最常用于用户自定义函数和部分内置函数：

```sql
SELECT make_interval(days => 10, hours => 2) AS span;
-- 10 days 02:00:00
```

**SQL 标准风格参数**：`substring`、`trim`、`position`、`extract` 等有专用语法：

```sql
SELECT substring('PostgreSQL' FROM 1 FOR 4) AS s1,
       trim(both 'x' from 'xxabxx') AS s2,
       position('SQL' in 'PostgreSQL') AS s3,
       extract(year from date '2026-05-18') AS s4;
```

```text
s1 | s2 | s3 | s4
----+----+----+------
Post| ab |  8 | 2026
```

`substring('abc', 1, 2)` 与 `substring('abc' FROM 1 FOR 2)` 等价；`position('a' in 'banana')` 与 `strpos('banana', 'a')` 等价。选择你更喜欢的一种即可，但在同一个项目里应保持一致。

### 5.1.2 函数重载与类型解析

PostgreSQL 允许同名函数有多个参数类型不同的版本。例如 `round` 同时有 `round(numeric)`、`round(double precision)`，以及带小数位参数的 `round(numeric, integer)`。调用时，PostgreSQL 根据参数类型和隐式转换规则选择最合适的一个。

```sql
SELECT round(12.5) AS a,                  -- numeric，结果 13
       round(12.5::numeric, 0) AS b,      -- 13
       round(12.5::float8) AS c;          -- double precision，结果 13
```

注意，**`round(double precision, integer)` 并不存在**：

```sql
SELECT round(12.345::float8, 2);
-- ERROR: function round(double precision, integer) does not exist
```

如果确实需要对浮点数保留两位小数，应先转换为 `numeric`：

```sql
SELECT round(12.345::float8::numeric, 2) AS rounded;  -- 12.35
```

但更根本的建议是：金额、数量、税率等需要精确小数的数据，从一开始就使用 `numeric`，不要用 `float8`。

### 5.1.3 `search_path` 与 schema 限定

不带 schema 的函数名，会按照 `search_path` 的顺序查找。示例库把业务对象放在 `shop` schema 中，因此书中的函数调用通常写成 `shop.price_band(...)`。在生产环境中，显式限定 schema 可以避免同名函数被意外遮蔽；如果只依赖 `search_path`，不同的会话设置可能导致调用了不同的函数。

```sql
-- 显式限定，推荐用于跨 schema 的公共函数
SELECT pg_catalog.length('PostgreSQL');
```

查看某个函数是否存在、参数和返回类型：

```text
\df shop.price_band
\df+ shop.price_band
```

也可以用系统目录 `pg_proc` 查询：

```sql
SELECT proname, pg_get_function_identity_arguments(oid) AS args,
       prorettype::regtype AS returns
FROM pg_proc
WHERE proname = 'price_band';
```

---

## 5.2 函数易变性：`IMMUTABLE`、`STABLE`、`VOLATILE`

PostgreSQL 要求每个函数声明自己有多“稳定”。这不是文档标签，而是优化器和索引机制会真正依赖的契约。

| 易变性 | 含义 | 典型函数 | 能否用于索引表达式/生成列 |
| --- | --- | --- | --- |
| `IMMUTABLE` | 只要参数相同，任何时候结果都相同，且不读取数据库状态 | `length(text)`、`round(numeric)`、`md5(text)`、`lower(text)` | 可以 |
| `STABLE` | 同一条语句执行期间结果不变，但跨语句可能变化 | `now()`、`current_date`、`date_trunc('day', timestamptz)`、`current_setting()` | 不可以 |
| `VOLATILE` | 每次调用都可能不同，可能修改数据库状态 | `random()`、`clock_timestamp()`、`nextval()`、`setval()` | 不可以 |

为什么这个区分重要？

1. **索引表达式和生成列只接受 `IMMUTABLE` 函数。** 因为索引一旦建立，查询时就假定同样的输入总能得到同样的值。如果一个“看起来一样”的函数读取了当前时间或会话时区，索引内容会过期。
2. **优化器会折叠常量表达式。** `WHERE created_at >= now() - interval '7 days'` 中的 `now()` 是 `STABLE`，在一条语句内只算一次，适合做范围查询；`clock_timestamp()` 是 `VOLATILE`，不能像常量一样被提前计算。
3. **错误声明会损坏数据一致性。** 把读取当前时间的函数声明成 `IMMUTABLE`，然后用于生成列或唯一索引，短期内可能“能跑”，一旦时区、日期或配置变化，索引和真实数据就会不一致。

一个常见的时区陷阱：

```sql
-- 错误：date_trunc('day', timestamptz) 依赖于会话时区，是 STABLE
CREATE INDEX ON shop.orders (date_trunc('day', ordered_at));
-- ERROR: functions in index expression must be marked IMMUTABLE
```

如果业务确实要按 UTC 日期建索引，可以先把时间戳转换成不随会话时区的 `timestamp`，再应用 `date_trunc`：

```sql
CREATE INDEX ON shop.orders (date_trunc('day', ordered_at AT TIME ZONE 'UTC'));
```

`ordered_at AT TIME ZONE 'UTC'` 把 `timestamptz` 变成表示 UTC 墙上时间的 `timestamp`，结果不再依赖会话时区；外层 `date_trunc` 因此可以作为 `IMMUTABLE` 表达式的一部分用于索引。这里先把表达式拆开理解，第 13 章还会专门讨论表达式索引。

再看几个“看起来像同一类”但实际上不同的函数：

```sql
SELECT now()              AS transaction_start,
       statement_timestamp() AS statement_start,
       clock_timestamp()  AS real_time;
```

- `now()` 和 `transaction_timestamp()` 是同一个东西：当前**事务**开始的时间。一个事务里有十条语句，它们拿到的 `now()` 完全相同。
- `statement_timestamp()` 是当前**语句**开始的时间，同一事务的不同语句可能不同。
- `clock_timestamp()` 是调用那一刻的真实时间，每次调用都可能不同。

因此记录“这个事务从什么时候开始”用 `now()`；测量一段 SQL 的真实耗时用 `clock_timestamp()`；在同一个事务里反复 `now()` 不会得到随时间前进的值，不要拿它做循环计时器。

---

## 5.3 字符串函数

PostgreSQL 的字符串函数非常完整。下面按使用频率分组介绍，所有示例都可以直接在 `pgbook` 中运行。

### 5.3.1 长度、大小写与空白处理

| 函数 | 说明 |
| --- | --- |
| `length(text)` / `char_length(text)` | 字符数，不是字节数 |
| `octet_length(text)` | 字节数（UTF-8 下一个汉字通常占 3 字节） |
| `bit_length(text)` | 位数 |
| `lower(text)` / `upper(text)` | 转小写/大写，受数据库 locale 影响 |
| `initcap(text)` | 每个单词首字母大写，其余小写 |
| `btrim(s)` / `ltrim(s)` / `rtrim(s)` | 去掉两端/左端/右端的空白 |
| `btrim(s, chars)` / `ltrim(s, chars)` / `rtrim(s, chars)` | 去掉指定的字符集合，而不是一个子串 |
| `trim(both/leading/trailing 'x' from s)` | SQL 标准写法 |

```sql
SELECT title,
       char_length(title) AS chars,
       octet_length(title) AS bytes
FROM shop.books
ORDER BY book_id
LIMIT 4;
```

```text
title            | chars | bytes
-----------------+-------+-------
SQL 进阶之路      |     8 |    16
PostgreSQL 内核笔记|    15 |    23
数据库设计实战    |     7 |    21
从零构建推荐系统  |     8 |    24
```

`char_length` 和 `octet_length` 的区别在文本处理、截断字段和估算存储时非常重要。`varchar(200)` 限制的是字符数（PostgreSQL 的 `varchar(n)` 按字符计），但索引和存储大小仍受实际字节数影响。

`trim` 的第二个参数是“字符集合”，不是要匹配的前缀字符串：

```sql
SELECT trim(leading '0' from '000123') AS a,
       trim(trailing 'x' from 'abxx') AS b,
       trim(both 'xy' from 'xyabxy') AS c;
```

```text
a  | b  | c
---+----+----
123| ab | ab
```

`trim(both 'xy' from 'xyabxy')` 会从两端不断删去 `x` 或 `y` 中的任意一个，直到遇到其他字符，所以结果是 `ab`。如果只是想删除固定前缀，使用 `regexp_replace` 或 `substring` 会更精确。

另外，`char(n)`（内部类型名 `bpchar`）会用空格补齐到固定长度，计算长度时会忽略尾部补位空格：

```sql
SELECT length('a'::char(5)) AS len_char,
       length('a'::char(5) || 'b') AS len_concat;
-- 1 | 2
```

### 5.3.2 截取、定位与拼接

| 函数/写法 | 说明 |
| --- | --- |
| `left(s, n)` / `right(s, n)` | 取左/右 `n` 个字符 |
| `substr(s, start, count)` | 从 `start` 开始取 `count` 个字符；下标从 1 开始 |
| `substring(s from start for count)` | 同上，SQL 标准风格 |
| `strpos(s, sub)` / `position(sub in s)` | 返回首次出现的位置，找不到返回 0 |
| `starts_with(s, prefix)` | 是否以指定前缀开头 |
| `replace(s, from, to)` | 替换所有匹配子串 |
| `translate(s, from, to)` | 按字符一一映射替换 |
| `reverse(s)` | 反转字符串 |
| `repeat(s, n)` | 重复 `n` 次 |
| `lpad(s, len, fill)` / `rpad(s, len, fill)` | 左/右填充到指定长度 |
| `concat(...)` | 忽略 NULL 的拼接 |
| `concat_ws(sep, ...)` | 用分隔符拼接，自动跳过 NULL |
| `\|\|` | NULL 传播的拼接运算符 |

```sql
SELECT title,
       left(title, 4) AS left4,
       right(title, 2) AS right2,
       char_length(title) AS len
FROM shop.books
ORDER BY book_id
LIMIT 4;
```

```text
title             | left4  | right2 | len
------------------+--------+--------+-----
SQL 进阶之路       | SQL    | 之路   |   8
PostgreSQL 内核笔记| Post   | 笔记   |  15
数据库设计实战     | 数据库 | 实战   |   7
从零构建推荐系统   | 从零构建| 系统   |   8
```

注意 `left('SQL 进阶之路', 4)` 的结果是 `'SQL '`，包含空格；字符截取不会自动去除空白。

`lpad` 和 `rpad` 的一个容易忽略的行为是：**如果原字符串长度超过目标长度，会被截断**：

```sql
SELECT lpad('7', 3, '0') AS a,
       rpad('a', 4, '-') AS b,
       lpad('abcdef', 3) AS c;
-- 007 | a--- | abc
```

拼接时最重要的区别是 NULL 的处理：

```sql
SELECT concat('PostgreSQL', NULL, ' 19') AS c1,
       'PostgreSQL' || NULL AS c2,
       concat_ws('-', '2026', NULL, '01', '15') AS c3;
```

```text
c1                | c2 | c3
------------------+----+-----------
PostgreSQL 19     |    | 2026-01-15
```

- `concat` 把 NULL 当作空串，适合拼接可选的“片段”。
- `||` 只要有一个操作数为 NULL，结果就是 NULL，适合要求“任何字段缺失就不拼接”的场景。
- `concat_ws` 用第一个参数作为分隔符，跳过 NULL。注意它不会跳过空串 `''`，空串仍会产生连续分隔符。

### 5.3.3 拆分与数组互转

```sql
SELECT split_part('2026-01-15', '-', 2) AS month,
       string_to_array('a,b,c', ',') AS arr,
       array_to_string(ARRAY['a', 'b', 'c'], ' | ') AS joined;
```

```text
month | arr     | joined
------+---------+---------
01    | {a,b,c} | a | b | c
```

- `split_part(s, delimiter, n)` 取第 `n` 段；`n` 从 1 开始。如果 `n` 超出段数，返回空串。
- `string_to_array` 的第二个参数是分隔符字符串；分隔符为 NULL 时，整个字符串作为一个元素。
- `array_to_string` 的第三个参数用于表示 NULL 元素；不指定时 NULL 元素会被忽略。

把数组展开成多行会在 5.7 节用 `unnest` 介绍。

### 5.3.4 正则表达式

PostgreSQL 内置 POSIX 正则表达式。常用匹配运算符：

| 运算符 | 含义 |
| --- | --- |
| `~` | 匹配正则，区分大小写 |
| `~*` | 匹配正则，不区分大小写 |
| `!~` / `!~*` | 不匹配 |
| `regexp_match(s, pattern)` | 返回第一个匹配的捕获组数组，未匹配返回 NULL |
| `regexp_matches(s, pattern, flags)` | 集合返回函数，返回所有匹配（需要 `'g'` 才返回多处匹配） |
| `regexp_replace(s, pattern, replacement, flags)` | 替换匹配；`'g'` 表示替换所有匹配 |
| `regexp_split_to_array(s, pattern)` | 按正则拆分为数组 |
| `regexp_split_to_table(s, pattern)` | 按正则拆分为多行 |
| `substring(s from pattern)` | 返回正则第一个捕获组；没有捕获组时返回匹配部分 |

```sql
SELECT 'order-2026-001' ~ '^order-[0-9]{4}-[0-9]{3}$' AS is_valid;
```

```text
is_valid
--------
t
```

```sql
SELECT regexp_match('order-2026-001', '^([a-z]+)-([0-9]{4})-([0-9]{3})$') AS parts;
-- {order,2026,001}
```

```sql
SELECT regexp_replace('a1b2c3', '[0-9]', 'X', 'g') AS replaced,
       regexp_split_to_array('a1b22c', '[0-9]+') AS parts;
```

```text
replaced | parts
---------+---------
aXbXcX   | {a,b,c}
```

注意 `regexp_match` 只返回**第一个**匹配；如果要找出字符串中所有匹配，需要 `regexp_matches(..., 'g')`，而且它是集合返回函数，用完会得到多行，不能直接在普通标量位置期待一个数组：

```sql
SELECT m AS match
FROM regexp_matches('a1 b2 c3', '([a-z])([0-9])', 'g') AS m;
```

```text
match
-------
{a,1}
{b,2}
{c,3}
```

`regexp_replace` 的替换串支持 `\1`、`\2` 等反向引用。下面把邮箱脱敏：

```sql
SELECT email,
       regexp_replace(email, '^(.).*@', '\1***@') AS masked
FROM shop.customers
ORDER BY customer_id
LIMIT 3;
```

```text
email              | masked
-------------------+----------------
chenyu@example.com | c***@example.com
liuyang@example.com| l***@example.com
wangmin@example.com| w***@example.com
```

正则表达式功能强大，但要注意：

1. 正则默认是“部分匹配”，`~ 'SQL'` 只要包含 `SQL` 就为真；要匹配整个字符串，用 `^` 和 `$` 锚定。
2. 用户输入的文本如果直接拼进正则，可能造成性能问题（灾难性回溯）或匹配语义被改变。需要匹配字面量时，先转义特殊字符，不要直接拼接。
3. 对大量文本做复杂正则通常比 `LIKE`、`position` 慢。能用简单字符串函数表达的，优先用简单函数。
4. 国际化文本的大小写折叠、排序规则与 locale 有关。需要大小写不敏感的唯一约束时，考虑 `citext` 扩展或 `lower(column)` 表达式索引。

### 5.3.5 `format` 与标识符/字面量引用

拼接 SQL 字符串时，最容易犯的错误是直接拼接用户输入，导致 SQL 注入。PostgreSQL 提供 `format` 和引用函数：

| 格式符 | 含义 |
| --- | --- |
| `%s` | 按普通字符串格式化 |
| `%I` | 按 SQL 标识符格式化，必要时加双引号并转义 |
| `%L` | 按 SQL 字面量格式化，必要时加单引号并转义 |
| `%%` | 输出一个百分号 |

```sql
SELECT format('SELECT * FROM %I.%I WHERE title = %L', 'shop', 'books', 'O''Reilly') AS sql;
-- SELECT * FROM shop.books WHERE title = 'O''Reilly'
```

`quote_ident(text)` 等价于 `format('%I', ...)`，`quote_literal(text)` 对字面量加引号，`quote_nullable(text)` 则对 NULL 返回字符串 `NULL`。这些函数适合构造动态 SQL 的标识符和值，但不要把它们当成“可以拼接任意 SQL 片段”的许可：能使用参数绑定的地方，优先使用参数绑定（`PREPARE`、PL/pgSQL 的 `EXECUTE ... USING`、应用驱动的参数化查询）。

---

## 5.4 数值函数

### 5.4.1 运算符与除法

| 运算符 | 含义 | 示例 | 结果 |
| --- | --- | --- | --- |
| `+` `-` `*` | 加、减、乘 | `2 + 3 * 4` | `14` |
| `/` | 除法 | `5 / 2` | `2`（整数除法） |
| `%` | 取余 | `17 % 5` | `2` |
| `^` | 幂 | `2 ^ 10` | `1024` |

整数除法会截断小数部分，而且结果的类型由操作数决定：

```sql
SELECT 5 / 2 AS int_div,          -- 2
       5.0 / 2 AS num_div,        -- 2.5000000000000000
       5::numeric / 2 AS num_div2,-- 2.5000000000000000
       -5 / 2 AS neg_div,         -- -2
       -5 % 2 AS neg_mod;         -- -1
```

注意 `^` 运算符在 PostgreSQL 中返回 `double precision`（浮点），而 `power(numeric, numeric)` 可以返回 `numeric`。对精度敏感的计算，不要依赖 `^`：

```sql
SELECT pg_typeof(2 ^ 10) AS op_type,
       pg_typeof(2::numeric ^ 10) AS numeric_op_type,
       pg_typeof(power(2::numeric, 10)) AS power_type;
-- double precision | numeric | numeric
```

整数还有范围限制。`integer` 最大值为 2147483647，加一就会溢出：

```sql
SELECT 2147483647 + 1;
-- ERROR: integer out of range
```

需要更大范围时使用 `bigint`，需要任意精度时使用 `numeric`。`bigint` 也不是无限的，极端情况下仍应使用 `numeric` 或拆字段存储。

### 5.4.2 常用数学函数

| 函数 | 说明 |
| --- | --- |
| `abs(x)` | 绝对值 |
| `ceil(x)` / `ceiling(x)` | 向上取整 |
| `floor(x)` | 向下取整 |
| `round(x)` | 四舍五入到整数 |
| `round(x, n)` | 四舍五入到 `n` 位小数（仅 `numeric` 版本） |
| `trunc(x)` / `trunc(x, n)` | 截断到整数/`n` 位小数 |
| `mod(x, y)` | 取余 |
| `power(a, b)` | 幂 |
| `sqrt(x)` | 平方根 |
| `exp(x)` / `ln(x)` / `log(x)` | 指数、自然对数、以 10 为底的对数 |
| `sin(x)` / `cos(x)` / `tan(x)` | 三角函数，参数为弧度 |
| `degrees(x)` / `radians(x)` | 角度与弧度转换 |
| `pi()` | 圆周率 |
| `sign(x)` | 符号：-1、0 或 1 |
| `random()` | `[0, 1)` 之间的随机 `double precision` |
| `setseed(x)` | 设置当前会话的随机种子 |

```sql
SELECT title, price,
       round(price) AS r0,
       round(price, 1) AS r1,
       trunc(price, 1) AS t1
FROM shop.books
ORDER BY price DESC
LIMIT 3;
```

```text
title                | price  | r0  | r1   | t1
---------------------+--------+-----+------+-----
深入理解操作系统      | 139.00 | 139 | 139.0| 139.0
PostgreSQL 内核笔记   | 128.00 | 128 | 128.0| 128.0
机器学习方法与实践    | 118.00 | 118 | 118.0| 118.0
```

`round` 对 `numeric` 的舍入规则是“远离零”：

```sql
SELECT round(12.5::numeric) AS a,   -- 13
       round(-12.5::numeric) AS b,  -- -13
       round(12.345::numeric, 2) AS c, -- 12.35
       trunc(12.345::numeric, 2) AS d; -- 12.34
```

而浮点数在二进制中通常无法精确表示十进制小数，所以对 `float8` 做舍入时结果可能和直觉不同：

```sql
SELECT round(12.345::float8) AS a,               -- 12
       round(12.345::float8::numeric, 2) AS b;   -- 12.35
```

`12.345::float8` 的实际存储值略小于 12.345，所以舍入到整数得到 12。再次强调：**金额、税额、库存数量等使用 `numeric`**，`float8` 适用于科学计算、统计和机器学习。

### 5.4.3 `greatest`、`least` 与 NULL

`greatest` 返回参数中最大的值，`least` 返回最小值。PostgreSQL 的行为是：**忽略 NULL，只有所有参数都为 NULL 时才返回 NULL**。这与 SQL 标准以及其他一些数据库不同，移植代码时要特别小心。

```sql
SELECT greatest(1, NULL, 3) AS g,
       least(1, NULL, 3) AS l,
       greatest(NULL, NULL) AS all_null;
```

```text
g | l | all_null
--+---+---------
3 | 1 |
```

如果业务要求“只要有一个 NULL 结果就为 NULL”，不能直接用 `greatest`/`least`，需要加 `CASE` 判断：

```sql
SELECT CASE WHEN a IS NULL OR b IS NULL THEN NULL
            ELSE greatest(a, b)
       END AS safe_greatest
FROM (VALUES (1, 3), (NULL, 3)) AS t(a, b);
```

### 5.4.4 随机数与可复现实验

`random()` 是 `VOLATILE` 函数，每次调用都会产生新值，并且不是密码学安全随机数。不要用它生成密码、令牌、会话 ID 或安全相关的验证码；这些场景使用 `gen_random_uuid()`（PostgreSQL 13+ 内置）或密码学安全的扩展/应用库。

```sql
SELECT random() AS r;
-- 每次运行结果不同，例如 0.4584014144509956
```

用 `setseed` 可以固定当前会话的伪随机序列，便于测试复现：

```sql
SELECT setseed(0.5);
SELECT random();  -- 在相同会话、相同调用顺序下可复现
```

如果要随机抽取 N 行，常见写法是 `ORDER BY random() LIMIT N`。它会对全表计算随机数并排序，大表上代价很高；生产环境应考虑 TABLESAMPLE（第 14 章）或在应用层按主键随机抽样。

### 5.4.5 数值格式化

`to_char` 可以把数值格式化成带千分位、货币符号或固定小数位的文本：

```sql
SELECT to_char(12345.678, 'FM99,999.00') AS a,
       to_char(-1234.5, 'FM999,999.00') AS b,
       to_number('1,234.5', '999,999.00') AS c;
```

```text
a         | b          | c
----------+------------+--------
12,345.68 | -1,234.50  | 1234.5
```

- `FM` 去掉格式模板中的前导空格。不加 `FM` 时，`to_char` 通常会用空格补齐到模板宽度，这会让文本比较和导出结果出现意外空格。
- `9` 表示可选数字位（没有数字时用空格），`0` 表示必须数字位（没有数字时补 0）。
- `,`、`.` 的具体含义受 `lc_numeric` 影响；在中文或英文环境下通常分别是千分位和小数点，但在某些 locale 下可能不同。跨系统交换数据时，不要依赖 `to_char` 做机器解析，JSON 或原始 `numeric` 更可靠。

`to_number` 是 `to_char` 的逆操作，但格式不匹配时可能得到 NULL 或报错。解析外部数据时，建议先用明确格式验证，再转换类型。

---

## 5.5 日期时间函数

日期时间在第 4 章已经介绍了类型基础，这一节重点放在函数和常见计算上。为避免混淆，先记住三条规则：

1. `now()`、`current_date` 等是**事务开始时间**，同一条事务内保持不变。
2. `timestamptz` 存储的是时间点（UTC 瞬时），显示时受会话 `TimeZone` 影响；`timestamp` 存储的是没有时区的“墙上时间”。
3. `AT TIME ZONE` 在两个方向上的含义不同：`timestamptz AT TIME ZONE zone` 得到该时区的墙上时间（`timestamp`）；`timestamp AT TIME ZONE zone` 按该时区解释墙上时间，得到 `timestamptz`。

### 5.5.1 当前时间函数

| 函数 | 返回类型 | 含义 |
| --- | --- | --- |
| `now()` / `transaction_timestamp()` | `timestamptz` | 事务开始时间 |
| `statement_timestamp()` | `timestamptz` | 当前语句开始时间 |
| `clock_timestamp()` | `timestamptz` | 调用时的真实时间 |
| `current_date` | `date` | 当前日期（事务开始） |
| `current_time` | `timetz` | 当前时间（事务开始） |
| `current_timestamp` | `timestamptz` | 当前时间戳（事务开始） |
| `localtimestamp` | `timestamp` | 当前本地时间戳（事务开始） |

再强调一次：在同一个事务中反复调用 `now()` 不会得到递增的值。需要真实耗时或高频时间戳时，使用 `clock_timestamp()`：

```sql
SELECT now() AS txn_time,
       clock_timestamp() AS real_time;
```

如果需要计算一条 SQL 真正执行了多久，可以在应用层或 `EXPLAIN (ANALYZE)` 中测量，不要依赖 `now()` 的差值。

### 5.5.2 日期时间算术

`date`、`timestamp`、`timestamptz` 可以和 `interval` 做加减；`date - date` 返回整数天数；`timestamp - timestamp` 返回 `interval`。

```sql
SELECT date '2026-01-31' + interval '1 month' AS a,
       date '2026-01-31' + 30 AS b,
       date '2026-03-01' - date '2026-02-01' AS c;
```

```text
a                      | b          | c
-----------------------+------------+--
2026-02-28 00:00:00    | 2026-03-02 | 28
```

关于月份加减，PostgreSQL 的行为符合“先加到目标月份，再处理月末溢出”：1 月 31 日加一个月得到 2 月 28 日（非闰年）。如果业务需要“加 30 天”，用 `interval '30 days'` 或直接加整数 30，不要用 `interval '1 month'` 混为一谈。

`age` 计算两个日期/时间之间的“人类可读”间隔：

```sql
SELECT age(date '2026-12-18', date '1990-04-12') AS age1,
       date '2026-12-18' - date '1990-04-12' AS days;
```

```text
age1                | days
--------------------+-------
36 years 8 mons 6 days | 13399
```

在查询客户年龄时：

```sql
SELECT full_name, birthday,
       extract(year FROM age(date '2026-12-18', birthday)) AS age_years
FROM shop.customers
ORDER BY customer_id
LIMIT 5;
```

```text
full_name | birthday   | age_years
----------+------------+----------
陈雨      | 1990-04-12 |        36
刘洋      | 1987-09-23 |        39
王敏      | 1995-12-01 |        31
赵磊      | 1984-06-30 |        42
孙妍      | 1992-02-17 |        34
```

注意 `age(timestamp)` 单参数版本是相对于 `current_date` 的，而 `age(a, b)` 是 `a - b`。需要稳定的年度年龄时，建议把“截止日期”作为显式参数传入，避免查询结果随运行日期变化。

### 5.5.3 截断、提取与分桶

`date_trunc` 把时间截断到指定精度。对于 `timestamptz`，**截断结果依赖会话时区**；可以给第三个参数指定时区（PostgreSQL 12+ 的 `date_trunc(field, timestamptz, time_zone)`）：

```sql
SET TIME ZONE 'Asia/Shanghai';

SELECT date_trunc('day', timestamptz '2026-05-18 14:37:00+08') AS day_sh,
       date_trunc('day', timestamptz '2026-05-18 14:37:00+08', 'UTC') AS day_utc;
```

```text
day_sh                 | day_utc
-----------------------+-----------------------
2026-05-18 00:00:00+08| 2026-05-18 08:00:00+08
```

第二条语句指定了 UTC，所以截断到 UTC 的 00:00，也就是北京时间的 08:00。如果没有第三个参数，`date_trunc` 使用会话时区，这也是它被标记为 `STABLE` 而不是 `IMMUTABLE` 的原因。

`extract` 提取字段：

```sql
SELECT extract(year FROM date '2026-05-18') AS y,
       extract(month FROM date '2026-05-18') AS m,
       extract(dow FROM date '2026-05-18') AS dow,
       extract(isodow FROM date '2026-05-18') AS isodow,
       extract(epoch FROM timestamptz '2026-01-01 00:00:00+00') AS epoch;
```

```text
y    | m | dow | isodow | epoch
-----+---+-----+--------+-----------
2026 | 5 |   1 |      1 | 1767225600
```

- `dow`：星期天为 0，星期一为 1，星期六为 6。
- `isodow`：ISO 星期，星期一为 1，星期天为 7。
- `epoch`：从 1970-01-01 00:00:00 UTC 起的秒数（`timestamptz` 版本）。
- 自 PostgreSQL 14 起，`extract` 返回 `numeric`；旧版本返回 `double precision`。需要整数结果时显式加 `::int`，需要浮点计算时注意类型。

`date_part` 是 `extract` 的旧接口，返回 `double precision`；新代码优先使用 `extract`。

`date_bin` 把时间戳分到固定宽度的桶中，常用于每 5 分钟、每 15 分钟的指标聚合（PostgreSQL 14+）：

```sql
SELECT date_bin(interval '15 minutes',
                timestamptz '2026-05-18 14:37:00+08',
                timestamptz '2026-05-18 00:00:00+08') AS bucket;
-- 2026-05-18 14:30:00+08
```

第三个参数是桶的起点（origin）。`date_bin` 的步长不能包含月份，因为月份长度不固定；按月分桶请使用 `date_trunc('month', ...)`。

### 5.5.4 格式化与解析

`to_char` 用于把日期时间格式化成文本，`to_date`、`to_timestamp` 用于解析文本。

```sql
SELECT to_char(timestamptz '2026-05-18 14:37:00+08',
               'YYYY-MM-DD HH24:MI:SS TZ') AS formatted,
       to_date('2026-05-18', 'YYYY-MM-DD') AS d,
       to_timestamp('2026-05-18 14:37', 'YYYY-MM-DD HH24:MI') AS ts;
```

```text
formatted                  | d          | ts
---------------------------+------------+------------------------
2026-05-18 14:37:00 CST    | 2026-05-18 | 2026-05-18 14:37:00+08
```

- `HH24` 是 24 小时制，`HH12` 是 12 小时制；`MI` 是分钟，`SS` 是秒。
- `TZ` 显示时区缩写，可能因平台和时区数据库版本显示为 `CST`、`UTC` 等，不如数字偏移稳定。需要机器可解析的格式时，优先用 ISO 8601（`to_char(..., 'YYYY-MM-DD"T"HH24:MI:SSOF')`）或直接在应用层使用驱动返回的时间对象。
- 解析时不要使用有歧义的格式（例如 `01/02/2026`），应使用 `YYYY-MM-DD`、`YYYYMMDD` 等明确格式。`to_timestamp` 解析没有时区信息的字符串时，会按会话时区解释。
- `to_date`、`to_timestamp` 对越界日期（例如 `2026-02-30`）会直接报错 `date/time field value out of range`，不会自动顺延；解析用户输入前仍应校验格式和范围。

### 5.5.5 时区转换

```sql
SELECT timestamptz '2026-05-18 14:37:00+08' AT TIME ZONE 'UTC' AS utc_wall,
       timestamp '2026-05-18 14:37:00' AT TIME ZONE 'Asia/Shanghai' AS shanghai_instant;
```

```text
utc_wall            | shanghai_instant
--------------------+------------------------
2026-05-18 06:37:00 | 2026-05-18 14:37:00+08
```

- 左边：给定一个时间点（北京时间 14:37），取出它在 UTC 的墙上时间 06:37，结果是 `timestamp`。
- 右边：给定一个没有时区的墙上时间 14:37，按 `Asia/Shanghai` 解释，得到对应的 `timestamptz`。

不要把 `timestamptz` 理解成“存储带时区的本地时间”；它内部存储 UTC 时间点，输入和显示时才和会话时区/显式时区进行转换。第 4 章已经详细讨论过这一点。

### 5.5.6 用 `generate_series` 生成日历

需要生成连续日期时，`generate_series` 是首选。注意用 `timestamp` 起点并显式转成 `date`，行为最清晰：

```sql
SELECT d::date AS day
FROM generate_series(timestamp '2026-01-01',
                     timestamp '2026-01-05',
                     interval '1 day') AS d;
```

```text
day
----------
2026-01-01
2026-01-02
2026-01-03
2026-01-04
2026-01-05
```

端点包含在内（左闭右闭）。生成很大的范围时要加边界，避免一次生成几百万行；生成日期属于集合返回函数，下面 5.7 节还会展开。

---

## 5.6 条件表达式与 NULL 处理

### 5.6.1 `CASE`

`CASE` 有两种形式。

**简单 CASE**：把一个表达式和多个 `WHEN` 值比较。

```sql
SELECT order_id,
       CASE status
           WHEN '待付款' THEN '等待支付'
           WHEN '已付款' THEN '等待发货'
           WHEN '已发货' THEN '运输中'
           WHEN '已完成' THEN '完成'
           WHEN '已取消' THEN '取消'
           ELSE '其他'
       END AS status_label
FROM shop.orders
ORDER BY order_id
LIMIT 5;
```

**搜索 CASE**：每个 `WHEN` 是一个布尔条件，从上到下判断，第一个为真的分支生效。

```sql
SELECT title, price,
       CASE
           WHEN price < 80  THEN '低价'
           WHEN price < 120 THEN '中价'
           ELSE '高价'
       END AS band
FROM shop.books
ORDER BY price DESC
LIMIT 5;
```

```text
title                | price  | band
---------------------+--------+------
深入理解操作系统      | 139.00 | 高价
PostgreSQL 内核笔记   | 128.00 | 高价
机器学习方法与实践    | 118.00 | 中价
Rust 系统编程         | 115.00 | 中价
从零构建推荐系统      | 109.00 | 中价
```

写 `CASE` 时的注意事项：

- `CASE` 只返回第一个满足条件的分支；如果条件有重叠，顺序很重要。
- 没有 `ELSE` 且没有任何分支匹配时，结果是 `NULL`。如果业务上不应该出现 NULL，显式加上 `ELSE` 并在测试中覆盖边界。
- `CASE` 的所有分支结果类型必须兼容，PostgreSQL 会按类型解析规则选出公共类型。`THEN '低价'` 和 `THEN 0` 混用时，结果类型可能不是你想要的。
- 简单 `CASE` 遇到 NULL 时不会匹配任何 `WHEN NULL`（因为 `expr = NULL` 是 unknown），需要显式写 `WHEN status IS NULL` 或改用搜索 CASE。

### 5.6.2 `COALESCE`

`COALESCE(a, b, c, ...)` 返回第一个非 NULL 参数。它是处理可空字段最常用的工具：

```sql
SELECT order_id,
       COALESCE(paid_at::date, ordered_at::date) AS effective_date,
       COALESCE(discount_amount, 0) AS discount
FROM shop.orders
ORDER BY order_id
LIMIT 5;
```

`COALESCE` 的类型解析也值得注意：所有参数会被解析为公共类型。`COALESCE(NULL, 1, 2.5)` 返回 `numeric`，而 `COALESCE(NULL, 1, '2.5'::text)` 会报错 `COALESCE types integer and text cannot be matched`。遇到混合类型时，先显式转换：

```sql
SELECT COALESCE(NULL, 1::numeric, 2.5) AS v;
```

`COALESCE` 并不等同于“某个数据库的 NVL/IFNULL”——PostgreSQL 没有内置 `NVL` 或 `IFNULL` 函数，请使用 `COALESCE`。`COALESCE(x, 0)` 和 `CASE WHEN x IS NULL THEN 0 ELSE x END` 在语义上相同，但前者更简洁，也更符合 SQL 标准。

### 5.6.3 `NULLIF`

`NULLIF(a, b)` 在 `a = b` 时返回 NULL，否则返回 `a`。它最常用于把“空字符串”或“哨兵值”转换成 NULL：

```sql
SELECT NULLIF(0, 0) AS a,       -- NULL
       NULLIF(1, 0) AS b,       -- 1
       COALESCE(NULLIF('', ''), '空') AS c; -- 空
```

常见的组合是 `COALESCE(NULLIF(phone, ''), '未登记')`：先把空字符串变成 NULL，再把 NULL 替换成默认展示文本。

注意 `NULLIF(a, b)` 的内部逻辑类似 `CASE WHEN a = b THEN NULL ELSE a END`。如果 `a` 是 NULL，`a = b` 的结果是 unknown，走 `ELSE` 分支，所以 `NULLIF(NULL, 0)` 返回 NULL（这是正确的）。如果 `b` 是 NULL，`a = NULL` 永远是 unknown，结果仍为 `a`。

### 5.6.4 `GREATEST`、`LEAST` 与 `NULL`

前面已经介绍过，PostgreSQL 的 `greatest`/`least` 会忽略 NULL。再给一个实际例子：计算订单的“应付金额”时，如果折扣字段可能为 NULL，不要直接写 `greatest(total_amount - discount_amount, 0)`，因为当 `discount_amount` 为 NULL 时表达式整体为 NULL，而 `greatest` 在只有一个参数的情况下也会返回 NULL。先 `COALESCE`：

```sql
SELECT greatest(total_amount - COALESCE(discount_amount, 0), 0) AS payable
FROM shop.orders
ORDER BY order_id
LIMIT 3;
```

---

## 5.7 序列函数与 identity 列

### 5.7.1 序列的基本操作

序列（sequence）是 PostgreSQL 的独立数据库对象，用来生成递增或递减的整数。`serial` 和 `identity` 列的底层都是序列，只是 identity 由 PostgreSQL 自动管理。

| 函数 | 说明 |
| --- | --- |
| `nextval('seq')` | 取下一个值并推进序列，返回 `bigint` |
| `currval('seq')` | 返回当前会话中最近一次 `nextval` 取到的值 |
| `lastval()` | 返回当前会话中最近一次 `nextval` 的值（不区分序列） |
| `setval('seq', value)` | 设置序列当前值；下一次 `nextval` 返回 `value + increment` |
| `setval('seq', value, false)` | 设置序列当前值，并标记“尚未调用”；下一次 `nextval` 返回 `value` |
| `pg_get_serial_sequence(table, column)` | 查找某列关联的序列名 |

用临时序列做一个完整演示：

```sql
CREATE TEMP SEQUENCE demo_seq START 10 INCREMENT 5;

SELECT nextval('demo_seq') AS n1, currval('demo_seq') AS c1;
-- 10 | 10

SELECT setval('demo_seq', 100) AS set_to_100;
-- 100

SELECT nextval('demo_seq') AS n2;
-- 105

SELECT setval('demo_seq', 100, false) AS set_next_100;
-- 100

SELECT nextval('demo_seq') AS n3;
-- 100

SELECT lastval() AS last;
-- 100
```

`setval(seq, 100)` 默认把 `is_called` 设为 true，表示 100 已经“用过”，所以下一个是 105；`setval(seq, 100, false)` 表示 100 还没用过，下一个就是 100。这个参数在数据迁移后重置序列时经常用错，务必测试。

ID 列关联的序列名：

```sql
SELECT pg_get_serial_sequence('shop.orders', 'order_id') AS order_seq,
       pg_get_serial_sequence('shop.books', 'book_id') AS book_seq;
```

```text
order_seq                 | book_seq
--------------------------+-----------------------
shop.orders_order_id_seq  | shop.books_book_id_seq
```

### 5.7.2 序列不是事务性的

序列的推进**不受事务回滚影响**。也就是说：

```sql
BEGIN;
SELECT nextval('demo_seq');  -- 105
ROLLBACK;
SELECT nextval('demo_seq');  -- 110，而不是 105
```

这既是性能设计（避免长事务锁住序列），也是 identity/serial 列出现“空洞”的原因之一：

- 插入失败或事务回滚会消耗序号，但值不回收。
- 并发事务各自取号，提交顺序可能和序号顺序不一致。
- 序列缓存（`CACHE`）在重启或会话异常时可能跳过一段。
- 手动 `setval`、导入数据、`INSERT ... ON CONFLICT` 冲突等也会造成缺口。

因此，**不要用自增 ID 是否连续来判断数据是否完整**，也不要把业务单号直接建立在“无空洞的自增 ID”上。业务单号如果需要连续可读，通常要单独设计编号生成器或使用带日期、随机段的业务编号。

### 5.7.3 identity 列的重置

如果要从某个值重新开始 identity 序列：

```sql
ALTER TABLE shop.orders ALTER COLUMN order_id RESTART WITH 10000;
```

这只改变接下来生成的起点，不检查现有数据是否冲突。已经在表中的 1..N 不受影响；如果新起点落在已用范围，后续插入仍可能遇到主键冲突。更安全的做法是先确认当前最大 ID，再把起点设为最大值加一。

对于 `serial` 列（没有 identity 管理），使用：

```sql
SELECT setval(pg_get_serial_sequence('shop.orders', 'order_id'),
              (SELECT max(order_id) FROM shop.orders));
```

不要在一条普通 `SELECT` 中无故调用 `nextval`，因为每调用一次都会消耗一个序号；`nextval` 也不适合放在 `CASE` 的分支里“按需调用”，除非你非常清楚它的副作用和求值顺序。

---

## 5.8 集合返回函数（SRF）

集合返回函数（set-returning function, SRF）返回多行，而不是单个值。它们通常出现在 `FROM` 子句中，像一张临时表一样参与连接、过滤和聚合。最常见的三个是 `generate_series`、`unnest` 和 `regexp_matches`。

### 5.8.1 `FROM` 中的 SRF 与列别名

```sql
SELECT * FROM generate_series(1, 3) AS g(n);
```

```text
n
---
1
2
3
```

在没有列别名的旧式写法中，也可以直接写 `SELECT generate_series(1, 3);`，但这样列名是 `generate_series`，而且可读性差。推荐始终在 `FROM` 中调用并显式命名列：

```sql
SELECT g.n, g.n * g.n AS square
FROM generate_series(1, 5) AS g(n);
```

```text
n | square
--+-------
1 | 1
2 | 4
3 | 9
4 | 16
5 | 25
```

SRF 可以和普通表连接。比如生成一个“最近 7 天”的日期列表，再左连接订单表做趋势统计：

```sql
SELECT d::date AS day
FROM generate_series(timestamp '2026-01-01',
                     timestamp '2026-01-07',
                     interval '1 day') AS d;
```

### 5.8.2 `unnest`：数组展开成行

`unnest(array)` 把数组的每个元素变成一行：

```sql
SELECT * FROM unnest(ARRAY['SQL', 'PostgreSQL', 'MVCC']) AS t(term);
```

```text
term
----------
SQL
PostgreSQL
MVCC
```

加上 `WITH ORDINALITY` 可以同时得到元素的下标，从 1 开始：

```sql
SELECT * FROM unnest(ARRAY['SQL', 'PostgreSQL', 'MVCC'])
WITH ORDINALITY AS t(term, ord);
```

```text
term       | ord
-----------+----
SQL        |   1
PostgreSQL |   2
MVCC       |   3
```

`unnest` 也可以一次展开多个数组。多个数组会按位置配对，**较短的数组用 NULL 补齐到最长数组的长度**：

```sql
SELECT * FROM unnest(ARRAY[1, 2, 3], ARRAY['a', 'b']) AS t(n, s);
```

```text
n | s
--+---
1 | a
2 | b
3 |
```

如果两个数组长度不相等，这种补齐往往不是你想要的业务结果。使用多列数组时，先保证它们等长，或者分别展开后用 `WITH ORDINALITY` 按序号连接。

最常用的业务场景之一，是把表中的数组列展开。示例库的 `shop.customers.tags` 是 `text[]`：

```sql
SELECT c.customer_id, t.tag
FROM shop.customers AS c
CROSS JOIN LATERAL unnest(c.tags) AS t(tag)
WHERE c.customer_id <= 3
ORDER BY c.customer_id, t.tag;
```

```text
customer_id | tag
------------+------
1           | 技术
1           | 高频
2           | 历史
3           | 文学
```

`CROSS JOIN LATERAL` 让右侧的 `unnest(c.tags)` 可以引用左侧的 `c.tags`。如果不写 `LATERAL`，`unnest` 看不到左侧表的列，会报错。`LATERAL` 是第 6 章连接技术的重要主题，这里先建立直觉：**右侧子查询可以逐行引用左侧的列**。

### 5.8.3 在 `SELECT` 列表中调用 SRF 的陷阱

PostgreSQL 允许在 `SELECT` 列表中直接调用 SRF：

```sql
SELECT generate_series(1, 3) AS n;
```

这会返回三行。更有迷惑性的是同时调用多个 SRF：

```sql
SELECT generate_series(1, 3) AS n,
       generate_series(1, 2) AS m;
```

```text
n | m
--+---
1 | 1
2 | 2
3 |
```

PostgreSQL 会把多个 SRF 按行“拉链式”对齐，较短的序列补 NULL。这种行为在 SQL 标准中并不受鼓励，而且当 SRF 出现在复杂表达式、`CASE` 或子查询中时，结果往往难以推理。**最佳实践是：SRF 一律放在 `FROM` 中，用 `JOIN`/`LATERAL`/`WITH ORDINALITY` 显式控制行数和配对关系。**

### 5.8.4 `regexp_matches` 与 `regexp_split_to_table`

前面已经见过 `regexp_matches` 返回多行。再补一个 `regexp_split_to_table`：

```sql
SELECT part
FROM regexp_split_to_table('a1b22c', '[0-9]+') AS part;
```

```text
part
----
a
b
c
```

这两个函数都是 SRF，适合把一行文本拆成多行做 ETL 或标签解析。处理很大的文本时，注意它们会产生多行结果，可能放大数据量；必要时先用 `WHERE` 缩小输入。

---

## 5.9 类型与系统信息函数

### 5.9.1 `pg_typeof` 与类型检查

`pg_typeof(expr)` 返回表达式类型的 `regtype`，在调试隐式转换和函数重载时非常有用：

```sql
SELECT pg_typeof(42) AS int_type,
       pg_typeof(42.0) AS numeric_type,
       pg_typeof('42'::text) AS text_type,
       pg_typeof(now()) AS now_type;
```

```text
int_type | numeric_type | text_type | now_type
---------+--------------+-----------+-------------------
integer  | numeric      | text      | timestamp with time zone
```

`regtype` 会按当前 `search_path` 显示类型名；在临时 schema 或自定义 schema 中可能显示为 `schema.type`。

### 5.9.2 会话与数据库信息

| 函数/变量 | 说明 |
| --- | --- |
| `current_database()` | 当前数据库名 |
| `current_schema()` | `search_path` 中第一个存在的 schema |
| `current_schemas(include_implicit boolean)` | 返回 `search_path` 中的 schema 数组 |
| `current_user` | 当前执行权限检查的用户（受 `SET ROLE` 影响） |
| `session_user` | 建立连接的原始用户 |
| `pg_backend_pid()` | 当前后端进程 PID |
| `current_setting(name)` | 读取配置参数 |
| `set_config(name, value, is_local)` | 设置配置参数，`is_local=true` 只影响当前事务 |
| `pg_size_pretty(bytes)` | 把字节数格式化为易读文本 |

```sql
SELECT current_database() AS db,
       current_user AS usr,
       current_setting('TimeZone') AS tz;
```

```text
db     | usr  | tz
-------+------+---------
pgbook | root | Etc/UTC
```

`current_user` 和 `session_user` 在普通连接中通常相同；执行 `SET ROLE` 后，`current_user` 变成被切换的角色，而 `session_user` 仍是原始登录用户，这在审计和权限排查中很重要。`current_schema()` 取决于 `search_path`，本书示例库的测试会话把 `shop` 放在前面，所以在不同环境中输出可能不同。

查看表和索引占用的空间：

```sql
SELECT pg_size_pretty(pg_total_relation_size('shop.books')) AS total_size,
       pg_size_pretty(pg_relation_size('shop.books')) AS table_size,
       pg_size_pretty(pg_indexes_size('shop.books')) AS index_size;
```

```text
total_size | table_size | index_size
-----------+------------+-----------
112 kB     | 40 kB      | 72 kB
```

具体数值会随数据量和清理状态变化；关键是理解 `pg_relation_size`（表堆本身）、`pg_indexes_size`（索引总大小）和 `pg_total_relation_size`（表加索引加 TOAST 等）。第 13 章会详细讨论这些函数的用途。

### 5.9.3 配置参数的会话级修改

```sql
SELECT current_setting('work_mem') AS work_mem_before;
SET work_mem = '64MB';
SELECT current_setting('work_mem') AS work_mem_after;
```

`SET` 修改当前会话，断开后失效；`SET LOCAL` 只对当前事务有效；在应用连接池中，随意 `SET` 会话参数可能污染后续借用同一连接的请求，生产代码应优先在事务内使用 `SET LOCAL`，或在连接池层面重置会话状态。`set_config('work_mem', '64MB', true)` 是 `SET LOCAL` 的函数形式，便于在 PL/pgSQL 中动态设置。

---

## 5.10 SQL 用户自定义函数入门

PL/pgSQL 会在第 18 章系统讲解。这一节先介绍用 `LANGUAGE sql` 写简单函数，用来封装重复表达式、统一业务规则，或者为索引表达式提供命名。

### 5.10.1 创建标量 SQL 函数

```sql
CREATE OR REPLACE FUNCTION shop.price_band(p numeric)
RETURNS text
LANGUAGE sql
IMMUTABLE
STRICT
AS $$
    SELECT CASE
        WHEN p < 80  THEN '低价'
        WHEN p < 120 THEN '中价'
        ELSE '高价'
    END;
$$;
```

逐个解释：

- `RETURNS text`：返回值类型。
- `LANGUAGE sql`：函数体是一条 SQL 查询。
- `IMMUTABLE`：只依赖参数，不读取数据库状态，可以用于索引和生成列。
- `STRICT`：只要有一个参数为 NULL，函数就直接返回 NULL，不执行函数体。它等价于 `RETURNS NULL ON NULL INPUT`；默认是 `CALLED ON NULL INPUT`。
- `AS $$ ... $$`：美元引用字符串，避免函数体里的单引号被反复转义。也可以写 `$body$ ... $body$`。

调用：

```sql
SELECT title, shop.price_band(price) AS band
FROM shop.books
ORDER BY price DESC
LIMIT 3;

SELECT shop.price_band(p => 99) AS band;  -- 中价
SELECT shop.price_band(NULL) AS band;     -- NULL（STRICT 生效）
```

```text
title                | price  | band
---------------------+--------+------
深入理解操作系统      | 139.00 | 高价
PostgreSQL 内核笔记   | 128.00 | 高价
机器学习方法与实践    | 118.00 | 中价
```

函数重载和修改：

- 同名函数只要参数类型不同，就可以共存；调用时按参数类型解析。
- `CREATE OR REPLACE` 不能改变返回类型、参数类型或参数名；要改变这些，先 `DROP FUNCTION` 再重建。
- 删除函数：`DROP FUNCTION shop.price_band(numeric);`。参数类型要写清楚，因为可能存在重载。

### 5.10.2 返回表的 SQL 函数

SQL 函数可以返回多行多列。使用 `RETURNS TABLE` 声明结果列：

```sql
CREATE OR REPLACE FUNCTION shop.books_above(min_price numeric)
RETURNS TABLE (book_id integer, title text, price numeric)
LANGUAGE sql
STABLE
AS $$
    SELECT b.book_id, b.title, b.price
    FROM shop.books AS b
    WHERE b.price >= min_price
    ORDER BY b.price DESC;
$$;
```

调用时像查询一张表：

```sql
SELECT * FROM shop.books_above(120) ORDER BY price DESC;
```

```text
book_id | title                | price
--------+----------------------+--------
10      | 深入理解操作系统      | 139.00
2       | PostgreSQL 内核笔记   | 128.00
```

`STABLE` 是合适的：函数在一条语句内看到一致的快照，但不保证跨语句结果不变。`RETURNS TABLE` 中的列名会成为函数结果集的列名；函数体内的列引用最好用表别名限定，避免与输出列名冲突。

### 5.10.3 何时使用 SQL 函数

SQL 函数适合：

- 把重复出现的 `CASE` 规则集中到一个地方，例如价格分档、状态翻译、权限判断。
- 给复杂表达式起名字，让查询更可读。
- 为表达式索引提供一个稳定的函数名（前提是函数确实 `IMMUTABLE`）。

不适合用 SQL 函数包装的情况：

- 简单的一次性计算，直接写表达式更清晰，增加函数反而让执行计划多一层调用。
- 函数内部需要复杂控制流、异常处理、事务控制或逐行过程逻辑，这时应使用 PL/pgSQL 函数或存储过程。
- 函数被声明为 `IMMUTABLE` 却读取了表、序列、当前时间或配置，这会造成索引不一致。**如果不确定易变性，宁可声明为 `VOLATILE` 或 `STABLE`；错误的 `IMMUTABLE` 比性能损失严重得多。**

SQL 函数在满足条件时（例如函数体是简单的 `SELECT`、函数是 `STABLE`/`IMMUTABLE`、不是 `STRICT` 或安全限制阻止等）可能被优化器内联，但不要把它当成性能保证；是否内联取决于版本、函数体和调用上下文。用 `EXPLAIN` 查看实际计划，而不是猜测。

---

## 5.11 常见错误与排查

### 错误 1：整数除法丢掉小数

```sql
SELECT 5 / 2;          -- 2，不是 2.5
SELECT 5::numeric / 2; -- 2.5000000000000000
```

在计算百分比、单价、折扣时，先把至少一个操作数转成 `numeric`，例如 `100.0 * paid / total`。如果分子分母都是 `integer`，结果会是整数。

### 错误 2：对 `float8` 使用 `round(x, 2)`

```sql
SELECT round(12.345::float8, 2);
-- ERROR: function round(double precision, integer) does not exist
```

解决方案：用 `numeric` 存储和计算；确实要处理浮点数时，先转 `numeric` 再舍入。

### 错误 3：忽略 `CASE` 的 NULL 分支

```sql
SELECT CASE NULL WHEN NULL THEN 'yes' ELSE 'no' END;
-- no
```

因为 `NULL = NULL` 的结果是 unknown，不是 true。判断 NULL 要使用 `IS NULL`，常见写法是 `CASE WHEN x IS NULL THEN ...`。

### 错误 4：忘记 `GREATEST`/`LEAST` 会忽略 NULL

```sql
SELECT greatest(1, NULL, 3);  -- 3，而不是 NULL
```

如果业务上 NULL 应导致结果 NULL，显式用 `CASE` 检查。如果业务上 NULL 应视为 0，先 `COALESCE` 再比较。

### 错误 5：把 `now()` 当成高精度计时器

```sql
-- 错误：同一事务内多次调用 now() 得到同一个值
SELECT now(), now();
```

测量耗时使用 `clock_timestamp()` 或 `EXPLAIN (ANALYZE)`；记录业务发生时间通常使用 `now()` 即可，因为它保证同一事务内的时间一致。

### 错误 6：在 `SELECT` 列表里滥用 SRF

```sql
SELECT generate_series(1, 3), generate_series(1, 2);
```

结果是 3 行且第二列补 NULL，而不是笛卡尔积的 6 行。把 SRF 放到 `FROM` 中，用显式 `JOIN` 表达你想要的组合方式。

### 错误 7：以为序列回滚会回收值

```sql
BEGIN;
SELECT nextval('demo_seq');
ROLLBACK;
```

回滚后序号已经消耗。业务上不要依赖自增 ID 连续，也不要手写“回滚后再从原值开始”的逻辑。

### 错误 8：把 `STABLE` 函数当 `IMMUTABLE` 用

```sql
CREATE INDEX ON shop.orders (date_trunc('day', ordered_at));
-- 报错：functions in index expression must be marked IMMUTABLE
```

先检查函数是否依赖会话时区、日期、配置或表数据。如果确实需要按某个固定时区截断，先 `AT TIME ZONE 'UTC'` 转换成不随会话变化的 `timestamp`，再建索引。

---

## 5.12 本章练习

### 练习 1：字符串处理

从 `shop.customers` 中查询前 10 位客户，输出：

- 脱敏后的邮箱：保留第一个字符和 `@` 后的域名，中间用 `***` 代替；
- 邮箱域名；
- `full_name` 的字符数和字节数。

### 练习 2：价格分档与数值格式化

查询价格不低于 100 的图书，输出：

- 标题；
- 原价；
- 含税价（按 6% 税率，保留两位小数）；
- 价格分档（使用 `shop.price_band`）；
- 带千分位和两位小数的含税价格字符串，要求不要前导空格。

### 练习 3：日期时间计算

查询前 8 个订单，输出：

- `order_id`；
- 下单时间按北京时间显示的 `YYYY-MM-DD HH24:MI` 字符串；
- 如果已支付，支付距下单的间隔；未支付显示 `0`；
- 订单所属月份（1–12 的整数）。

### 练习 4：编写 SQL 函数

创建一个 `shop.order_status_label(status text)` 函数：

- 输入订单状态，返回中文标签：
  - `待付款` → `等待支付`
  - `已付款` → `等待发货`
  - `已发货` → `运输中`
  - `已完成` → `完成`
  - `已取消` → `取消`
  - `已退款` → `已退款`
  - 其他 → `未知`
- 要求函数为 `IMMUTABLE`，参数为 NULL 时直接返回 NULL。
- 用该函数查询前 6 个订单的订单号和状态标签。

### 练习 5：集合返回函数

1. 生成 2026-01-01 到 2026-01-07 的日期列表，输出日期和 ISO 星期几（1–7）。
2. 展开 `shop.customers.tags`，输出 `customer_id <= 3` 的客户标签及标签在数组中的序号（从 1 开始）。

---

## 5.13 练习参考答案

### 练习 1 参考答案

```sql
SELECT customer_id,
       regexp_replace(email, '^(.).*@', '\1***@') AS masked_email,
       split_part(email, '@', 2) AS domain,
       char_length(full_name) AS name_chars,
       octet_length(full_name) AS name_bytes
FROM shop.customers
ORDER BY customer_id
LIMIT 10;
```

说明：`regexp_replace` 的 `\1` 引用第一个捕获组（首字符），`.*@` 匹配到 `@` 为止；如果邮箱格式不合法（例如没有 `@`），这个正则不会改变原字符串。

### 练习 2 参考答案

```sql
SELECT title,
       price,
       round(price * 1.06, 2) AS price_with_tax,
       shop.price_band(price) AS band,
       to_char(round(price * 1.06, 2), 'FM999,999.00') AS price_text
FROM shop.books
WHERE price >= 100
ORDER BY price DESC;
```

`FM` 去掉模板中的前导空格；`price` 是 `numeric(10,2)`，乘 1.06 后仍是 `numeric`，再 `round(..., 2)` 不会遇到浮点误差。

### 练习 3 参考答案

```sql
SELECT order_id,
       to_char(ordered_at AT TIME ZONE 'Asia/Shanghai', 'YYYY-MM-DD HH24:MI') AS local_order_time,
       COALESCE(paid_at - ordered_at, interval '0') AS pay_lag,
       extract(month FROM ordered_at)::int AS order_month
FROM shop.orders
ORDER BY order_id
LIMIT 8;
```

注意 `ordered_at AT TIME ZONE 'Asia/Shanghai'` 得到的是北京时间墙上时间，结果是 `timestamp`；`extract` 从 `ordered_at` 提取月份时使用会话时区，如果需要固定按北京时间提取，也应先 `AT TIME ZONE 'Asia/Shanghai'` 再 `extract`。示例输出会随会话时区设置而不同。

### 练习 4 参考答案

```sql
CREATE OR REPLACE FUNCTION shop.order_status_label(status text)
RETURNS text
LANGUAGE sql
IMMUTABLE
STRICT
AS $$
    SELECT CASE status
        WHEN '待付款' THEN '等待支付'
        WHEN '已付款' THEN '等待发货'
        WHEN '已发货' THEN '运输中'
        WHEN '已完成' THEN '完成'
        WHEN '已取消' THEN '取消'
        WHEN '已退款' THEN '已退款'
        ELSE '未知'
    END;
$$;

SELECT order_id, shop.order_status_label(status) AS label
FROM shop.orders
ORDER BY order_id
LIMIT 6;
```

`STRICT` 保证 `status IS NULL` 时返回 NULL，不进入 `CASE`。如果不在函数上声明 `STRICT`，也可以在 `CASE` 前加 `WHEN status IS NULL THEN NULL`。

### 练习 5 参考答案

```sql
-- 1) 日期列表与 ISO 星期
SELECT d::date AS day,
       extract(isodow FROM d)::int AS iso_weekday
FROM generate_series(timestamp '2026-01-01',
                     timestamp '2026-01-07',
                     interval '1 day') AS d;

-- 2) 展开客户标签并保留数组序号
SELECT c.customer_id,
       t.ord,
       t.tag
FROM shop.customers AS c
CROSS JOIN LATERAL unnest(c.tags) WITH ORDINALITY AS t(tag, ord)
WHERE c.customer_id <= 3
ORDER BY c.customer_id, t.ord;
```

---

## 5.14 本章小结

- 函数调用要关注重载、参数类型、命名参数和 schema 限定；不确定类型时用 `pg_typeof` 和 `\df` 检查。
- 易变性是函数的契约：索引表达式和生成列只能使用真正 `IMMUTABLE` 的函数；`now()` 是 `STABLE`，`clock_timestamp()` 和 `random()` 是 `VOLATILE`。
- 字符串处理优先用简单函数表达简单需求；正则适合复杂匹配，但要注意锚定、转义和性能。拼接时区分 `concat`（忽略 NULL）和 `||`（传播 NULL）。
- 金额与精确计算使用 `numeric`；注意整数除法、`^` 返回浮点、`round(double precision, integer)` 不存在。
- `CASE`、`COALESCE`、`NULLIF` 是 NULL 处理的核心；PostgreSQL 的 `greatest`/`least` 会忽略 NULL。
- 序列不是事务性的，自增 ID 出现空洞是正常现象；重置 identity 用 `ALTER TABLE ... RESTART WITH`，重置 serial 用 `setval`。
- SRF 放在 `FROM` 中，用列别名、`WITH ORDINALITY` 和 `LATERAL` 明确行数与配对关系；不要在 `SELECT` 列表里随意并列多个 SRF。
- SQL 函数适合封装纯表达式和业务规则，声明易变性时必须如实反映函数行为；复杂过程逻辑留给 PL/pgSQL。

下一章将进入多表查询：连接、集合运算、子查询和 `LATERAL`。本章的函数、表达式和 SRF 会直接成为连接查询的构件。
