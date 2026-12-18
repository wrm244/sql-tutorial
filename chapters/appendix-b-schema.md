# 附录 B：示例库结构

本教程配套数据库 `pgbook` 由 `sql/00-schema.sql` 和 `sql/01-seed.sql` 创建。执行后默认 `search_path` 为 `shop, public`。全书示例主要使用 `shop`、`audit`、`archive` 三个 schema；各章还会创建自己的临时 schema（如 `capstone`、`pg19`、`tune`、`ch21`、`appdev` 等），验证后应清理。

## B.1 模式与对象总览

```mermaid
flowchart TB
    DB[(pgbook)] --> S[shop<br/>书店业务]
    DB --> A[audit<br/>价格审计]
    DB --> R[archive<br/>归档/分区示例]
    S --> CORE[stores / categories / publishers / authors / books / book_authors]
    S --> CRM[customers / employees]
    S --> TX[orders / order_items / payments / reviews]
    S --> INV[inventory_movements / promotions / gift_cards / order_events]
    A --> PC[price_changes]
    R --> AR[按章节创建的归档表示例]
```

| 模式 | 用途 | 初始对象 |
|---|---|---|
| `shop` | 核心业务表、关系、约束、生成列、JSONB、数组、范围类型、自引用树 | 16 张表 + 8 个外键索引 |
| `audit` | 价格变更审计 | `price_changes` 表 |
| `archive` | 归档/冷热数据示例 | 基础 schema 通常为空，章节按需创建对象 |

执行脚本：

```bash
createdb -h 127.0.0.1 -p 5433 -U root pgbook
psql -h 127.0.0.1 -p 5433 -U root -d pgbook -v ON_ERROR_STOP=1 -f sql/00-schema.sql
psql -h 127.0.0.1 -p 5433 -U root -d pgbook -v ON_ERROR_STOP=1 -f sql/01-seed.sql
```

> `sql/00-schema.sql` 会先 `DROP SCHEMA IF EXISTS shop/audit/archive CASCADE` 再重建；不要在不保存数据的环境中随意执行。章节里的 `CREATE SCHEMA ...` 脚本也通常会先清理同名演示 schema。

## B.2 `shop` 模式：核心表

### B.2.1 门店、分类、出版社、作者

| 表 | 主键 | 关键列 | 约束/说明 |
|---|---|---|---|
| `stores` | `store_id` identity | `name`、`region`、`city`、`opened_on`、`manager_name` | `name` 唯一；`region` 限定为华北/华东/华南/西南 |
| `categories` | `category_id` identity | `parent_id`、`name`、`slug`、`description` | 自引用外键 `parent_id -> categories`（`ON DELETE SET NULL`）；`slug` 唯一；`(parent_id, name)` 唯一 |
| `publishers` | `publisher_id` identity | `name`、`country`、`founded_year`、`website` | `name` 唯一；`founded_year` 在 1000–2100 |
| `authors` | `author_id` identity | `name`、`country`、`birth_date`、`bio` | 无额外唯一约束 |

### B.2.2 图书与作者关联

| 表 | 主键 | 关键列 | 约束/说明 |
|---|---|---|---|
| `books` | `book_id` identity | `isbn char(13)`、`title`、`subtitle`、`category_id`、`publisher_id`、`price`、`cost`、`stock`、`published_on`、`pages`、`language`、`format`、`tags text[]`、`metadata jsonb`、`description`、`rating`、`is_active`、`created_at`、`price_with_tax`、`stock_value` | `isbn` 唯一且 13 位数字；`price`/`cost`/`stock` 非负；`language` 为 zh/en/ja；`format` 为平装/精装/电子书/有声书；`price_with_tax` 为 PG 18+ **虚拟生成列** `round(price*1.06,2)`；`stock_value` 为 **存储生成列** `cost*stock`；`tags` 默认 `{}`，`metadata` 默认 `{}` |
| `book_authors` | `(book_id, author_id)` 复合主键 | `role` | 外键级联删除；`role` 限定作者/译者/主编/绘者/审校 |

### B.2.3 顾客与员工

