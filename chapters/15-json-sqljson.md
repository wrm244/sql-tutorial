# 第 15 章 JSON、JSONB 与 SQL/JSON

订单详情、商品属性、用户画像、事件日志和第三方接口的返回值，经常以 JSON 形式进入数据库。PostgreSQL 同时提供两种 JSON 类型：

- `json`：保存原始 JSON 文本，保留空白、键顺序和重复键；
- `jsonb`：解析成二进制格式，去重、排序键、支持等值比较和 GIN 索引。

除了传统的 `->`、`->>`、`@>` 等运算符，PostgreSQL 还实现了 SQL/JSON 标准的一部分：`JSON_EXISTS`、`JSON_QUERY`、`JSON_VALUE`、`JSON_TABLE` 以及 SQL/JSON 构造器。它们让“从 JSON 中查询和展开数据”更接近标准 SQL，也更容易与关系表联合使用。

本章以 **PostgreSQL 19** 为准。涉及旧版本不可用的特性，会标注引入版本：

| 特性 | 引入版本 |
|---|---|
| `json` 类型 | PostgreSQL 9.2 |
| `jsonb` 类型 | PostgreSQL 9.4 |
| SQL/JSON 构造器 `JSON_ARRAY()`、`JSON_OBJECT()`、`JSON_ARRAYAGG()`、`JSON_OBJECTAGG()`、`IS JSON` | PostgreSQL 16 |
| `JSON_TABLE`、`JSON_EXISTS`、`JSON_QUERY`、`JSON_VALUE`、`JSON_SCALAR`、`JSON_SERIALIZE`、`JSON()` | PostgreSQL 17 |
| `json_array()` 的子查询没有返回行时返回空数组 `[]` | PostgreSQL 19 的行为变化（此前返回 `NULL`） |

> 本章示例在 PostgreSQL 19 上实际执行过。执行计划中的成本、时间和缓冲区数量会随机器、统计信息和数据量变化，理解“用了什么索引、为什么”比记住具体数字更重要。

---

## 15.0 准备工作

先创建本章使用的演示表：

- `shop.json_orders`：8 条订单，`payload jsonb` 中保存商品明细、收货地址、优惠券和标签；
- `shop.json_people`：2 条用户画像，包含电话数组、地址数组和技能数组；
- `shop.json_products`：20000 条商品属性，用来观察 GIN 索引和表达式索引；
- `shop.json_type_demo`：1 条同时包含 `json` 和 `jsonb` 的数据，用来比较两种类型。

```sql
DROP TABLE IF EXISTS
    shop.json_orders,
    shop.json_products,
    shop.json_people,
    shop.json_type_demo
CASCADE;

CREATE TABLE shop.json_orders (
    order_id integer PRIMARY KEY,
    customer text NOT NULL,
    status text NOT NULL,
    payload jsonb NOT NULL,
    created_at date NOT NULL
);

INSERT INTO shop.json_orders VALUES
(1, '张伟', 'paid', '{
  "channel": "web",
  "items": [
    {"sku": "BK-001", "name": "PostgreSQL 实战", "qty": 2, "price": 79.00},
    {"sku": "BK-002", "name": "SQL 进阶", "qty": 1, "price": 99.00}
  ],
  "shipping": {"city": "北京", "method": "standard"},
  "coupon": {"code": "WELCOME10", "amount": 10},
  "tags": ["数据库", "PostgreSQL"]
}', '2025-01-10'),
(2, '李娜', 'shipped', '{
  "channel": "app",
  "items": [
    {"sku": "BK-003", "name": "数据库系统概念", "qty": 1, "price": 128.00}
  ],
  "shipping": {"city": "上海", "method": "express"},
  "coupon": null,
  "tags": ["数据库"]
}', '2025-01-12'),
(3, '王强', 'paid', '{
  "channel": "web",
  "items": [
    {"sku": "BK-001", "name": "PostgreSQL 实战", "qty": 1, "price": 79.00},
    {"sku": "BK-004", "name": "SQL 必知必会", "qty": 3, "price": 45.00}
  ],
  "shipping": {"city": "广州", "method": "standard"},
  "tags": []
}', '2025-02-01'),
(4, '赵敏', 'cancelled', '{
  "channel": "mini",
  "items": [],
  "shipping": {"city": "深圳", "method": "standard"},
  "cancel_reason": "重复下单",
  "tags": ["取消"]
}', '2025-02-03'),
(5, '陈晨', 'paid', '{
  "channel": "app",
  "items": [
    {"sku": "BK-002", "name": "SQL 进阶", "qty": 1, "price": 99.00, "discount": 10}
  ],
  "shipping": {"city": "杭州", "method": "express"},
  "coupon": {"code": "APP20", "amount": 20},
  "tags": ["数据库", "SQL"]
}', '2025-02-10'),
(6, '刘洋', 'shipped', '{
  "channel": "web",
  "items": [
    {"sku": "BK-005", "name": "PostgreSQL 性能调优", "qty": 2, "price": 88.00},
    {"sku": "BK-001", "name": "PostgreSQL 实战", "qty": 1, "price": 79.00}
  ],
  "shipping": {"city": "成都", "method": "standard"},
  "tags": ["性能", "PostgreSQL"]
}', '2025-02-15'),
(7, '孙悦', 'paid', '{
  "channel": "app",
  "items": [
    {"sku": "BK-003", "name": "数据库系统概念", "qty": 1, "price": 128.00}
  ],
  "shipping": {"city": "北京", "method": "express"},
  "coupon": {"code": "WELCOME10", "amount": 10},
  "tags": ["数据库"]
}', '2025-03-01'),
(8, '周杰', 'refunded', '{
  "channel": "web",
  "items": [
    {"sku": "BK-002", "name": "SQL 进阶", "qty": 1, "price": 99.00}
  ],
  "shipping": {"city": "上海", "method": "standard"},
  "refund_reason": "质量问题",
  "tags": ["售后"]
}', '2025-03-05');

CREATE TABLE shop.json_people (
    person_id integer PRIMARY KEY,
    profile jsonb NOT NULL
);

INSERT INTO shop.json_people VALUES
(1, '{
  "name": "张伟",
  "phones": ["13800000001", "13900000002"],
  "addresses": [
    {"city": "北京", "type": "home"},
    {"city": "上海", "type": "work"}
  ],
  "skills": [
    {"name": "SQL", "level": 5},
    {"name": "Python", "level": 4}
  ]
}'),
(2, '{
  "name": "李娜",
  "phones": ["13700000003"],
  "addresses": [
    {"city": "杭州", "type": "home"}
  ],
  "skills": [
    {"name": "数据库", "level": 4},
    {"name": "SQL", "level": 3}
  ]
}');

CREATE TABLE shop.json_products (
    product_id integer PRIMARY KEY,
    attributes jsonb NOT NULL
);

INSERT INTO shop.json_products
SELECT i,
       jsonb_build_object(
           'sku', 'SKU-' || lpad(i::text, 5, '0'),
           'brand', '品牌' || (i % 10),
           'price', (i % 200) + 10,
           'in_stock', (i % 4) <> 0,
           'tags', jsonb_build_array('tag' || (i % 5), 'tag' || (i % 7)),
           'specs', jsonb_build_object(
               'color', (ARRAY['red', 'blue', 'green'])[1 + (i % 3)],
               'warranty', i % 12
           )
       )
FROM generate_series(1, 20000) AS g(i);

ANALYZE shop.json_orders;
ANALYZE shop.json_people;
ANALYZE shop.json_products;

CREATE TABLE shop.json_type_demo (
    id integer PRIMARY KEY,
    doc_json json,
    doc_jsonb jsonb
);

INSERT INTO shop.json_type_demo
VALUES (1, '{"b": 1, "a": 2, "a": 3}', '{"b": 1, "a": 2, "a": 3}');
```

执行结果（在空库上首次执行时）：

```text
DROP TABLE
CREATE TABLE
INSERT 0 8
CREATE TABLE
INSERT 0 2
CREATE TABLE
INSERT 0 20000
ANALYZE
ANALYZE
ANALYZE
CREATE TABLE
INSERT 0 1
```

如果表已经存在，`DROP TABLE` 会打印 `NOTICE: table ... does not exist, skipping`，这是正常提示。

---

## 15.1 JSON 与 JSONB：先选对类型

### 15.1.1 两种类型的核心差异

`json` 和 `jsonb` 看起来都存 JSON，但行为差别很大：

| 维度 | `json` | `jsonb` |
|---|---|---|
| 存储形式 | 原始文本 | 解析后的二进制 |
| 空白字符 | 保留 | 去除 |
| 键顺序 | 保留输入顺序 | 按规则排序（通常按长度再按字节序） |
| 重复键 | 全部保留 | 保留最后一个 |
| 等值比较 `=` | 不支持 | 支持，且忽略键顺序 |
| 排序 `ORDER BY` | 不支持 | 支持 |
| GIN 索引 | 不支持（可建表达式索引） | 支持 `jsonb_ops`、`jsonb_path_ops` |
| 更新文档 | 只能整体写入 | 支持 `jsonb_set`、`||`、`-` 等函数/运算符 |
| 写入成本 | 较低（只校验 JSON 语法） | 较高（解析并规范化） |
| 读取/查询成本 | 每次需要重新解析 | 直接使用二进制结构 |

一个常见误解是“`jsonb` 一定比 `json` 占空间小”。实际上 `jsonb` 有二进制结构开销；对小文档，`jsonb` 可能更大。`json` 适合需要**原样保存**的场景，例如审计日志、合同原文、外部接口原始报文；`jsonb` 适合需要**查询、索引、修改和聚合**的场景，是大多数业务表的默认选择。

### 15.1.2 重复键、键顺序与等值比较

```sql
SELECT id,
       doc_json,
       doc_jsonb,
       doc_jsonb = '{"a": 2, "b": 1, "a": 3}'::jsonb AS jsonb_eq,
       pg_column_size(doc_json) AS json_bytes,
       pg_column_size(doc_jsonb) AS jsonb_bytes
FROM shop.json_type_demo;
```

```text
 id |         doc_json         |    doc_jsonb     | jsonb_eq | json_bytes | jsonb_bytes 
----+--------------------------+------------------+----------+------------+-------------
  1 | {"b": 1, "a": 2, "a": 3} | {"a": 3, "b": 1} | t        |         25 |          41
(1 row)
```

可以看到：

- `doc_json` 原样保留了空白、键顺序和两个 `"a"`；
- `doc_jsonb` 去掉了空白，键按 `a`、`b` 排列，重复键只留下最后一个值 `3`；
- `jsonb` 可以和另一个 `jsonb` 用 `=` 比较，且不关心键顺序；
- 这个很小的文档里，`jsonb` 的 `pg_column_size` 反而比 `json` 大（41 对 25 字节）。

```sql
SELECT '{"b": 1, "a": 2}'::jsonb = '{"a": 2, "b": 1}'::jsonb AS jsonb_reordered_eq;
```

```text
 jsonb_reordered_eq 
--------------------
 t
(1 row)
```

`json` 没有 `=` 运算符。下面的语句会报错：

```text
SELECT '{"a": 1}'::json = '{"a": 1}'::json;
-- ERROR:  operator does not exist: json = json
-- DETAIL:  No operator of this name and signature accepts the given argument types.
```

因此，如果你需要对 JSON 做等值比较、去重或 `GROUP BY`，应使用 `jsonb`；如果只是保存原文，再按文本比较，使用 `json` 也可以。

### 15.1.3 不同文档大小下的存储对比

```sql
SELECT order_id,
       pg_column_size(payload::json) AS json_bytes,
       pg_column_size(payload) AS jsonb_bytes
FROM shop.json_orders
WHERE order_id IN (1, 4, 6)
ORDER BY order_id;
```

```text
 order_id | json_bytes | jsonb_bytes 
----------+------------+-------------
        1 |        312 |         396
        4 |        143 |         168
        6 |        275 |         344
(3 rows)
```

