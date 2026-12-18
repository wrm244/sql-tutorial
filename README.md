# PostgreSQL 19 SQL 系统教程

> 🌐 **在线阅读**：[https://wrm244.github.io/postgresql-19-tutorial/](https://wrm244.github.io/postgresql-19-tutorial/)

从查询思维到生产实战

## 写在前面

这本书面向已经会写一点 SQL、希望系统掌握 PostgreSQL 的开发者与准 DBA。读者不需要事先了解数据库原理，但应该能读懂简单的编程语言结构。全书以 PostgreSQL 19 的行为为准；某个特性如果从更早版本开始支持，会在正文中标注“自 PG X.Y 起支持”。

教程配套一个完整的示例数据库 `pgbook`：一家虚构连锁书店的图书、顾客、订单、支付、评论、库存、促销与员工数据。所有章节的示例都围绕这套数据展开，你可以在本地反复运行、修改和验证。

> **版本说明**：书名与正文以 PostgreSQL 19 为目标版本。部分示例语句属于 PG 19 新语法（例如 `REPACK`、`WAIT`、`INSERT … ON CONFLICT DO SELECT`、`COPY … TO (FORMAT JSON)`、窗口函数的 `IGNORE NULLS`），在 PostgreSQL 18 或更早版本上执行会报语法错误。每章都会明确标注版本要求；如果你的本地版本较旧，可以只运行该章标注为兼容的语句。

## 目录

| 章节 | 主题 | 核心内容 |
|---|---|---|
| [第 1 章](chapters/01-overview.md) | PostgreSQL 与 SQL 全景 | 安装与连接、psql、对象层次、SQL 执行流程 |
| [第 2 章](chapters/02-relational-model.md) | 关系模型与书店示例库 | 表、键、约束、范式、ER 图、DDL、生成列 |
| [第 3 章](chapters/03-select-basics.md) | SELECT 查询基础 | 投影、过滤、排序、分页、NULL、执行逻辑顺序 |
| [第 4 章](chapters/04-data-types.md) | 数据类型与表达式 | 数值、字符、日期时间、数组、范围、JSONB、枚举 |
| [第 5 章](chapters/05-functions.md) | 函数与条件表达式 | 字符串、日期、数学函数、CASE、COALESCE、格式化 |
| [第 6 章](chapters/06-joins.md) | 多表查询与 JOIN | 内连接、外连接、LATERAL、自连接、连接算法 |
| [第 7 章](chapters/07-aggregation.md) | 聚合与分组 | GROUP BY、HAVING、FILTER、ROLLUP、CUBE、统计聚合 |
| [第 8 章](chapters/08-subqueries-cte.md) | 子查询、CTE 与集合运算 | 标量子查询、EXISTS、递归 CTE、UNION 系列 |
| [第 9 章](chapters/09-window-functions.md) | 窗口函数 | 排名、偏移、窗口帧、IGNORE NULLS、时间序列分析 |
| [第 10 章](chapters/10-dml-merge.md) | 数据修改与 MERGE | INSERT、UPDATE、DELETE、ON CONFLICT、MERGE、COPY |
| [第 11 章](chapters/11-transactions-mvcc.md) | 事务、MVCC 与并发控制 | 隔离级别、快照、锁、死锁、SSI、VACUUM |
| [第 12 章](chapters/12-views-triggers.md) | 约束、视图、物化视图与触发器 | 可更新视图、REFRESH CONCURRENTLY、触发器、审计 |
| [第 13 章](chapters/13-indexes-explain.md) | 索引与执行计划 | B-tree、GIN、GiST、BRIN、EXPLAIN、优化器统计 |
| [第 14 章](chapters/14-advanced-queries.md) | 高级查询模式 | 行列转换、Top-N、去重、留存、漏斗、时间序列补齐 |
| [第 15 章](chapters/15-json-sqljson.md) | JSON/JSONB 与 SQL/JSON | JSONB 运算符、路径查询、GIN 索引、JSON_TABLE |
| [第 16 章](chapters/16-full-text-search.md) | 全文检索与模糊匹配 | tsvector、tsquery、GIN、排名、pg_trgm |
| [第 17 章](chapters/17-partitioning.md) | 分区表与海量数据管理 | RANGE/LIST/HASH、裁剪、ATTACH/DETACH、REPACK |
| [第 18 章](chapters/18-plpgsql.md) | 函数、存储过程与 PL/pgSQL | 参数模式、控制流、异常、动态 SQL、过程事务 |
| [第 19 章](chapters/19-security.md) | 权限、安全与行级安全 | 角色、GRANT、默认权限、RLS、SECURITY DEFINER |
| [第 20 章](chapters/20-backup-tuning.md) | 备份恢复、监控与性能调优 | pg_dump、PITR、统计视图、锁等待、EXPLAIN 实战 |
| [第 21 章](chapters/21-extensions.md) | 扩展与生态 | pg_stat_statements、pg_trgm、postgres_fdw、pgvector |
| [第 22 章](chapters/22-app-engineering.md) | 应用开发与 SQL 工程化 | 参数化、事务边界、连接池、迁移、测试、可观测性 |
| [第 23 章](chapters/23-pg19-features.md) | PostgreSQL 19 新特性 | REPACK、WAIT、DO SELECT、COPY JSON、逻辑复制序列 |
| [第 24 章](chapters/24-capstone.md) | 综合实战：书店系统设计与优化 | 需求到上线、索引、分区、权限、故障排查 |
| [附录 A](chapters/appendix-a-cheatsheet.md) | SQL 速查手册 | 常用语法、函数、系统视图 |
| [附录 B](chapters/appendix-b-schema.md) | 示例库结构 | `shop`、`audit`、`archive` 模式表结构 |
| [附录 C](chapters/appendix-c-glossary.md) | 术语与版本变更 | 中英术语、版本特性时间线 |
| [附录 D](chapters/appendix-d-answers.md) | 练习答案选编 | 各章练习参考思路 |

## 学习路线

```mermaid
flowchart LR
    A[第 1-3 章<br/>连接、模型与基础查询] --> B[第 4-5 章<br/>类型与函数]
    B --> C[第 6-9 章<br/>连接、聚合、子查询、窗口]
    C --> D[第 10-12 章<br/>修改、事务、视图与触发器]
    D --> E[第 13-17 章<br/>索引、高级查询、JSON、检索、分区]
    E --> F[第 18-22 章<br/>PL/pgSQL、安全、运维、生态、工程]
    F --> G[第 23-24 章<br/>PG19 新特性与综合实战]
```

如果时间有限、只想先能查能写，优先读第 1–3 章、第 6–8 章和第 10–11 章。如果目标是 DBA 或后端架构，第 11、13、17、19、20、23 章需要反复读。

## 准备实验环境

### 安装 PostgreSQL 19

常见安装方式：

```bash
# macOS（Homebrew）
brew install postgresql@19
brew services start postgresql@19

# Debian / Ubuntu（使用 PGDG 仓库，以官方仓库当前说明为准）
sudo apt install postgresql-19 postgresql-client-19

# Docker
docker run --name pg19 -e POSTGRES_PASSWORD=secret -p 5432:5432 -d postgres:19
```

确认版本：

```bash
psql --version
psql -d postgres -c "SELECT version();"
```

本教程的本地环境使用：

- 主机：`localhost`
- 端口：`5433`（本书验证环境；若你使用默认安装，通常是 `5432`，按实际端口调整）
- 用户：`root`
- 密码：`778899`
- 数据库：`pgbook`

命令示例：

```bash
export PGHOST=localhost
export PGUSER=root
export PGPORT=5433
export PGPASSWORD=778899
psql -d postgres
```

> 不要把明文密码写进版本库。生产环境请使用 `.pgpass`、环境变量或密钥管理服务，并遵循最小权限原则。第二章会给出创建专用角色的做法。

### 创建示例库

在仓库根目录执行：

```bash
createdb -h localhost -U root pgbook
psql -d pgbook -v ON_ERROR_STOP=1 -f sql/00-schema.sql
psql -d pgbook -v ON_ERROR_STOP=1 -f sql/01-seed.sql
```

或者用一条命令重建：

```bash
psql -d postgres -c "DROP DATABASE IF EXISTS pgbook;"
psql -d postgres -c "CREATE DATABASE pgbook ENCODING 'UTF8' TEMPLATE template0;"
psql -d pgbook -v ON_ERROR_STOP=1 -f sql/00-schema.sql
psql -d pgbook -v ON_ERROR_STOP=1 -f sql/01-seed.sql
```

执行完成后，会话默认的 `search_path` 是 `shop, public`，所以你可以直接写 `SELECT * FROM books`，也可以显式写成 `shop.books`。书中大多数示例使用后者或先执行 `SET search_path TO shop, public;`，以免你粘贴到其他会话时找不到对象。

快速验证：

```sql
SELECT count(*) AS books FROM shop.books;
SELECT count(*) AS orders FROM shop.orders;
```

预期结果：

```text
 books
-------
    32

 orders
--------
     80
```

### 示例库的三个模式

```mermaid
flowchart TB
    DB[(pgbook)] --> S[shop<br/>业务主数据与交易]
    DB --> A[audit<br/>审计与变更历史]
    DB --> R[archive<br/>归档与历史数据]
    S --> S1[stores / employees / customers]
    S --> S2[books / authors / categories / publishers]
    S --> S3[orders / order_items / payments / reviews]
    S --> S4[inventory_movements / promotions / gift_cards / order_events]
    A --> A1[price_changes]
    R --> R1[历史订单与事件归档示例]
```

- `shop`：核心业务表，含外键、检查约束、生成列、数组、JSONB、范围类型和递归结构。
- `audit`：记录价格变更等审计信息，用于演示触发器与权限隔离。
- `archive`：用于演示分区、归档和冷热数据分离。

## 示例数据概览

```mermaid
erDiagram
    STORES ||--o{ ORDERS : "下单门店"
    CUSTOMERS ||--o{ ORDERS : "下单"
    ORDERS ||--|{ ORDER_ITEMS : "包含"
    BOOKS ||--o{ ORDER_ITEMS : "被购买"
    BOOKS ||--o{ REVIEWS : "被评论"
    CUSTOMERS ||--o{ REVIEWS : "发表"
    ORDERS ||--o{ PAYMENTS : "支付"
    ORDERS ||--o{ ORDER_EVENTS : "事件"
    CATEGORIES ||--o{ BOOKS : "分类"
    PUBLISHERS ||--o{ BOOKS : "出版"
    BOOKS }o--o{ AUTHORS : "book_authors"
    CATEGORIES ||--o{ CATEGORIES : "父子"
    EMPLOYEES ||--o{ EMPLOYEES : "管理"
    STORES ||--o{ EMPLOYEES : "雇佣"
    BOOKS ||--o{ INVENTORY_MOVEMENTS : "库存流水"
    CUSTOMERS ||--o{ GIFT_CARDS : "持有"
    STORES ||--o{ PROMOTIONS : "促销"
```

关键规模：

| 表 | 行数 | 说明 |
|---|---:|---|
| `stores` | 4 | 北京、上海、广州、成都门店 |
| `categories` | 16 | 文学、计算机、历史、商业、儿童五棵子树 |
| `publishers` | 8 | 出版社 |
| `authors` | 20 | 作者、绘者、主编、审校 |
| `books` | 32 | 含价格、库存、标签数组、JSONB 元数据、评分 |
| `customers` | 24 | 含等级、城市、偏好 JSONB、标签数组 |
| `orders` | 80 | 2025-01 至 2026-10，六种状态 |
| `order_items` | 161 | 每单 1–3 个明细行 |
| `payments` | 66 | 已付款及之后的状态 |
| `reviews` | 71 | 部分已完成订单的评论 |
| `order_events` | 253 | 订单生命周期事件，JSONB 载荷 |
| `inventory_movements` | 32 | 期初库存流水 |
| `promotions` | 6 | `tstzrange` 有效期 |
| `gift_cards` | 8 | 不同状态与余额 |

## 如何运行书中的 SQL

1. **每章独立可读**：把代码块按顺序粘贴进 `psql` 或你的 SQL 客户端即可。
2. **注意会话状态**：`SET search_path`、`SET TIME ZONE`、临时表和事务都会影响后续语句。遇到“对象不存在”先在当前会话执行：

   ```sql
   SET search_path TO shop, public;
   SET TIME ZONE 'Asia/Shanghai';
   ```

3. **修改类示例尽量放在事务里试**：

   ```sql
   BEGIN;
   -- 你的 UPDATE / DELETE
   SELECT ...;
   ROLLBACK;
   ```

4. **性能示例看真实计划**：使用 `EXPLAIN (ANALYZE, BUFFERS)`，不要只看 `EXPLAIN`。
5. **版本敏感语法**：代码块中会标注 `-- 需要 PostgreSQL 19`。在旧版本上跳过或替换为文中给出的等效写法。
6. **重置数据**：随时重新执行 `00-schema.sql` 和 `01-seed.sql` 即可恢复初始状态。

## 关于图

书中的架构图、ER 图、执行流程图、事务时序图和索引结构图均使用 Mermaid 编写。GitHub、GitLab、Obsidian、VS Code（安装 Mermaid 插件）以及多数 Markdown 平台可以直接渲染。如果阅读器不支持 Mermaid，可以在支持 Mermaid 的在线或本地工具中打开对应 `.md` 文件查看。

## 写作与验证约定

- 所有查询示例都在示例库上执行过；结果中的数字来自固定种子数据，重新初始化后应保持一致。
- 依赖 PG 19 的语句依据 PostgreSQL 19 官方文档核对；本地验证环境若为 PG 18 或更早版本，会明确说明哪些结果是通过文档确认的。
- 对执行计划、优化器选择和并发时序，书中强调“机制 + 可复现实验”，不把某一次执行的计划当成永恒结论。
- 不确定或不适合在正文展开的边缘语法，会注明“以官方文档为准”，而不是编造行为。

现在从[第 1 章](chapters/01-overview.md)开始。