| 表 | 主键 | 关键列 | 约束/说明 |
|---|---|---|---|
| `customers` | `customer_id` identity | `email`、`full_name`、`phone`、`city`、`province`、`store_id`、`tier`、`birthday`、`registered_at`、`is_active`、`preferences jsonb`、`tags text[]` | `email` 唯一且必须小写；`tier` 为普通/银卡/金卡；`store_id` 外键到 `stores` |
| `employees` | `employee_id` identity | `name`、`role`、`manager_id`、`store_id`、`hired_on`、`salary`、`email` | `manager_id` 自引用；`store_id` 外键；`email` 唯一；`salary >= 0` |

### B.2.4 订单、明细、支付、评论

| 表 | 主键 | 关键列 | 约束/说明 |
|---|---|---|---|
| `orders` | `order_id` identity (bigint) | `order_no`、`customer_id`、`store_id`、`status`、`ordered_at`、`paid_at`、`shipped_at`、`completed_at`、`cancelled_at`、`channel`、`currency`、`shipping_fee`、`discount_amount`、`total_amount`、`shipping_address jsonb`、`note`、`created_at` | `order_no` 唯一；状态 6 种（待付款/已付款/已发货/已完成/已取消/已退款）；渠道 4 种；金额非负；CHECK 保证 `paid_at >= ordered_at`、完成必须有支付时间、状态已完成必须有 `completed_at` |
| `order_items` | `(order_id, book_id)` 复合主键 | `quantity`、`unit_price`、`discount` | `order_id` 级联删除；`quantity > 0`；`unit_price >= 0`；`discount <= quantity*unit_price` |
| `payments` | `payment_id` identity | `order_id`、`paid_at`、`amount`、`method`、`status`、`transaction_ref` | `order_id` 外键；`amount > 0`；方式 5 种；状态 3 种；`transaction_ref` 唯一 |
| `reviews` | `review_id` identity | `book_id`、`customer_id`、`rating`、`title`、`content`、`created_at`、`helpful_votes` | `unique(book_id, customer_id)`；`rating` 1–5；`helpful_votes >= 0` |

`orders.total_amount` 的业务口径注释为：`SUM(quantity * unit_price - discount) + shipping_fee - discount_amount`（见 schema 注释）。

### B.2.5 库存、促销、礼品卡、事件

| 表 | 主键 | 关键列 | 约束/说明 |
|---|---|---|---|
| `inventory_movements` | `movement_id` identity | `book_id`、`change_qty`、`reason`、`ref_order_id`、`created_at`、`created_by` | `change_qty` 非零；`ref_order_id` 外键；`created_by` 默认 `current_user` |
| `promotions` | `promotion_id` identity | `name`、`store_id`、`discount_rate`、`min_amount`、`valid_period tstzrange`、`is_active` | `discount_rate` 在 (0,1)；`min_amount >= 0`；`valid_period` 非空 |
| `gift_cards` | `card_id` identity | `card_no`、`customer_id`、`balance`、`status`、`created_at` | `card_no` 唯一；`balance >= 0`；状态 active/frozen/used |
| `order_events` | `event_id` identity | `order_id`、`event_type`、`payload jsonb`、`occurred_at` | `order_id` 级联删除；`payload` 默认 `{}` |

## B.3 `audit` 与 `archive`

### `audit.price_changes`

| 列 | 类型 | 说明 |
|---|---|---|
| `change_id` | bigint identity | 主键 |
| `book_id` | integer NOT NULL | 图书 ID（无外键，审计表保留历史） |
| `old_price` / `new_price` | numeric(10,2) | 变更前后价格 |
| `changed_by` | text NOT NULL DEFAULT current_user | 操作者 |
| `changed_at` | timestamptz NOT NULL DEFAULT now() | 变更时间 |

### `archive`

基础脚本只创建空的 `archive` schema。章节会在此模式中创建归档表、分区表或历史数据对象（例如第 17、23 章的分区/归档示例）；这些对象属于章节演示数据，验证后应按各章清理说明删除。

## B.4 索引清单

`sql/00-schema.sql` 为外键列创建了以下基础索引（PostgreSQL 不会自动为外键列建索引）：