`jsonb` 去掉了源文本里的空白，但增加了二进制头部、键的排序结构和长度信息；当文档较小或键很多时，它可能比 `json` 大。真正决定是否使用 `jsonb` 的，不是“省空间”，而是是否需要高效的查询、索引和修改。

### 15.1.4 选择建议

```mermaid
flowchart TD
    A["输入 JSON 文本"] --> B{"需要保留原始文本、键顺序或重复键？"}
    B -->|"是"| C["json：保留原文"]
    B -->|"否"| D["jsonb：二进制、可索引"]
    D --> E["提取、判断、修改"]
    E --> F{"主要查询方式"}
    F -->|"简单键值"| G["-> ->> #> #>>"]
    F -->|"条件与路径"| H["jsonpath / SQL/JSON"]
    F -->|"展开为行"| I["jsonb_array_elements / JSON_TABLE"]
    H --> J["JSON_EXISTS / JSON_QUERY / JSON_VALUE"]
    I --> K["聚合、关联、报表"]
```

实践建议：

1. 业务表里需要检索的 JSON 字段，优先用 `jsonb`；
2. 需要保留原始报文、键顺序、重复键或精确文本格式的字段，用 `json`；
3. 不要把所有字段都塞进 JSON。经常用于 `WHERE`、`JOIN`、`GROUP BY` 或外键约束的字段，应优先建普通关系列；
4. JSON 只负责“半结构化、变化频繁、按文档读取”的部分，核心业务约束仍然用关系模型和约束表达。

---

## 15.2 JSON/JSONB 基础操作

### 15.2.1 创建 JSON、校验 JSON 与 SQL/JSON 构造器

最简单的创建方式是使用 JSON 字面量并加上类型转换：

```sql
SELECT '{"a": 1, "b": [2, 3]}'::json AS json_value,
       '{"a": 1, "b": [2, 3]}'::jsonb AS jsonb_value;
```

PostgreSQL 也提供 `to_json`、`to_jsonb`、`json_build_object`、`jsonb_build_object`、`json_build_array` 等函数。SQL/JSON 标准构造器从 PostgreSQL 16 开始可用：

```sql
SELECT json_object('name' VALUE '张伟', 'age' VALUE 30) AS obj1,
       json_object('name': '李娜', 'age': 28) AS obj2,
       json_object('a' VALUE 1, 'b' VALUE NULL) AS with_null,
       json_object('a' VALUE 1, 'b' VALUE NULL ABSENT ON NULL) AS absent_null,
       json_object('a' VALUE 1, 'b' VALUE NULL NULL ON NULL) AS null_on_null;
```

```text
             obj1              |             obj2              |       with_null       | absent_null |     null_on_null      
-------------------------------+-------------------------------+-----------------------+-------------+-----------------------
 {"name" : "张伟", "age" : 30} | {"name" : "李娜", "age" : 28} | {"a" : 1, "b" : null} | {"a" : 1}   | {"a" : 1, "b" : null}
(1 row)
```

`VALUE` 和冒号 `:` 两种写法等价；默认是 `NULL ON NULL`，即 SQL NULL 会变成 JSON `null`。使用 `ABSENT ON NULL` 时，SQL NULL 对应的键会从结果对象中省略。注意区分：

- SQL NULL：没有值；
- JSON `null`：一个名为 `null` 的 JSON 值。

`json_array` 用于构造 JSON 数组：

```sql
SELECT json_array(1, 'two', NULL, true) AS arr,
       json_array(1, NULL, 2 ABSENT ON NULL) AS arr_absent,
       json_array(1, NULL, 2 NULL ON NULL) AS arr_null;
```

```text
       arr        | arr_absent |   arr_null   
------------------+------------+--------------
 [1, "two", true] | [1, 2]     | [1, null, 2]
(1 row)
```

`json_array` 也可以接子查询：

```sql
SELECT json_array(SELECT order_id FROM shop.json_orders WHERE status = 'paid' ORDER BY order_id) AS paid_ids,
       json_array(SELECT order_id FROM shop.json_orders WHERE false) AS empty_array;
```

```text
   paid_ids   | empty_array 
--------------+-------------
 [1, 3, 5, 7] | []
(1 row)
```

> **PostgreSQL 19 行为变化**：`json_array()` 的子查询没有返回任何行时，返回空 JSON 数组 `[]`；PostgreSQL 18 及更早版本返回 `NULL`。升级时如果依赖了旧的 `NULL` 行为，需要检查相关查询。

`json_scalar` 把一个 SQL 标量转换成 JSON 标量；`json_serialize` 把 SQL/JSON 表达式序列化成字符串或字节串：

```sql
SELECT json_scalar(42) AS scalar_num,
       json_scalar('hello') AS scalar_str,
       json_scalar(NULL) AS scalar_null;
```

```text
 scalar_num | scalar_str | scalar_null 
------------+------------+-------------
 42         | "hello"    | 
(1 row)
```

```sql
SELECT json_serialize('{ "a" : 1 } ' RETURNING bytea) AS bytea_serialized,
       json_serialize('{"a": 1}'::json) AS json_serialized;
```

```text
      bytea_serialized      | json_serialized 
----------------------------+-----------------
 \x7b20226122203a2031207d20 | {"a": 1}
(1 row)
```

`json()` 构造器可以校验并规范化 JSON 文本，还可以用 `WITH UNIQUE KEYS` 检查重复键：

```sql
SELECT json('{"a": 1, "b": 2}') AS no_dup,
       json('{"a": 1, "b": 2}' WITH UNIQUE KEYS) AS unique_ok,
       json('{"a": 1, "a": 2}' WITHOUT UNIQUE KEYS) AS dup_without_unique;
```

```text
      no_dup      |    unique_ok     | dup_without_unique 
------------------+------------------+--------------------
 {"a": 1, "b": 2} | {"a": 1, "b": 2} | {"a": 1, "a": 2}
(1 row)
```

带 `WITH UNIQUE KEYS` 的重复键会报错：

```text
SELECT json('{"a": 1, "a": 2}' WITH UNIQUE KEYS);
-- ERROR:  duplicate JSON object key value
```

`IS JSON` 谓词（PostgreSQL 16+）可以判断一个字符串是否是合法 JSON，还可以限定类型和唯一键：

```sql
SELECT '{"a": 1}' IS JSON AS is_json,
       '[1, 2]' IS JSON ARRAY AS is_array,
       '"x"' IS JSON SCALAR AS is_scalar,
       '{"a": 1, "a": 2}' IS JSON OBJECT WITH UNIQUE KEYS AS unique_keys,
       'not json' IS JSON AS not_json;
```

```text
 is_json | is_array | is_scalar | unique_keys | not_json 
---------+----------+-----------+-------------+----------
 t       | t        | t         | f           | f
(1 row)
```

传统的构造函数仍然很好用，尤其是在应用代码或 PL/pgSQL 里动态拼装对象时：

```sql
SELECT jsonb_build_object('name', '张伟', 'tags', jsonb_build_array('SQL', 'PostgreSQL')) AS built_obj,
       json_build_object('name', '李娜', 'age', 28) AS built_json_obj,
       json_build_array(1, 'two', NULL) AS built_arr;
```

```text
                    built_obj                    |        built_json_obj         |    built_arr     
-------------------------------------------------+-------------------------------+------------------
 {"name": "张伟", "tags": ["SQL", "PostgreSQL"]} | {"name" : "李娜", "age" : 28} | [1, "two", null]
(1 row)
```

`to_jsonb` 可以把整行记录转换成 JSON 对象：

```sql
SELECT to_jsonb(ROW(1, 'x', true)) AS row_jsonb,
       to_json(ROW(1, 'x', true)) AS row_json;
```

```text
            row_jsonb             |          row_json           
----------------------------------+-----------------------------
 {"f1": 1, "f2": "x", "f3": true} | {"f1":1,"f2":"x","f3":true}
(1 row)
```

### 15.2.2 提取运算符：`->`、`->>`、`#>`、`#>>`

四个最常用的提取运算符：

- `->`：按 key 或数组下标提取，返回 `jsonb`（或 `json`）；
- `->>`：按 key 或数组下标提取，返回 `text`；
- `#>`：按路径数组提取，返回 `jsonb`；
- `#>>`：按路径数组提取，返回 `text`。

```sql
SELECT order_id,
       payload -> 'shipping' ->> 'city' AS city,
       payload #>> '{shipping,method}' AS method,
       payload -> 'items' -> 0 ->> 'name' AS first_item,
       payload -> 'items' -> 0 ->> 'qty' AS first_qty
FROM shop.json_orders
WHERE order_id = 1;
```

```text
 order_id | city |  method  |   first_item    | first_qty 
----------+------+----------+-----------------+-----------
        1 | 北京 | standard | PostgreSQL 实战 | 2
(1 row)
```

路径数组 `'{shipping,method}'` 表示先进入 `shipping` 对象，再取 `method` 键；数组下标从 0 开始，例如 `payload -> 'items' -> 0` 表示第一件商品。

提取不存在的键不会报错，而是返回 SQL NULL。更微妙的是：**键不存在**和**键的值是 JSON `null`**，用 `->>` 看起来都是 NULL：

```sql
SELECT order_id,
       payload -> 'coupon' ->> 'code' AS coupon_code,
       payload -> 'coupon' ->> 'code' IS NULL AS coupon_code_is_null
FROM shop.json_orders
WHERE order_id IN (1, 2, 3)
ORDER BY order_id;
```

```text
 order_id | coupon_code | coupon_code_is_null 
----------+-------------+---------------------
        1 | WELCOME10   | f
        2 |             | t
        3 |             | t
(3 rows)
```

订单 2 有 `"coupon": null`，订单 3 根本没有 `coupon` 键，结果都是 NULL。要区分它们，可以用 `?` 判断键是否存在，或者用 `jsonb_typeof` 查看 JSON 值的类型：

```sql
SELECT order_id,
       payload ? 'coupon' AS has_coupon_key,
       jsonb_typeof(payload -> 'coupon') AS coupon_type
FROM shop.json_orders
WHERE order_id IN (1, 2, 3)
ORDER BY order_id;
```

```text
 order_id | has_coupon_key | coupon_type 
----------+----------------+-------------
        1 | t              | object
        2 | t              | null
        3 | f              | 
(3 rows)
```

`jsonb_typeof` 对 JSON `null` 返回字符串 `'null'`，对不存在的键返回 SQL NULL。

### 15.2.3 判断与包含：`@>`、`<@`、`?`、`?|`、`?&`

`jsonb` 提供了一组判断运算符：

| 运算符 | 含义 |
|---|---|
| `@>` | 左边是否包含右边 |
| `<@` | 左边是否被右边包含 |
| `?` | 是否存在指定的顶层键（或字符串元素） |
| `?\|` | 是否存在数组中的任意一个键 |
| `?&` | 是否同时存在数组中的所有键 |

`@>` 是 JSONB 查询和 GIN 索引最常用的运算符：

```sql
SELECT order_id
FROM shop.json_orders
WHERE payload @> '{"shipping": {"city": "北京"}}'::jsonb
ORDER BY order_id;
```

```text
 order_id 
----------
        1
        7
(2 rows)
```

`@>` 对对象做“包含”判断：右边的键值对必须全部出现在左边；数组默认按“包含所有元素”判断，而不是按顺序逐个比较。方向不要写反：

```sql
SELECT '{"a": 1}'::jsonb <@ '{"a": 1, "b": 2}'::jsonb AS contained,
       '{"a": 1, "b": 2}'::jsonb @> '{"a": 1}'::jsonb AS contains;
```

```text
 contained | contains 
-----------+----------
 t         | t
(1 row)
```

`?` 只检查顶层键或字符串元素，不会递归查找：

```sql
SELECT order_id,
       payload ? 'coupon' AS has_coupon,
       payload ?| array['coupon', 'refund_reason'] AS has_coupon_or_refund,
       payload ?& array['shipping', 'items'] AS has_shipping_and_items
FROM shop.json_orders
WHERE order_id IN (1, 2, 8)
ORDER BY order_id;
```

```text
 order_id | has_coupon | has_coupon_or_refund | has_shipping_and_items 
----------+------------+----------------------+------------------------
        1 | t          | t                    | t
        2 | t          | t                    | t
        8 | f          | t                    | t
(3 rows)
```

订单 2 的 `coupon` 值是 `null`，但键本身存在，所以 `payload ? 'coupon'` 仍然是 `true`。这一点在写“有没有优惠券”这类业务条件时尤其要注意：如果业务语义是“优惠券对象存在且 code 非空”，应写成 `payload -> 'coupon' ->> 'code' IS NOT NULL` 或 `JSON_EXISTS(payload, '$.coupon.code')`，而不是只看 `? 'coupon'`。

### 15.2.4 修改、删除与展开 JSONB

`jsonb` 支持用运算符和函数原地修改文档。注意：这些操作返回的是**新值**，不会自动写回表；要持久化必须执行 `UPDATE ... SET payload = ...`。

```sql
SELECT '{"a": 1, "b": {"x": 10}}'::jsonb || '{"b": {"y": 20}, "c": 3}'::jsonb AS merged,
       '{"a": 1, "b": 2}'::jsonb - 'b' AS removed_key,
       '{"a": {"b": 1, "c": 2}}'::jsonb #- '{a,b}' AS removed_path,
       '{"items": [1, 2, 3]}'::jsonb #- '{items,1}' AS removed_array_item;
```

```text
                  merged                   | removed_key |    removed_path     | removed_array_item 
-------------------------------------------+-------------+---------------------+--------------------
 {"a": 1, "b": {"y": 20}, "c": 3}          | {"a": 1}    | {"a": {"c": 2}}     | {"items": [1, 3]}
(1 row)
```

`||` 是**顶层浅合并**：右侧的同名键会整体替换左侧的值，不会递归合并嵌套对象。上面的 `b` 从 `{"x": 10}` 整个变成了 `{"y": 20}`，而不是 `{"x": 10, "y": 20}`。需要递归或按路径修改时，使用 `jsonb_set`。

```sql
SELECT jsonb_set('{"a": 1, "b": {"x": 10}}'::jsonb, '{b,y}', '20') AS set_nested,
       jsonb_set('{"a": 1, "b": {"x": 10}}'::jsonb, '{b,y}', '20', false) AS set_no_create,
       jsonb_set('{"a": 1}'::jsonb, '{b,c}', '"new"', true) AS missing_intermediate;
```

```text
        set_nested        |     set_no_create      | missing_intermediate 
--------------------------+------------------------+----------------------
 {"a": 1, "b": {"x": 10, "y": 20}} | {"a": 1, "b": {"x": 10}} | {"a": 1}
(1 row)
```

`jsonb_set(target, path, new_value, create_missing)` 的第四个参数默认是 `true`。即使 `create_missing` 为 `true`，它也只会创建路径**最后一级**键；如果中间键 `b` 不存在，`{b,c}` 不会被自动补成 `{"b": {"c": "new"}}`，而是保持原文档不变。要创建多级路径，需要先补齐中间对象，或使用多次 `jsonb_set`。

`jsonb_set_lax` 是 `jsonb_set` 的 NULL 友好版本，它额外接受 `null_value_treatment` 参数：

```sql
SELECT jsonb_set_lax('{"a": 1}'::jsonb, '{a}', NULL, true, 'delete_key') AS deleted,
       jsonb_set_lax('{"a": 1}'::jsonb, '{a}', NULL, true, 'use_json_null') AS json_null,
       jsonb_set_lax('{"a": 1}'::jsonb, '{a}', NULL, true, 'return_target') AS target;
```

```text
  deleted  |  json_null  |  target  
-----------+-------------+----------
 {}        | {"a": null} | {"a": 1}
(1 row)
```

可用的处理方式包括 `delete_key`、`use_json_null`、`return_target`、`raise_exception`；默认是 `use_json_null`。如果传入非法值会报错；选择 `raise_exception` 且 `new_value` 为 NULL 时会抛出异常：

```text
SELECT jsonb_set_lax('{"a": 1}'::jsonb, '{a}', NULL, true, 'raise_exception');
-- ERROR:  JSON value must not be null
-- DETAIL:  Exception was raised because null_value_treatment is "raise_exception".
-- HINT:  To avoid this error, use a different null_value_treatment.
```

`jsonb_insert` 用于向数组插入元素，或在对象中插入新键：

```sql
SELECT jsonb_insert('{"items": [1, 3]}'::jsonb, '{items,1}', '2') AS inserted_before,
       jsonb_insert('{"items": [1, 3]}'::jsonb, '{items,1}', '2', true) AS inserted_after,
       jsonb_insert('{"a": 1}'::jsonb, '{b}', '2') AS inserted_key;
```

```text
  inserted_before   |  inserted_after   | inserted_key 
--------------------+-------------------+--------------
 {"items": [1, 2, 3]} | {"items": [1, 3, 2]} | {"a": 1, "b": 2}
(1 row)
```

数组下标 `1` 表示插到当前下标 1 的元素之前；`insert_after = true` 时插到该元素之后。如果对象中已经存在同名键，`jsonb_insert` 不会覆盖，而是保持原值；覆盖请使用 `jsonb_set` 或 `||`。

删除 JSON 中的 `null` 值、格式化输出和查看类型：

```sql
SELECT jsonb_strip_nulls('{"a": 1, "b": null, "c": {"d": null, "e": 2}, "f": [1, null, 2]}'::jsonb) AS stripped,
       jsonb_strip_nulls('{"a": 1, "b": null, "c": {"d": null, "e": 2}, "f": [1, null, 2]}'::jsonb, true) AS stripped_strict;
```

```text
               stripped                |             stripped_strict              
---------------------------------------+-----------------------------------------
 {"a": 1, "c": {"e": 2}, "f": [1, null, 2]} | {"a": 1, "c": {"e": 2}, "f": [1, 2]}
(1 row)
```

`jsonb_strip_nulls` 默认只删除对象中的 `null` 键；第二个参数为 `true` 时，数组中的 `null` 元素也会被删除。`jsonb_pretty` 只影响显示，不改变存储：

```sql
SELECT jsonb_pretty('{"b": 1, "a": {"x": 2, "y": [3, 4]}}'::jsonb) AS pretty,
       jsonb_typeof('{"a": 1}'::jsonb) AS obj_type,
       jsonb_typeof('[1, 2]'::jsonb) AS arr_type,
       jsonb_typeof('"text"'::jsonb) AS str_type,
       jsonb_typeof('42'::jsonb) AS num_type,
       jsonb_typeof('true'::jsonb) AS bool_type,
       jsonb_typeof('null'::jsonb) AS null_type;
```

```text
        pretty         | obj_type | arr_type | str_type | num_type | bool_type | null_type 
-----------------------+----------+----------+----------+----------+-----------+-----------
 {                     | object   | array    | string   | number   | boolean   | null
     "a": {            |          |          |          |          |           | 
         "x": 2,       |          |          |          |          |           | 
         "y": [         |          |          |          |          |           | 
             3,         |          |          |          |          |           | 
             4          |          |          |          |          |           | 
         ]              |          |          |          |          |           | 
     },                 |          |          |          |          |           | 
     "b": 1             |          |          |          |          |           | 
 }                      |          |          |          |          |           | 
(1 row)
```

展开对象键值对和数组元素：

```sql
SELECT key, value, jsonb_typeof(value) AS value_type
FROM jsonb_each('{"a": 2, "b": "x", "c": true}'::jsonb)
ORDER BY key;
```

```text
 key | value | value_type 
-----+-------+------------
 a   | 2     | number
 b   | "x"   | string
 c   | true  | boolean
(3 rows)
```

```sql
SELECT key, value
FROM jsonb_each_text('{"a": 2, "b": "x", "c": true}'::jsonb)
ORDER BY key;
```

```text
 key | value 
-----+-------
 a   | 2
 b   | x
 c   | true
(3 rows)
```

`jsonb_each_text` 把值统一转成文本；对于嵌套对象或数组，文本仍是 JSON 形式。展开数组时，`jsonb_array_elements` 返回 `jsonb`，`jsonb_array_elements_text` 返回 `text`：

```sql
SELECT jsonb_array_elements_text('[1, "two", {"a": 3}]'::jsonb) AS elem;
```

```text
  elem  
--------
 1
 two
 {"a": 3}
(3 rows)
```

JSONB 也可以直接转换成关系行或记录。`jsonb_to_record` 适合单行，`jsonb_to_recordset` 适合数组中的多行：

```sql
SELECT *
FROM jsonb_to_record('{"sku": "BK-001", "qty": 2, "name": "PostgreSQL 实战"}'::jsonb)
     AS t(sku text, qty integer, name text);
```

```text
  sku   | qty |      name       
--------+-----+-----------------
 BK-001 |   2 | PostgreSQL 实战
(1 row)
```

```sql
SELECT *
FROM jsonb_to_recordset('[{"sku": "BK-001", "qty": 2}, {"sku": "BK-002", "qty": 1}]'::jsonb)
     AS t(sku text, qty integer);
```

```text
  sku   | qty 
--------+-----
 BK-001 |   2
 BK-002 |   1
(2 rows)
```

`json_to_recordset` 用于 `json` 类型；`jsonb_populate_record` 则可以把 JSON 对象映射到某张表的行类型，缺失列取默认值或 NULL：

```sql
SELECT (jsonb_populate_record(
    NULL::shop.json_orders,
    '{"order_id": 99, "customer": "测试", "status": "paid", "payload": {"x": 1}, "created_at": "2025-04-01"}'
)).*;
```

```text
 order_id | customer | status | payload | created_at 
----------+----------+--------+---------+------------
       99 | 测试     | paid   | {"x": 1} | 2025-04-01
(1 row)
```

### 15.2.5 日期、数字与 JSON 的边界

JSON 只有字符串、数字、布尔、null、数组和对象六种类型，没有日期、时间或 decimal 类型。日期通常以字符串保存，读取时再转换；不要在 JSON 里混用“带时区字符串”和“不带时区字符串”而期望自动对齐。

```sql
SELECT ('2025-01-10T08:30:00+08:00'::timestamptz) AS ts,
       jsonb_build_object('created_at', now(), 'amount', 12.50) AS row_json;
```

`jsonb_build_object` 会把 `timestamptz` 转成 ISO 风格字符串，把 numeric 转成 JSON 数字。数值精度在 JSON 内部按 numeric 处理，但一旦转成 JavaScript 的 `number` 或 `double precision`，超过 2^53 的整数可能丢失精度。跨系统传输大整数（如雪花 ID）时，建议用字符串保存，而不是 JSON 数字。

---

## 15.3 JSONPath：用路径表达式查询 JSONB

PostgreSQL 的 `jsonb` 支持 SQL/JSON 路径语言（JSONPath）。路径表达式以 `$` 表示根，`.` 访问对象键，`[*]` 展开数组，`?` 进行过滤。它比层层 `->` 更紧凑，尤其适合“任意元素满足条件”和“深层路径”查询。

### 15.3.1 基本路径、数组展开与过滤

```sql
SELECT jsonb_path_query(payload, '$.items[*].name') AS item_name
FROM shop.json_orders
WHERE order_id = 1;

SELECT jsonb_path_query(payload, '$.items[*] ? (@.qty >= 2).name') AS bulk_item
FROM shop.json_orders
WHERE order_id = 1;

SELECT jsonb_path_query_array(payload, '$.items[*].sku') AS skus,
       jsonb_path_query_first(payload, '$.items[0].name') AS first_name
FROM shop.json_orders
WHERE order_id = 1;
```

```text
   item_name   
---------------
 "PostgreSQL 实战"
 "SQL 进阶"
(2 rows)

   bulk_item   
---------------
 "PostgreSQL 实战"
(1 row)

     skus     |    first_name    
--------------+------------------
 ["BK-001", "BK-002"] | "PostgreSQL 实战"
(1 row)
```