| 索引 | 表 | 列 |
|---|---|---|
| `orders_customer_id_idx` | `shop.orders` | `customer_id` |
| `orders_ordered_at_idx` | `shop.orders` | `ordered_at` |
| `orders_store_status_idx` | `shop.orders` | `store_id, status` |
| `order_items_book_id_idx` | `shop.order_items` | `book_id` |
| `reviews_book_id_idx` | `shop.reviews` | `book_id` |
| `books_category_id_idx` | `shop.books` | `category_id` |
| `books_publisher_id_idx` | `shop.books` | `publisher_id` |
| `employees_manager_id_idx` | `shop.employees` | `manager_id` |

其余主键/唯一约束会自动创建对应唯一索引；各章可按需创建额外索引，清理章节演示对象时不要误删这些基础索引。

## B.5 初始数据规模

| 表 | 初始行数 | 说明 |
|---|---:|---|
| `stores` | 4 | 北京、上海、广州、成都 |
| `categories` | 16 | 文学、计算机、历史、商业、儿童子树 |
| `publishers` | 8 | 出版社 |
| `authors` | 20 | 作者/译者/主编/绘者/审校 |
| `books` | 32 | 含数组标签、JSONB 元数据、生成列 |
| `book_authors` | 多于图书数 | 多对多作者关系 |
| `customers` | 24 | 含等级、城市、偏好 JSONB、标签 |
| `orders` | 80 | 2025-01 至 2026-10 |
| `order_items` | 161 | 每单 1–3 行 |
| `payments` | 66 | 已付款及之后状态 |
| `reviews` | 71 | 部分已完成订单 |
| `order_events` | 253 | 订单生命周期事件 |
| `inventory_movements` | 32 | 期初库存流水 |
| `promotions` | 6 | 有效期范围 |
| `gift_cards` | 8 | 不同状态与余额 |
| `employees` | 若干 | 门店员工/管理关系 |
| `audit.price_changes` | 0（初始） | 触发器/审计演示后产生 |
| `archive.*` | 0 | 基础脚本为空 |

## B.6 常用查询与校验

```sql
-- 核对核心表行数
SELECT 'books' AS obj, count(*) FROM shop.books
UNION ALL SELECT 'orders', count(*) FROM shop.orders
UNION ALL SELECT 'order_items', count(*) FROM shop.order_items;

-- 查看生成列
SELECT book_id, price, price_with_tax, stock_value FROM shop.books LIMIT 5;

-- 查看分类树
WITH RECURSIVE tree AS (
    SELECT category_id, name, parent_id, 1 AS depth
    FROM shop.categories WHERE parent_id IS NULL
    UNION ALL
    SELECT c.category_id, c.name, c.parent_id, t.depth + 1
    FROM shop.categories c JOIN tree t ON c.parent_id = t.category_id
)
SELECT * FROM tree ORDER BY depth, category_id;

-- 查看全部外键索引
SELECT tablename, indexname, indexdef
FROM pg_indexes
WHERE schemaname = 'shop'
ORDER BY tablename, indexname;

-- 查看 schema 大小
SELECT nspname AS schema,
       pg_size_pretty(sum(pg_total_relation_size(c.oid))) AS total_size
FROM pg_namespace n
JOIN pg_class c ON c.relnamespace = n.oid AND c.relkind IN ('r', 'p', 'm')
WHERE n.nspname IN ('shop', 'audit', 'archive')
GROUP BY nspname
ORDER BY total_size DESC;
```

> `pg_total_relation_size` 对分区父表返回 0 是正常现象，因为父表本身不存储数据；要查看分区大小需遍历 `pg_partition_tree()`。

## B.7 重置示例库

如果实验后希望回到初始状态，重新执行两个脚本即可（会丢失 `pgbook` 中 `shop/audit/archive` 的所有修改及对象）：

```bash
psql -h 127.0.0.1 -p 5433 -U root -d pgbook -v ON_ERROR_STOP=1 -f sql/00-schema.sql
psql -h 127.0.0.1 -p 5433 -U root -d pgbook -v ON_ERROR_STOP=1 -f sql/01-seed.sql
```

注意：各章创建的演示 schema（`capstone`、`pg19`、`tune`、`ch21`、`ch22`、`appdev`、`sec` 等）不会被这两个脚本自动清理；需要按对应章节的清理步骤删除。