`jsonb_path_query` 返回多行，每行是匹配到的一个 JSON 值；`jsonb_path_query_array` 把全部匹配收集成一个 JSON 数组；`jsonb_path_query_first` 只返回第一个匹配。匹配结果是 JSON 值，因此字符串带双引号；需要纯文本时，可以用 `#>> '{}'`，或使用下一节的 `JSON_VALUE` / `JSON_QUERY`。

```sql
SELECT jsonb_path_query(payload, '$.items[*].name') #>> '{}' AS item_name
FROM shop.json_orders
WHERE order_id = 1;
```

```text
   item_name   
---------------
 PostgreSQL 实战
 SQL 进阶
(2 rows)
```

判断“是否存在满足条件的元素”，通常用 `jsonb_path_exists`：

```sql
SELECT order_id,
       jsonb_path_exists(payload, '$.items[*] ? (@.price >= 100)') AS has_expensive,
       jsonb_path_exists(payload, '$.coupon') AS has_coupon,
       jsonb_path_exists(payload, '$.coupon.code') AS has_coupon_code
FROM shop.json_orders
WHERE order_id IN (1, 2, 3, 5)
ORDER BY order_id;
```

```text
 order_id | has_expensive | has_coupon | has_coupon_code 
----------+---------------+------------+-----------------
        1 | f             | t          | t
        2 | t             | f          | f
        3 | f             | f          | f
        5 | f             | t          | t
(4 rows)
```

这张表揭示了一个重要的语义差异：

- `$.coupon` 只要求 `coupon` 键存在；订单 2 的值是 JSON `null`，所以 `has_coupon` 为 `true`；
- `$.coupon.code` 要求 `coupon` 是对象且包含 `code`；订单 2 的 `coupon` 为 `null`，所以 `has_coupon_code` 为 `false`。

如果业务条件是“有可用优惠券”，应使用后者，或在 SQL 中显式判断 `jsonb_typeof(payload -> 'coupon') = 'object'`。

### 15.3.2 strict 与 lax 模式

JSONPath 有两种模式：

- **lax**（默认）：对结构不匹配比较宽容，例如对非数组使用 `[*]`、对不存在的路径返回空结果；许多类型错误会被抑制。
- **strict**：结构不匹配或缺少键时直接报错，适合数据质量检查或“必须存在”的断言。

```sql
SELECT jsonb_path_query('{"a": 1}'::jsonb, 'lax $.missing') AS lax_missing;
```

```text
 lax_missing 
-------------
(0 rows)
```

```text
SELECT jsonb_path_query('{"a": 1}'::jsonb, 'strict $.missing');
-- ERROR:  JSON object does not contain key "missing"
```

在 lax 模式下，某些路径还会出现“自动拆包”行为。例如对数组使用 `$.a`，lax 会尝试对数组元素逐个取 `a`；而 strict 会要求 `$.a` 的输入确实是对象。写复杂路径时，如果希望错误尽早暴露，使用 strict；如果只是从半结构化数据中“尽量提取”，使用 lax 并配合 `JSON_EXISTS` 判断。

### 15.3.3 传递变量

路径中的比较值可以写成变量，再通过第三个参数传入 JSON 对象。这样可以在不拼接 SQL 字符串的情况下参数化 JSONPath：

```sql
SELECT order_id
FROM shop.json_orders
WHERE jsonb_path_exists(
    payload,
    '$.shipping ? (@.city == $city)',
    '{"city": "北京"}'::jsonb
)
ORDER BY order_id;
```

```text
 order_id 
----------
        1
        7
(2 rows)
```

变量值本身是 JSON；如果变量是字符串，在路径里用 `$city`，在传入对象中写 `"北京"`。`jsonb_path_query`、`jsonb_path_exists`、`jsonb_path_match` 等都支持变量参数。注意：**strict/lax 是路径字符串的一部分，不是函数的第三个参数**；第三个参数始终是变量对象。不要写成 `jsonb_path_query(payload, '$.a', true)`，那会把 `true` 当成变量对象并报类型错误。

### 15.3.4 运算、过滤与常用方法

JSONPath 支持算术运算、比较运算、逻辑运算、正则匹配和若干类型转换方法：

| 表达式 | 作用 |
|---|---|
| `@` | 当前正在检查的值 |
| `$` | 根值 |
| `@.price > 100` | 比较 |
| `@.qty * @.price` | 算术 |
| `&&`、`||`、`!` | 逻辑与、或、非 |
| `like_regex "pattern" flag "i"` | 正则匹配 |
| `@.type()` | 返回类型名字符串 |
| `@.size()` | 数组、对象或字符串的大小 |
| `@.double()`、`@.string()` | 转成 double / 字符串 |
| `@.datetime()`、`@.datetime("YYYY-MM-DD")` | 转成日期时间字符串 |
| `@.keyvalue()` | 把对象展开为 key/value 对象 |

```sql
SELECT jsonb_path_query('[1, 2, 3]'::jsonb, 'lax $[*] ? (@ > 1)') AS gt_one,
       jsonb_path_query('{"a": 1, "b": 2}'::jsonb, '$.keyvalue()') AS kv,
       jsonb_path_query('["abc", "def"]'::jsonb, '$[*] ? (@ like_regex "^a" flag "i")') AS regex_hit;
```

```text
 gt_one |            kv             | regex_hit 
--------+---------------------------+-----------
 2      | {"id": 0, "key": "a", "value": 1} | "abc"
 3      | {"id": 1, "key": "b", "value": 2} | 
(2 rows)
```

```sql
SELECT jsonb_path_query('{"a": 1}'::jsonb, '$.a.type()') AS type_name,
       jsonb_path_query('{"a": "hello"}'::jsonb, '$.a.upper()') AS upper_name,
       jsonb_path_query('{"a": [1, 2, 3]}'::jsonb, '$.a.size()') AS array_size,
       jsonb_path_query('{"a": 1}'::jsonb, '$.a.double()') AS as_double,
       jsonb_path_query('{"a": 1}'::jsonb, '$.a.string()') AS as_string,
       jsonb_path_query('{"d": "2025-01-10"}'::jsonb, '$.d.datetime()') AS as_datetime;
```

```text
 type_name | upper_name | array_size | as_double | as_string | as_datetime 
-----------+------------+------------+-----------+-----------+-------------
 "number"  | "HELLO"    | 3          | 1         | "1"       | "2025-01-10"
(1 row)
```

更多字符串方法包括 `lower()`、`initcap()`、`replace()`、`split_part()`、`ltrim()`、`rtrim()`、`btrim()`；数值方法包括 `abs()`、`ceiling()`、`floor()`、`bigint()`、`integer()`、`number()`、`decimal(p,s)`。它们让很多原本需要在 SQL 里嵌套多个函数才能完成的值转换，可以直接在路径里表达。

`like_regex` 使用正则表达式；模式中的反斜杠在 SQL 字符串里需要写成两个（`\\`）。`flag` 支持 `i`（忽略大小写）、`m`（多行）、`s`（点匹配换行）、`q`（把模式当字面量）等。

### 15.3.5 `@?` 与 `@@`

除了函数形式，PostgreSQL 还提供两个 JSONPath 运算符：

- `jsonb @? jsonpath`：是否存在匹配的路径；等价于 `jsonb_path_exists`；
- `jsonb @@ jsonpath`：路径谓词是否为 true；等价于 `jsonb_path_match`。

```sql
SELECT order_id
FROM shop.json_orders
WHERE payload @? '$.items[*] ? (@.price > 100)'
ORDER BY order_id;
```

```text
 order_id 
----------
        2
        7
(2 rows)
```

```sql
SELECT count(*)
FROM shop.json_products
WHERE attributes @@ '$.specs.warranty == 5';
```

```text
 count 
-------
  1667
(1 row)
```

`@?` 适合“存在某个元素/路径”的判断，`@@` 适合“路径谓词返回布尔值”的判断。它们都能使用 `jsonb_path_ops` GIN 索引，但使用方式受索引操作符类限制，下一节会详细说明。

另外，`jsonb_path_exists_tz`、`jsonb_path_match_tz`、`jsonb_path_query_tz` 等带 `_tz` 后缀的版本支持带时区的日期时间比较。它们属于 stable 函数，不能直接用于普通索引表达式；如果查询涉及 `timestamptz` 比较，需要留意这一点。

---

## 15.4 SQL/JSON 查询函数：JSON_EXISTS、JSON_QUERY、JSON_VALUE

PostgreSQL 17 引入了 SQL/JSON 标准的三个查询函数：`JSON_EXISTS`、`JSON_QUERY` 和 `JSON_VALUE`。它们把“判断存在”“取出 JSON 片段”“取出标量值”分成三个语义清晰的函数，并且统一支持 `PASSING`、`ON EMPTY` 和 `ON ERROR`。

### 15.4.1 JSON_EXISTS：判断路径是否存在

`JSON_EXISTS(context, path ...)` 返回布尔值。默认是 `FALSE ON ERROR`；可以用 `TRUE ON ERROR`、`FALSE ON ERROR` 或 `UNKNOWN ON ERROR` 显式指定。

```sql
SELECT order_id,
       JSON_EXISTS(payload, '$.coupon.code') AS has_coupon_code,
       JSON_EXISTS(payload, '$.coupon.code' FALSE ON ERROR) AS false_on_error,
       JSON_EXISTS(payload, '$.items[*] ? (@.qty >= 2)') AS has_bulk_item
FROM shop.json_orders
WHERE order_id IN (1, 2, 3)
ORDER BY order_id;
```

```text
 order_id | has_coupon_code | false_on_error | has_bulk_item 
----------+-----------------+----------------+---------------
        1 | t               | t              | t
        2 | f               | f              | t
        3 | f               | f              | t
(3 rows)
```

订单 2 的 `coupon` 是 JSON `null`，`$.coupon.code` 在 lax 模式下不匹配，因此 `JSON_EXISTS` 返回 `false`，不会报错。如果路径语法或结构在 strict 模式下出错，`ON ERROR` 决定返回 `TRUE`、`FALSE` 还是 `UNKNOWN`。

`PASSING` 用于传入变量。注意 SQL/JSON 标准语法中 `PASSING` 子句**没有逗号**分隔多个变量，变量之间用空格分隔：

```sql
SELECT order_id
FROM shop.json_orders
WHERE JSON_EXISTS(
    payload,
    '$.shipping ? (@.city == $city)'
    PASSING '北京' AS city
)
ORDER BY order_id;
```

```text
 order_id 
----------
        1
        7
(2 rows)
```

### 15.4.2 JSON_QUERY：取出 JSON 片段

`JSON_QUERY` 返回 JSON 值（默认 `jsonb`），适合取对象或数组。它比 `->` 更强大之处在于支持 `WRAPPER`、`QUOTES` 和 `ON EMPTY/ON ERROR`。

```sql
SELECT order_id,
       JSON_QUERY(payload, '$.shipping') AS shipping,
       JSON_QUERY(payload, '$.items[*].name') AS names_default,
       JSON_QUERY(payload, '$.items[*].name' WITH WRAPPER) AS names_wrapped
FROM shop.json_orders
WHERE order_id = 1;
```

```text
 order_id |              shipping               | names_default |          names_wrapped           
----------+-------------------------------------+---------------+----------------------------------
        1 | {"city": "北京", "method": "standard"} |               | ["PostgreSQL 实战", "SQL 进阶"]
(1 row)
```

这里 `names_default` 为 NULL 不是因为没有匹配，而是因为路径匹配到多个值，而默认不允许返回多值；默认的 `ON ERROR NULL` 把“多值错误”转成了 NULL。使用 `WITH WRAPPER` 后，多值被包装成 JSON 数组。`WRAPPER` 还有两种形式：

- `WITH CONDITIONAL WRAPPER`：只在结果多于一个值或需要时包装；
- `WITH UNCONDITIONAL WRAPPER`：无论单值多值都包装成数组。

```sql
SELECT JSON_QUERY('{"shipping": {"city": "北京"}}', '$.shipping' WITH UNCONDITIONAL WRAPPER) AS unconditional,
       JSON_QUERY('{"a": 1}', '$.missing' EMPTY OBJECT ON EMPTY) AS empty_obj,
       JSON_QUERY('{"a": [1, 2]}', '$.a[*]' EMPTY ARRAY ON ERROR) AS empty_arr;
```

```text
                unconditional                | empty_obj | empty_arr 
---------------------------------------------+-----------+-----------
 [{"city": "北京"}]                           | {}        | []
(1 row)
```

`JSON_QUERY` 的常用选项：

| 选项 | 作用 |
|---|---|
| `RETURNING jsonb` / `RETURNING json` / `RETURNING text` | 指定返回类型，默认 `jsonb` |
| `WITH [CONDITIONAL|UNCONDITIONAL] [ARRAY] WRAPPER` | 把结果包装成数组 |
| `WITHOUT WRAPPER` | 不包装（默认） |
| `KEEP QUOTES ON SCALAR STRING` | 保留字符串引号（默认） |
| `OMIT QUOTES ON SCALAR STRING` | 去掉标量字符串的引号；不能与 `WRAPPER` 同用 |
| `ERROR` / `NULL` / `EMPTY ARRAY` / `EMPTY OBJECT` / `DEFAULT expr` `ON EMPTY` | 路径无匹配时的行为 |
| `ERROR` / `NULL` / `EMPTY ARRAY` / `EMPTY OBJECT` / `DEFAULT expr` `ON ERROR` | 路径出错时的行为 |

注意 `RETURNING` 的位置：`RETURNING` 要写在 `OMIT QUOTES` 之前。例如：

```sql
SELECT JSON_QUERY('{"a": "hello"}', '$.a' RETURNING text OMIT QUOTES) AS unquoted;
```

```text
 unquoted 
----------
 hello
(1 row)
```

如果写成 `OMIT QUOTES RETURNING text`，会报语法错误。另一个容易混淆的点是：`RETURNING jsonb` 配合 `OMIT QUOTES` 不会得到“纯文本”，因为 `jsonb` 标量字符串本身仍然以 JSON 字符串形式存在；`OMIT QUOTES` 主要用于 `RETURNING text` 的场景。

`JSON_QUERY` 和 `JSON_VALUE` 对 JSON `null` 的处理不同：

```sql
SELECT JSON_QUERY('{"a": null}'::jsonb, '$.a') AS json_query_null,
       JSON_VALUE('{"a": null}'::jsonb, '$.a') AS json_value_null;
```

```text
 json_query_null | json_value_null 
-----------------+-----------------
 null            | 
(1 row)
```

`JSON_QUERY` 返回 JSON 值 `null`（在 psql 中显示为 `null`）；`JSON_VALUE` 返回 SQL NULL（显示为空）。这两者在 `IS NULL` 判断上结果相同，但传给应用层或再嵌入 JSON 时含义不同。

### 15.4.3 JSON_VALUE：取出标量值

`JSON_VALUE` 返回 SQL 标量（默认 `text`），适合取单个字符串、数字或布尔值。它要求路径匹配到标量；如果匹配到对象或数组，默认会报错（或按 `ON ERROR` 处理）。

```sql
SELECT order_id,
       JSON_VALUE(payload, '$.shipping.city') AS city,
       JSON_VALUE(payload, '$.coupon.code') AS coupon_code,
       JSON_VALUE(payload, '$.coupon.code' DEFAULT '无优惠' ON EMPTY) AS coupon_or_default
FROM shop.json_orders
WHERE order_id IN (1, 2, 3)
ORDER BY order_id;
```

```text
 order_id | city | coupon_code | coupon_or_default 
----------+------+-------------+-------------------
        1 | 北京 | WELCOME10   | WELCOME10
        2 | 上海 |             | 无优惠
        3 | 广州 |             | 无优惠
(3 rows)
```

`DEFAULT ... ON EMPTY` 只在路径没有匹配时生效。订单 2 的 `coupon` 是 JSON `null`，`$.coupon.code` 在 lax 模式下没有匹配，所以返回默认值。若要区分“JSON null”与“路径不存在”，可以先用 `JSON_QUERY` 或 `jsonb_typeof` 检查。

```sql
SELECT JSON_VALUE('{"a": "42"}'::jsonb, '$.a' RETURNING integer) AS as_int,
       JSON_VALUE('{"a": "x"}'::jsonb, '$.a' RETURNING integer DEFAULT -1 ON ERROR) AS default_on_error;
```

```text
 as_int | default_on_error 
--------+------------------
     42 |               -1
(1 row)
```

如果希望类型转换失败时抛错，使用 `ERROR ON ERROR`：

```text
SELECT JSON_VALUE('{"a": "x"}'::jsonb, '$.a' RETURNING integer ERROR ON ERROR);
-- ERROR:  invalid input syntax for type integer: "x"
```

`JSON_VALUE` 的 `ON EMPTY` 和 `ON ERROR` 可选值主要是 `ERROR`、`NULL` 和 `DEFAULT expr`。默认是 `NULL ON EMPTY` 和 `NULL ON ERROR`。但要注意：**context 参数本身不是合法 JSON 时的解析错误，不受 `ON ERROR` 控制**。例如：

```text
SELECT JSON_EXISTS('not json'::text, '$.a' FALSE ON ERROR);
-- ERROR:  invalid input syntax for type json
-- DETAIL:  Token "not" is invalid.
-- CONTEXT:  JSON data, line 1: not...
```

所以，如果 JSON 来自外部输入，应该先用 `IS JSON` 或 `::jsonb` 转换并捕获错误，再调用 SQL/JSON 函数。

---

## 15.5 JSON_TABLE：把 JSON 展开成关系表

`JSON_TABLE` 是 SQL/JSON 标准中用于“把 JSON 变成行和列”的函数，PostgreSQL 17 起支持。它比 `jsonb_array_elements` + `->>` 更适合结构固定的报表查询：列名、类型、路径和默认值都集中在一个 `COLUMNS` 子句里。

### 15.5.1 基本语法与列定义

简化语法如下：

```text
JSON_TABLE (
    context_item,
    path_expression
    [ PASSING value AS variable ... ]
    COLUMNS (
        name type [ FORMAT JSON ] [ PATH path ] [ WRAPPER ... ] [ QUOTES ... ] [ ON EMPTY ... ] [ ON ERROR ... ],
        name type EXISTS [ PATH path ] [ ON ERROR ... ],
        name type FOR ORDINALITY,
        NESTED [ PATH ] path COLUMNS ( ... )
    )
    [ ON ERROR ... ]
)
```

最常见的列定义有三类：

1. 普通列：`name type PATH '$.path'`，可带 `DEFAULT`、`ERROR`、`NULL` 等 `ON EMPTY/ON ERROR`；
2. 存在列：`name type EXISTS PATH '$.path'`，返回布尔值；
3. 序号列：`name FOR ORDINALITY`，从 1 开始编号。

如果省略 `PATH`，默认使用 `$.列名` 作为路径。例如 `name text` 等价于 `name text PATH '$.name'`。

```sql
SELECT p.person_id, jt.*
FROM shop.json_people p
CROSS JOIN LATERAL JSON_TABLE(
    p.profile,
    '$.skills[*]' COLUMNS (
        ord FOR ORDINALITY,
        skill text PATH '$.name',
        level integer PATH '$.level'
    )
) AS jt
ORDER BY p.person_id, jt.ord;
```

```text
 person_id | ord | skill  | level 
-----------+-----+--------+-------
         1 |   1 | SQL    |     5
         1 |   2 | Python |     4
         2 |   1 | 数据库 |     4
         2 |   2 | SQL    |     3
(4 rows)
```

`CROSS JOIN LATERAL` 让右侧的 `JSON_TABLE` 可以引用左侧的 `p.profile`。如果 JSON 数组为空，`CROSS JOIN` 会丢弃该父行；如果希望保留父行并把右侧列填 NULL，使用 `LEFT JOIN LATERAL ... ON true`。这一点和展开普通数组时完全一致。

### 15.5.2 EXISTS 列与默认值

```sql
SELECT jt.name, jt.has_python, jt.has_sql, jt.missing_phone
FROM shop.json_people p
CROSS JOIN LATERAL JSON_TABLE(
    p.profile,
    '$' COLUMNS (
        name text PATH '$.name',
        has_python boolean EXISTS PATH '$.skills[*] ? (@.name == "Python")',
        has_sql boolean EXISTS PATH '$.skills[*] ? (@.name == "SQL")',
        missing_phone text EXISTS PATH '$.phones[999]'
    )
) AS jt
ORDER BY jt.name;
```

```text
  name  | has_python | has_sql | missing_phone 
-----------+------------+---------+---------------
 张伟   | t          | t       | f
 李娜   | f          | t       | f
(2 rows)
```

列名和路径可以不同，但列类型必须能接受路径返回的值。如果写成 `person_id integer PATH '$.name'`，把中文名字转成整数会失败；此时若未指定 `ON ERROR`，查询会报错，指定 `DEFAULT ... ON ERROR` 或 `NULL ON ERROR` 可以兜底。

```sql
SELECT jt.*
FROM shop.json_people p
CROSS JOIN LATERAL JSON_TABLE(
    p.profile,
    '$' COLUMNS (
        name text PATH '$.name',
        missing text PATH '$.missing' DEFAULT '无' ON EMPTY,
        has_python boolean EXISTS PATH '$.skills[*] ? (@.name == "Python")'
    )
) AS jt
ORDER BY jt.name;
```

```text
  name  | missing | has_python 
--------+---------+------------
 张伟   | 无      | t
 李娜   | 无      | f
(2 rows)
```

`ON EMPTY` 处理路径没有匹配；`ON ERROR` 处理结构/类型错误。对于 `EXISTS` 列，只支持 `TRUE`、`FALSE`、`UNKNOWN`、`ERROR` 等 `ON ERROR` 选项，不支持 `DEFAULT`。

### 15.5.3 NESTED：嵌套路径与兄弟路径

`NESTED` 用于在同一个父行下展开嵌套数组。最需要注意的行为是：**多个兄弟 `NESTED` 路径之间是 UNION（并集）关系，而不是笛卡尔积**。

```sql
SELECT jt.*
FROM shop.json_people p
CROSS JOIN LATERAL JSON_TABLE(
    p.profile,
    '$' COLUMNS (
        name text PATH '$.name',
        NESTED PATH '$.phones[*]' COLUMNS (phone text PATH '$'),
        NESTED PATH '$.addresses[*]' COLUMNS (city text PATH '$.city')
    )
) AS jt
WHERE p.person_id = 1
ORDER BY jt.name, jt.phone NULLS LAST, jt.city NULLS LAST;
```

```text
 name |   phone     | city 
------+-------------+------
 张伟 | 13800000001 | 
 张伟 | 13900000002 | 
 张伟 |             | 北京
 张伟 |             | 上海
(4 rows)
```

张伟有 2 个电话和 2 个地址；如果是笛卡尔积会得到 4 行，但这里得到的是 2 + 2 = 4 行——看起来数字相同，但行结构不同：每个电话行只填 `phone`，`city` 为 NULL；每个地址行只填 `city`，`phone` 为 NULL。这正是 UNION 语义。李娜有 1 个电话和 1 个地址，会得到 2 行。多个 `NESTED` 的结果按各分支行数相加，而不是相乘。

如果确实需要笛卡尔积，可以在 `COLUMNS` 中把一个嵌套数组作为普通列提取，再在外层用 `jsonb_array_elements` 展开；但这通常不是 JSON_TABLE 的设计意图。理解 UNION 语义可以避免报表中出现意外的重复或缺失行。

### 15.5.4 与订单明细关联

把订单的 `payload.items` 展开成行，是 JSON_TABLE 最典型的用法：

```sql
SELECT o.order_id, jt.sku, jt.name, jt.qty, jt.price
FROM shop.json_orders o
CROSS JOIN LATERAL JSON_TABLE(
    o.payload,
    '$.items[*]' COLUMNS (
        sku text PATH '$.sku',
        name text PATH '$.name',
        qty integer PATH '$.qty',
        price numeric PATH '$.price'
    )
) AS jt
WHERE o.status = 'paid'
ORDER BY o.order_id, jt.sku;
```

```text
 order_id |  sku   |      name       | qty | price  
----------+--------+-----------------+-----+--------
        1 | BK-001 | PostgreSQL 实战 |   2 |  79.00
        1 | BK-002 | SQL 进阶        |   1 |  99.00
        3 | BK-001 | PostgreSQL 实战 |   1 |  79.00
        3 | BK-004 | SQL 必知必会    |   3 |  45.00
        5 | BK-002 | SQL 进阶        |   1 |  99.00
        7 | BK-003 | 数据库系统概念  |   1 | 128.00
(6 rows)
```

订单 4 的 `items` 是空数组，而且状态是 `cancelled`，所以没有出现在结果中。`CROSS JOIN` 会自动跳过空数组对应的父行；如果要做“所有订单都保留、空数组显示 0 行明细”的报表，应使用 `LEFT JOIN LATERAL` 并在聚合时用 `COALESCE` 处理 NULL。

`JSON_TABLE` 的 `COLUMNS` 还支持 `FORMAT JSON`（把子对象保留为 JSON 而不是转成文本）、`WRAPPER`、`QUOTES` 以及列级 `ON EMPTY/ON ERROR`。这些选项与 `JSON_QUERY` 类似；例如 `name text FORMAT JSON PATH '$.name'` 会得到带 JSON 引号的字符串，而不是去引号的文本。

---

## 15.6 聚合、展开与报表

### 15.6.1 json_agg、jsonb_agg 与对象聚合

`json_agg` 和 `jsonb_agg` 把多行聚合成 JSON 数组；`json_object_agg` 和 `jsonb_object_agg` 把“键值对”聚合成对象。聚合函数中的 `ORDER BY` 决定数组元素或对象键的顺序，不能依赖输入表的物理顺序。

```sql
SELECT json_agg(order_id ORDER BY order_id) AS json_ids,
       jsonb_agg(order_id ORDER BY order_id) AS jsonb_ids
FROM shop.json_orders
WHERE order_id <= 3;
```

```text
  json_ids  |  jsonb_ids  
------------+-------------
 [1, 2, 3]  | [1, 2, 3]
(1 row)
```

```sql
SELECT json_object_agg(order_id, customer ORDER BY order_id) AS json_obj,
       jsonb_object_agg(order_id, customer ORDER BY order_id) AS jsonb_obj
FROM shop.json_orders
WHERE order_id <= 3;
```

```text
            json_obj             |           jsonb_obj            
---------------------------------+--------------------------------
 { "1" : "张伟", "2" : "李娜", "3" : "王强" } | {"1": "张伟", "2": "李娜", "3": "王强"}
(1 row)
```

`json_object_agg` 的键会被转成文本；如果键是整数，输出中的键带双引号。重复键的处理方式不同：

```sql
SELECT json_object_agg(k, v) AS json_dup,
       jsonb_object_agg(k, v) AS jsonb_dup
FROM (VALUES ('a', 1), ('a', 2)) AS t(k, v);
```

```text
    json_dup     | jsonb_dup 
-----------------+-----------
 { "a" : 1, "a" : 2 } | {"a": 2}
(1 row)
```

`json_object_agg` 保留重复键，`jsonb_object_agg` 后者覆盖前者。业务上应尽量避免重复键；如果重复键代表数据错误，应在聚合前用 `GROUP BY` 或约束消除。

PostgreSQL 16 起还提供 SQL/JSON 标准聚合函数 `JSON_ARRAYAGG` 和 `JSON_OBJECTAGG`，它们支持 `RETURNING`、`WITH UNIQUE KEYS` 等标准选项；`JSON_ARRAYAGG` 还支持 `ORDER BY`：

```sql
SELECT JSON_ARRAYAGG(order_id ORDER BY order_id) AS arr,
       JSON_OBJECTAGG(order_id : customer) AS obj,
       JSON_OBJECTAGG(order_id : customer WITH UNIQUE KEYS) AS obj_unique
FROM shop.json_orders
WHERE order_id <= 3;
```

```text
    arr    |               obj               |           obj_unique            
-----------+---------------------------------+---------------------------------
 [1, 2, 3] | { "1" : "张伟", "2" : "李娜", "3" : "王强" } | { "1" : "张伟", "2" : "李娜", "3" : "王强" }
(1 row)
```

`JSON_OBJECT('a' VALUE 1, 'b' VALUE NULL RETURNING jsonb)` 和 `JSON_ARRAY(1, 2, 3 RETURNING text)` 也支持 `RETURNING`：

```sql
SELECT JSON_OBJECT('a' VALUE 1, 'b' VALUE NULL RETURNING jsonb) AS obj,
       JSON_ARRAY(1, 2, 3 RETURNING text) AS arr_text;
```

```text
           obj            | arr_text 
----------------------------+----------
 {"a": 1, "b": null}        | [1, 2, 3]
(1 row)
```

### 15.6.2 展开数组并保留父行

把订单明细展开成行，有两种常见写法：

1. `jsonb_array_elements` + `WITH ORDINALITY`；
2. `JSON_TABLE`。

`jsonb_array_elements` 的优点是简单、适用于结构不固定的数组；`JSON_TABLE` 的优点是列定义清晰、支持默认值和错误处理。

```sql
SELECT o.order_id,
       t.ord,
       t.item ->> 'name' AS item_name,
       (t.item ->> 'qty')::integer AS qty
FROM shop.json_orders o
CROSS JOIN LATERAL jsonb_array_elements(o.payload -> 'items') WITH ORDINALITY AS t(item, ord)
WHERE o.order_id = 1
ORDER BY t.ord;
```

```text
 order_id | ord |   item_name    | qty 
----------+-----+----------------+-----
        1 |   1 | PostgreSQL 实战 |   2
        1 |   2 | SQL 进阶        |   1
(2 rows)
```

`WITH ORDINALITY` 给每个数组元素附加从 1 开始的序号。没有它，数组元素的顺序在 SQL 中仍然按 `jsonb_array_elements` 的返回顺序，但显式序号更便于排序和定位。

用 `LEFT JOIN LATERAL` 可以保留没有明细的订单（例如订单 4 的 `items` 为空数组）：

```sql
SELECT o.order_id,
       o.customer,
       count(t.item) AS item_lines,
       coalesce(sum((t.item ->> 'qty')::integer), 0) AS total_qty,
       coalesce(sum((t.item ->> 'qty')::integer * (t.item ->> 'price')::numeric), 0) AS goods_total
FROM shop.json_orders o
LEFT JOIN LATERAL jsonb_array_elements(o.payload -> 'items') AS t(item) ON true
GROUP BY o.order_id, o.customer
ORDER BY o.order_id;
```

```text
 order_id | customer | item_lines | total_qty | goods_total 
----------+----------+------------+-----------+-------------
        1 | 张伟     |          2 |         3 |      257.00
        2 | 李娜     |          1 |         1 |      128.00
        3 | 王强     |          2 |         4 |      214.00
        4 | 赵敏     |          0 |         0 |        0.00
        5 | 陈晨     |          1 |         1 |       99.00
        6 | 刘洋     |          2 |         3 |      255.00
        7 | 孙悦     |          1 |         1 |      128.00
        8 | 周杰     |          1 |         1 |       99.00
(8 rows)
```

`count(t.item)` 只统计非 NULL 的数组元素；订单 4 的 `LEFT JOIN` 产生一行 `t.item IS NULL`，所以 `count(t.item)` 是 0。`coalesce(sum(...), 0)` 把空数组的 NULL 总和转成 0。如果把 `count(*)` 写成统计行数，订单 4 会得到 1 而不是 0，这是常见错误。

用 `JSON_TABLE` 做同样的聚合：

```sql
SELECT o.order_id,
       count(*) AS item_lines,
       sum(jt.qty) AS total_qty,
       sum(jt.qty * jt.price) AS goods_total
FROM shop.json_orders o
CROSS JOIN LATERAL JSON_TABLE(
    o.payload,
    '$.items[*]' COLUMNS (
        sku text PATH '$.sku',
        qty integer PATH '$.qty',
        price numeric PATH '$.price'
    )
) AS jt
WHERE o.status = 'paid'
GROUP BY o.order_id
ORDER BY o.order_id;
```

```text
 order_id | item_lines | total_qty | goods_total 
----------+------------+-----------+-------------
        1 |          2 |         3 |      257.00
        3 |          2 |         4 |      214.00
        5 |          1 |         1 |       99.00
        7 |          1 |         1 |      128.00
(4 rows)
```

这里 `CROSS JOIN` 只保留有明细的 paid 订单；如果需要保留所有 paid 订单（包括空明细），应使用 `LEFT JOIN LATERAL`，并对 `count(*)`、`sum(...)` 做空值处理。

### 15.6.3 构造嵌套 JSON 结果

把关系查询结果组装成嵌套 JSON，常用于给前端或外部接口返回数据：

```sql
SELECT o.order_id,
       jsonb_build_object(
           'order_id', o.order_id,
           'customer', o.customer,
           'shipping', o.payload -> 'shipping',
           'items', coalesce(jsonb_agg(jsonb_build_object(
               'sku', jt.sku,
               'name', jt.name,
               'qty', jt.qty,
               'price', jt.price
           ) ORDER BY jt.sku) FILTER (WHERE jt.sku IS NOT NULL), '[]'::jsonb)
       ) AS order_json
FROM shop.json_orders o
LEFT JOIN LATERAL JSON_TABLE(
    o.payload,
    '$.items[*]' COLUMNS (
        sku text PATH '$.sku',
        name text PATH '$.name',
        qty integer PATH '$.qty',
        price numeric PATH '$.price'
    )
) AS jt ON true
WHERE o.order_id IN (1, 4)
GROUP BY o.order_id, o.customer, o.payload
ORDER BY o.order_id;
```

```text
               order_json               
-----------------------------------------
 {"items": [{"sku": "BK-001", ...}], ...}
(2 rows)
```

上面的输出为了篇幅省略了完整内容；实际结果中订单 1 的 `items` 有两个商品对象，订单 4 的 `items` 是空数组 `[]`。注意 `jsonb_agg(...) FILTER (WHERE ...)`：`LEFT JOIN` 产生的 NULL 行如果不做过滤，会被聚合为 `[null]` 或包含 `{"sku": null}` 的对象；用 `FILTER` 或 `CASE` 过滤后，再 `coalesce(..., '[]')` 才是空数组。

`jsonb_build_object` 的键顺序在 JSONB 中会按规则排序；如果下游依赖键顺序，应在应用层按字段名读取，而不是依赖文本顺序。

---

## 15.7 索引与执行计划

### 15.7.1 GIN 操作符类：jsonb_ops 与 jsonb_path_ops

JSONB 的 GIN 索引有两种内置操作符类：

| 操作符类 | 支持的操作符 | 特点 |
|---|---|---|
| `jsonb_ops`（默认） | `?`、`?\|`、`?&`、`@>`、`@?`、`@@` 等 | 索引所有键和值，体积较大，支持键存在判断 |
| `jsonb_path_ops` | `@>`、`@?`、`@@` | 只索引路径哈希，体积更小、查询更快，但不支持 `?`、`?\|`、`?&` |

创建示例：

```sql
CREATE INDEX idx_json_products_attrs
    ON shop.json_products USING gin (attributes);

CREATE INDEX idx_json_products_path
    ON shop.json_products USING gin (attributes jsonb_path_ops);

CREATE INDEX idx_json_products_sku
    ON shop.json_products ((attributes ->> 'sku'));

ANALYZE shop.json_products;
```

```text
CREATE INDEX
CREATE INDEX
CREATE INDEX
ANALYZE
```

查看索引大小：

```sql
SELECT indexrelname,
       pg_size_pretty(pg_relation_size(indexrelid)) AS size
FROM pg_stat_user_indexes
WHERE relname = 'json_products'
ORDER BY pg_relation_size(indexrelid) DESC;
```

```text
       indexrelname        |  size  
---------------------------+--------
 idx_json_products_attrs   | 1944 kB
 idx_json_products_path    | 1368 kB
 idx_json_products_sku     | 632 kB
 json_products_pkey        | 456 kB
(4 rows)
```

`jsonb_path_ops` 通常比 `jsonb_ops` 小，因为它只保存路径的哈希而不是所有键值对。对于只使用 `@>`、`@?`、`@@` 的查询，`jsonb_path_ops` 往往更划算；如果业务需要频繁使用 `?` 判断键是否存在，就需要 `jsonb_ops`，或者额外建一个表达式索引。

### 15.7.2 观察执行计划

```sql
EXPLAIN (COSTS OFF)
SELECT *
FROM shop.json_products
WHERE attributes @> '{"sku": "SKU-01234"}';
```

```text
Bitmap Heap Scan on json_products
  Recheck Cond: (attributes @> '{"sku": "SKU-01234"}'::jsonb)
  ->  Bitmap Index Scan on idx_json_products_path
        Index Cond: (attributes @> '{"sku": "SKU-01234"}'::jsonb)
(4 rows)
```

虽然查询条件也可以用 `idx_json_products_attrs`，但规划器选择了更小的 `idx_json_products_path`。`@>` 对两个操作符类都支持，选择哪一个由成本估算决定；不要假设“名字里带 path 的索引一定被使用”，要看 `EXPLAIN`。

```sql
EXPLAIN (COSTS OFF)
SELECT *
FROM shop.json_products
WHERE attributes @? '$.sku ? (@ == "SKU-01234")';
```

```text
Bitmap Heap Scan on json_products
  Recheck Cond: (attributes @? '$."sku"?(@ == "SKU-01234")'::jsonpath)
  ->  Bitmap Index Scan on idx_json_products_path
        Index Cond: (attributes @? '$."sku"?(@ == "SKU-01234")'::jsonpath)
(4 rows)
```

JSONPath 中的 `$.sku` 会被规范化成 `$."sku"`，这只是显示形式，不影响语义。

表达式 B-tree 索引适合“固定提取某个字段后做等值/范围查询”的场景：

```sql
EXPLAIN (COSTS OFF)
SELECT *
FROM shop.json_products
WHERE attributes ->> 'sku' = 'SKU-01234';
```

```text
Index Scan using idx_json_products_sku on json_products
  Index Cond: ((attributes ->> 'sku'::text) = 'SKU-01234'::text)
(2 rows)
```

键存在判断 `?` 使用 `jsonb_ops`：

```sql
EXPLAIN (COSTS OFF)
SELECT *
FROM shop.json_products
WHERE attributes ? 'rare_key';
```

```text
Bitmap Heap Scan on json_products
  Recheck Cond: (attributes ? 'rare_key'::text)
  ->  Bitmap Index Scan on idx_json_products_attrs
        Index Cond: (attributes ? 'rare_key'::text)
(4 rows)
```

`jsonb_path_ops` 不支持 `?`。下面在事务里临时删除 `jsonb_ops` 索引，可以看到 `?` 查询退化为顺序扫描，然后回滚恢复索引：

```sql
BEGIN;
DROP INDEX idx_json_products_attrs;
EXPLAIN (COSTS OFF)
SELECT *
FROM shop.json_products
WHERE attributes ? 'rare_key';
ROLLBACK;
```

```text
BEGIN
DROP INDEX
Seq Scan on json_products
  Filter: (attributes ? 'rare_key'::text)
(2 rows)
ROLLBACK
```

这验证了操作符类与查询操作符必须匹配。实际生产中不要在事务里随意 `DROP INDEX`；这里只是为了演示规划器行为，事务回滚后索引会恢复。

### 15.7.3 JSONPath 谓词与 GIN 索引

`@@` 谓词查询也可以走 `jsonb_path_ops`：

```sql
EXPLAIN (COSTS OFF)
SELECT count(*)
FROM shop.json_products
WHERE attributes @@ '$.specs.warranty == 5';
```

```text
Aggregate
  ->  Bitmap Heap Scan on json_products
        Recheck Cond: (attributes @@ '$.specs.warranty == 5'::jsonpath)
        ->  Bitmap Index Scan on idx_json_products_path
              Index Cond: (attributes @@ '$.specs.warranty == 5'::jsonpath)
(5 rows)
```

对应的计数是 1667。GIN 索引只负责快速找出候选行，`Bitmap Heap Scan` 还会对候选行执行 `Recheck Cond`，因为 GIN 索引可能返回假阳性；因此 `EXPLAIN ANALYZE` 中的 `Rows Removed by Index Recheck` 可以帮助判断索引的选择性。

不是所有 JSON 函数都能用于索引：

- 索引表达式必须是 `IMMUTABLE`；
- `jsonb_path_exists_tz`、`jsonb_path_query_tz` 等 `_tz` 函数是 `STABLE`，不能直接建普通索引；
- 带变量 `PASSING` 的查询通常无法使用简单表达式索引，除非把变量值固定成常量或使用其他索引策略；
- 对 `jsonb` 使用 `to_tsvector` 全文检索需要额外配置，不能直接使用 GIN JSONB 操作符类。

### 15.7.4 写入成本与维护

GIN 索引不是“免费”的：

- 插入/更新 JSONB 时，GIN 索引需要更新倒排项，写入放大比 B-tree 明显；
- `jsonb_ops` 索引所有键和值，通常比 `jsonb_path_ops` 大，写入成本也更高；
- GIN 有 pending list（`fastupdate` 参数），大批量写入后可能需要 `VACUUM` 或等待 pending list 合并；
- JSONB 文档越大，TOAST 和索引更新成本越高。

实践建议：

1. 只为真正高频的 JSON 查询建 GIN 索引，不要“每个 JSON 列都建一个”；
2. 只用 `@>`、`@?`、`@@` 时优先 `jsonb_path_ops`；
3. 固定字段等值/范围查询优先用表达式 B-tree 索引，体积和写入成本通常更低；
4. 写入后运行 `ANALYZE`，让规划器获得 JSON 列的统计信息；
5. 用 `EXPLAIN (ANALYZE, BUFFERS)` 验证索引是否真的被使用，以及 recheck 过滤了多少行。

---

## 15.8 综合实战：订单 JSON 查询与报表

下面把前面的操作组合成几个真实场景。

### 15.8.1 按城市、标签和商品条件筛选订单

```sql
SELECT order_id,
       customer,
       payload ->> 'channel' AS channel,
       payload #>> '{shipping,city}' AS city
FROM shop.json_orders
ORDER BY order_id;
```

```text
 order_id | customer | channel |  city  
----------+----------+---------+--------
        1 | 张伟     | web     | 北京
        2 | 李娜     | app     | 上海
        3 | 王强     | web     | 广州
        4 | 赵敏     | mini    | 深圳
        5 | 陈晨     | app     | 杭州
        6 | 刘洋     | web     | 成都
        7 | 孙悦     | app     | 北京
        8 | 周杰     | web     | 上海
(8 rows)
```

```sql
SELECT order_id
FROM shop.json_orders
WHERE payload @> '{"tags": ["PostgreSQL"]}'
  AND payload @? '$.items[*] ? (@.qty >= 2)'
ORDER BY order_id;
```

```text
 order_id 
----------
        1
        6
(2 rows)
```

```sql
SELECT order_id
FROM shop.json_orders
WHERE payload @? '$.items[*] ? (@.price > 100)'
ORDER BY order_id;
```

```text
 order_id 
----------
        2
        7
(2 rows)
```

```sql
SELECT order_id
FROM shop.json_orders
WHERE payload @> '{"tags": ["数据库"]}'
ORDER BY order_id;
```

```text
 order_id 
----------
        1
        2
        5
        7
(4 rows)
```

`@>` 适合精确的标签/对象包含条件；`@?` 适合“数组中存在满足条件的元素”。两者都支持 `jsonb_path_ops` GIN 索引，但组合多个条件时，规划器可能只使用其中一个索引，剩余条件在 `Bitmap Heap Scan` 的 `Recheck` 或 `Filter` 中判断。用 `EXPLAIN ANALYZE` 确认实际过滤行数。

### 15.8.2 区分优惠券缺失、JSON null 与对象

```sql
SELECT order_id,
       payload ? 'coupon' AS has_coupon_key,
       jsonb_typeof(payload -> 'coupon') AS coupon_type,
       payload -> 'coupon' ->> 'code' AS coupon_code,
       JSON_VALUE(payload, '$.coupon.code' DEFAULT '无优惠' ON EMPTY) AS coupon_or_default
FROM shop.json_orders
WHERE order_id IN (1, 2, 3)
ORDER BY order_id;
```

```text
 order_id | has_coupon_key | coupon_type | coupon_code | coupon_or_default 
----------+----------------+-------------+-------------+-------------------
        1 | t              | object      | WELCOME10   | WELCOME10
        2 | t              | null        |             | 无优惠
        3 | f              |             |             | 无优惠
(3 rows)
```

这张表是理解 JSON 空值语义的典型：

- 订单 1：`coupon` 是对象，有 `code`；
- 订单 2：`coupon` 键存在，但值是 JSON `null`；
- 订单 3：根本没有 `coupon` 键。

如果只写 `payload ? 'coupon'`，订单 2 会被误判为“有优惠券”；如果只写 `payload -> 'coupon' ->> 'code' IS NOT NULL`，订单 2 和 3 都是“没有 code”，但无法区分“有 null 优惠券”和“没有优惠券”。需要区分时，结合 `?` 和 `jsonb_typeof`；只关心“有可用 code”时，用 `JSON_VALUE` 或 `->>` 的非 NULL 判断即可。

### 15.8.3 原子更新 JSON 字段

`jsonb_set` 返回新值，更新时要写回表。下面的操作在事务中执行并回滚，避免改变演示数据：

```sql
BEGIN;

UPDATE shop.json_orders
SET payload = jsonb_set(payload, '{shipping,city}', '"天津"', false)
WHERE order_id = 1
RETURNING order_id, payload -> 'shipping' ->> 'city' AS city;

ROLLBACK;
```

```text
BEGIN
 order_id | city 
----------+------
        1 | 天津
(1 row)

UPDATE 1
ROLLBACK
```

在应用代码中，通常把“读取-修改-写回”放在一个事务里，并使用 `SELECT ... FOR UPDATE` 锁定行，避免并发更新互相覆盖。对于复杂的多键修改，可以在一条 `UPDATE` 中嵌套多个 `jsonb_set`，或先在应用层构造好完整 JSONB 再写回；后者通常更易读，但要确保不会覆盖并发写入的其他字段。

### 15.8.4 用 JSON_TABLE 生成订单明细报表

```sql
SELECT o.order_id,
       o.customer,
       count(*) AS line_count,
       sum(jt.qty) AS total_qty,
       sum(jt.qty * jt.price) AS goods_total
FROM shop.json_orders o
CROSS JOIN LATERAL JSON_TABLE(
    o.payload,
    '$.items[*]' COLUMNS (
        sku text PATH '$.sku',
        qty integer PATH '$.qty',
        price numeric PATH '$.price'
    )
) AS jt
WHERE o.status = 'paid'
GROUP BY o.order_id, o.customer
ORDER BY o.order_id;
```

```text
 order_id | customer | line_count | total_qty | goods_total 
----------+----------+------------+-----------+-------------
        1 | 张伟     |          2 |         3 |      257.00
        3 | 王强     |          2 |         4 |      214.00
        5 | 陈晨     |          1 |         1 |       99.00
        7 | 孙悦     |          1 |         1 |      128.00
(4 rows)
```

如果需要包含“已支付但没有明细”的订单，把 `CROSS JOIN` 改成 `LEFT JOIN LATERAL ... ON true`，并把 `count(*)` 改为 `count(jt.sku)`、对 `sum` 使用 `coalesce`。

### 15.8.5 用 JSONPath 做数据质量检查

```sql
SELECT order_id,
       JSON_EXISTS(payload, '$.items[*] ? (@.qty <= 0)') AS has_bad_qty,
       JSON_EXISTS(payload, '$.items[*] ? (@.price < 0)') AS has_bad_price,
       JSON_EXISTS(payload, '$.items[*] ? (!exists(@.sku))') AS has_missing_sku
FROM shop.json_orders
ORDER BY order_id;
```

```text
 order_id | has_bad_qty | has_bad_price | has_missing_sku 
----------+-------------+---------------+-----------------
        1 | f           | f             | f
        2 | f           | f             | f
        3 | f           | f             | f
        4 | f           | f             | f
        5 | f           | f             | f
        6 | f           | f             | f
        7 | f           | f             | f
        8 | f           | f             | f
(8 rows)
```

这种查询适合在导入或定时巡检时找出异常文档。`!exists(@.sku)` 是 JSONPath 的存在性否定；注意 JSONPath 的 `exists()` 与 SQL 的 `IS NOT NULL` 不是同一回事，尤其要留意 JSON `null` 与缺失键的差异。对生产数据，建议在写入端先用 `IS JSON`、应用层 schema 校验或触发器校验，再让数据进入表。

---

## 15.9 最佳实践与常见错误

### 15.9.1 建模：JSON 不是关系模型的替代品

适合放进 JSONB 的字段：

- 结构不固定、经常增减的扩展属性；
- 外部接口的原始报文或事件；
- 一次性整体读取、很少按内部字段关联的数据；
- 嵌套的明细数组，且主要按订单整体读取。

不适合放进 JSONB 的字段：

- 需要外键约束、唯一约束、频繁 `JOIN` 或 `GROUP BY` 的核心字段；
- 需要复杂事务一致性、细粒度权限控制的数据；
- 需要大量范围查询、聚合统计的数值字段；
- 经常被并发更新的小字段（JSONB 整体更新成本较高）。

常见做法是“关系列 + JSONB 扩展列”混合建模：把订单号、用户 ID、状态、金额、时间等核心字段建成普通列，把商品明细、扩展属性、原始报文放在 JSONB 列。这样既能利用关系约束和索引，又保留灵活性。

### 15.9.2 查询与索引选择

| 需求 | 推荐写法 | 备注 |
|---|---|---|
| 取单个字段文本 | `payload ->> 'key'` 或 `JSON_VALUE` | 返回 text |
| 取子对象/数组 | `payload -> 'key'` 或 `JSON_QUERY` | 返回 jsonb |
| 判断对象包含 | `payload @> '...'::jsonb` | 可用 GIN |
| 判断数组存在满足条件的元素 | `payload @? '$.items[*] ? (...)'` | 可用 `jsonb_path_ops` |
| 判断路径谓词 | `payload @@ '$.a == 1'` | 可用 `jsonb_path_ops` |
| 判断键存在 | `payload ? 'key'` | 需要 `jsonb_ops` |
| 固定字段等值/范围 | 表达式 B-tree 索引 | 体积小，写入成本低 |
| 大量写入 + 少量 JSON 查询 | 先不建 GIN，或只建表达式索引 | 避免写入放大 |

几个容易犯的错误：

1. **用 `?` 判断“有值”**：`?` 只判断键是否存在，JSON `null` 也返回 `true`；判断可用值应使用 `->>`/`JSON_VALUE` 的 `IS NOT NULL` 或 `JSON_EXISTS` 的深层路径。
2. **把 JSON null 当 SQL NULL**：`->>` 对两者都返回 SQL NULL；需要区分时用 `jsonb_typeof`、`?` 或 `JSON_QUERY`。
3. **依赖键顺序**：`jsonb` 会重新排序键；需要原样保留顺序时使用 `json`，但 `json` 不支持 `jsonb` 的索引和运算符。
4. **对 `json` 建 GIN 索引**：`json` 没有 GIN 操作符类；需要索引时应存成 `jsonb`，或建表达式索引。
5. **对 `_tz` 函数建普通索引**：`jsonb_path_query_tz` 等是 `STABLE`，不能用于普通索引表达式。
6. **在 SQL 里拼接 JSONPath 字符串**：应使用 `PASSING` 变量或参数绑定，避免 SQL 注入和路径注入；变量值必须是合法 JSON。
7. **不 `ANALYZE` 就判断索引无效**：JSONB 列的统计信息可能过期，先用 `ANALYZE` 再比较计划。
8. **忽略写入放大**：GIN 索引更新成本高，批量导入时可考虑先导入再建索引，或使用 `fastupdate` 和后续 `VACUUM`。

### 15.9.3 版本兼容性提醒

- `JSON_ARRAY`、`JSON_OBJECT`、`JSON_ARRAYAGG`、`JSON_OBJECTAGG`、`IS JSON` 需要 PostgreSQL 16+；
- `JSON_TABLE`、`JSON_EXISTS`、`JSON_QUERY`、`JSON_VALUE`、`JSON_SCALAR`、`JSON_SERIALIZE`、`JSON()` 需要 PostgreSQL 17+；
- `json_array()` 的子查询为空时，PostgreSQL 19 返回 `[]`，旧版本返回 `NULL`；
- `jsonb_path_ops`、`jsonb_path_query` 等 JSONPath 能力从 PostgreSQL 12 起较完整；更早版本请查阅对应版本文档；
- 具体 SQL/JSON 选项（如 `WITH UNIQUE KEYS`、`WRAPPER`、`QUOTES`）在旧版本可能不支持，升级或跨版本部署前应以目标版本文档为准。

### 15.9.4 安全与数据校验

JSON 来自外部输入时，至少做以下检查：

1. 用 `IS JSON` 或 `::jsonb` 校验语法；
2. 用 `JSON_EXISTS` 或应用层 schema 校验必填字段和类型；
3. 对数值范围、字符串长度、枚举值在 SQL 或应用层做约束；
4. 不要把用户输入直接拼进 JSONPath 字符串，使用 `PASSING` 参数或 `jsonb_path_exists` 的变量；
5. 限制单个 JSON 文档大小，避免超大文档导致 TOAST、索引和网络传输问题；
6. 对外部 JSON 中的 HTML/脚本内容做输出编码，避免 XSS；
7. 敏感信息（令牌、身份证号、支付信息）不要明文放入 JSONB；如果必须保存，考虑加密和脱敏。

---

## 15.10 小结

- `json` 保留原始文本和重复键，`jsonb` 解析为二进制、支持比较/索引/修改；需要查询和索引时优先 `jsonb`。
- `->`/`->>`/`#>`/`#>>` 适合简单提取；`@>`/`<@`/`?`/`?|`/`?&` 适合判断与包含；注意 JSON `null`、缺失键和 SQL NULL 的区别。
- `jsonb_set`、`||`、`-`、`#-`、`jsonb_insert`、`jsonb_strip_nulls` 等用于修改和清理文档；`||` 是浅合并。
- JSONPath 提供路径查询、过滤、运算和方法；`jsonb_path_query`/`jsonb_path_exists`/`jsonb_path_match` 以及 `@?`/`@@` 是主要入口；strict/lax 写在路径里。
- SQL/JSON 的 `JSON_EXISTS`、`JSON_QUERY`、`JSON_VALUE` 提供了标准化的存在判断、片段提取和标量提取；`PASSING` 用变量避免拼接。
- `JSON_TABLE` 把 JSON 数组展开成关系行，适合报表和与关系表连接；兄弟 `NESTED` 是并集，不是笛卡尔积。
- GIN 索引中 `jsonb_ops` 支持 `?`/`?|`/`?&`/`@>`/`@?`/`@@`，`jsonb_path_ops` 更小但不支持 `?`；表达式 B-tree 索引适合固定字段。
- 生产使用要关注 JSON 与关系模型的边界、写入放大、统计信息、数据校验和安全。

---

## 15.11 练习

### 练习 1：按城市筛选订单

查询收货城市为“北京”的订单号，分别用 `@>` 和 `->>` 两种写法实现，并比较结果。

参考答案：

```sql
SELECT order_id
FROM shop.json_orders
WHERE payload @> '{"shipping": {"city": "北京"}}'::jsonb
ORDER BY order_id;

SELECT order_id
FROM shop.json_orders
WHERE payload -> 'shipping' ->> 'city' = '北京'
ORDER BY order_id;
```

两种写法都返回订单 1、7。`@>` 更容易利用 GIN 索引；`->>` 写法更直观，也可以配合表达式索引。如果 JSON 中的 `shipping` 可能是 `null` 或不是对象，`->>` 会返回 NULL，不会报错；`@>` 同样返回 false。

### 练习 2：找出含大件商品的已支付订单

查询状态为 `paid`、且至少包含一个 `qty >= 2` 商品的订单号。

参考答案：

```sql
SELECT order_id
FROM shop.json_orders
WHERE status = 'paid'
  AND payload @? '$.items[*] ? (@.qty >= 2)'
ORDER BY order_id;
```

```text
 order_id 
----------
        1
        3
(2 rows)
```

### 练习 3：统计已支付订单的明细

用 `JSON_TABLE` 或 `jsonb_array_elements` 统计每个 `paid` 订单的明细行数、总件数和商品总额。

参考答案：

```sql
SELECT o.order_id,
       count(*) AS line_count,
       sum(jt.qty) AS total_qty,
       sum(jt.qty * jt.price) AS goods_total
FROM shop.json_orders o
CROSS JOIN LATERAL JSON_TABLE(
    o.payload,
    '$.items[*]' COLUMNS (
        sku text PATH '$.sku',
        qty integer PATH '$.qty',
        price numeric PATH '$.price'
    )
) AS jt
WHERE o.status = 'paid'
GROUP BY o.order_id
ORDER BY o.order_id;
```

```text
 order_id | line_count | total_qty | goods_total 
----------+------------+-----------+-------------
        1 |          2 |         3 |      257.00
        3 |          2 |         4 |      214.00
        5 |          1 |         1 |       99.00
        7 |          1 |         1 |      128.00
(4 rows)
```

### 练习 4：修改订单城市并返回新值

把订单 1 的 `shipping.city` 改为“天津”，返回订单号和新的城市；为了不改变演示数据，使用事务并回滚。

参考答案：

```sql
BEGIN;
UPDATE shop.json_orders
SET payload = jsonb_set(payload, '{shipping,city}', '"天津"', false)
WHERE order_id = 1
RETURNING order_id, payload -> 'shipping' ->> 'city' AS city;
ROLLBACK;
```

```text
BEGIN
 order_id | city 
----------+------
        1 | 天津
(1 row)

UPDATE 1
ROLLBACK
```

### 练习 5：为固定字段建表达式索引

为 `shop.json_products.attributes->>'sku'` 建一个 B-tree 表达式索引，并写一条能使用该索引的查询。

参考答案：

```sql
CREATE INDEX IF NOT EXISTS idx_json_products_sku
    ON shop.json_products ((attributes ->> 'sku'));

EXPLAIN (COSTS OFF)
SELECT *
FROM shop.json_products
WHERE attributes ->> 'sku' = 'SKU-01234';
```

查询应显示 `Index Scan using idx_json_products_sku` 或 `Bitmap Index Scan`（取决于数据分布和成本）；关键是 `WHERE` 表达式与索引表达式完全一致。`@>` 查询虽然语义上也能匹配 `sku`，但规划器可能选择 GIN 索引，而不是这个 B-tree 索引。

### 练习 6：区分缺失、null 和对象

查询订单 1、2、3 的 `coupon` 键是否存在、JSON 类型是什么、`code` 是什么。

参考答案：

```sql
SELECT order_id,
       payload ? 'coupon' AS has_key,
       jsonb_typeof(payload -> 'coupon') AS coupon_type,
       JSON_VALUE(payload, '$.coupon.code') AS code
FROM shop.json_orders
WHERE order_id IN (1, 2, 3)
ORDER BY order_id;
```

```text
 order_id | has_key | coupon_type | code     
----------+---------+-------------+----------
        1 | t       | object      | WELCOME10
        2 | t       | null        | 
        3 | f       |             | 
(3 rows)
```

---

## 15.12 清理

删除本章创建的演示表。索引会随表一起删除：

```sql
DROP TABLE IF EXISTS
    shop.json_orders,
    shop.json_products,
    shop.json_people,
    shop.json_type_demo
CASCADE;
```

```text
DROP TABLE
```
