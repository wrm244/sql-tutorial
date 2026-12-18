---
title: 学习指南
description: 教程的阅读路线、版本约定、本地环境准备与示例库初始化。
---

# 学习指南

本书面向已经会写一点 SQL、希望系统掌握 PostgreSQL 的开发者与准 DBA。不需要事先了解数据库原理，但应该能读懂简单的编程语言结构。全书以 **PostgreSQL 19** 的行为为准；某个特性如果从更早版本开始支持，会在正文中标注“自 PG X.Y 起支持”。

## 学习路线

```mermaid
flowchart LR
    A[第 1-5 章<br/>全景、示例库、SELECT、类型、函数] --> B[第 6-9 章<br/>JOIN、聚合、子查询、窗口]
    B --> C[第 10-12 章<br/>DML/MERGE、事务/MVCC、约束/视图/触发器]
    C --> D[第 13-17 章<br/>索引/EXPLAIN、高级查询、JSON、全文检索、分区]
    D --> E[第 18-23 章<br/>PL/pgSQL、安全、备份监控、扩展、工程化、PG19]
    E --> F[第 24 章<br/>综合实战：书店系统设计与优化]
```

如果时间有限、只想先能查能写，优先读第 1–3 章、第 6–8 章和第 10–11 章。如果目标是 DBA 或后端架构，第 11、13、17、19、20、23 章需要反复读。

## 章节与主题

| 阶段 | 章节 | 主题 |
|---|---|---|
| 基础 | 第 1–5 章 | 安装与连接、psql、关系模型与示例库、SELECT、数据类型、函数 |
| 查询进阶 | 第 6–9 章 | JOIN、聚合与分组、子查询与 CTE、窗口函数 |
| 修改与对象 | 第 10–12 章 | INSERT/UPDATE/DELETE、MERGE、事务与 MVCC、约束、视图、触发器 |
| 性能与数据形态 | 第 13–17 章 | 索引与 EXPLAIN、高级查询模式、JSON/JSONB、SQL/JSON、全文检索、分区 |
| 程序与生产 | 第 18–23 章 | PL/pgSQL、安全与 RLS、备份恢复/监控/调优、扩展、应用工程化、PostgreSQL 19 新特性 |
| 综合实战 | 第 24 章 | 需求到上线：建模、索引、分区、权限、监控、故障排查 |
| 附录 | A–D | SQL 速查、示例库结构、术语与版本时间线、练习答案选编 |

## 版本说明

- 正文与示例以 **PostgreSQL 19** 为目标版本。
- 部分示例属于 PG 19 新语法或新行为，例如 `REPACK`、`WAIT FOR LSN`、`INSERT … ON CONFLICT DO SELECT`、`COPY … TO (FORMAT JSON)`、窗口函数的 `IGNORE NULLS`、逻辑复制序列等，在 PostgreSQL 18 或更早版本上可能报语法错误或行为不同。
- 每章会明确标注版本要求；如果本地版本较旧，可以只运行该章标注为兼容的语句。
- 对关键语法、函数、行为以 PostgreSQL 19 官方文档为准；不确定或依赖具体版本/环境的边缘行为会注明“以官方文档为准”。

## 准备实验环境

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

本书验证环境使用：

- 主机：`localhost`
- 端口：`5433`（若使用默认安装，通常是 `5432`，按实际端口调整）
- 用户：`root`
- 密码：`778899`
- 数据库：`pgbook`

命令示例：

```bash
export PGHOST=localhost
export PGPORT=5433
export PGUSER=root
export PGPASSWORD=778899
psql -d postgres
```

> 不要把明文密码写进版本库。生产环境请使用 `.pgpass`、环境变量或密钥管理服务，并遵循最小权限原则。第 19 章会给出创建专用角色的做法。

## 创建示例库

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

执行完成后，会话默认的 `search_path` 是 `shop, public`，所以你可以直接写 `SELECT * FROM books`，也可以显式写成 `SELECT * FROM shop.books`。书中大多数示例使用后者或先执行 `SET search_path TO shop, public;`，以免你粘贴到其他会话时找不到对象。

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

示例库包含三个模式：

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
6. **重置数据**：随时重新执行 `sql/00-schema.sql` 和 `sql/01-seed.sql` 即可恢复初始状态。各章的临时 schema（如 `tune`、`ch21`、`appdev`、`capstone` 等）通常会在章末清理，或由该章 setup 自行重建。

## 关于图与代码

- 书中的架构图、ER 图、执行流程图、事务时序图和索引结构图均使用 **Mermaid** 编写，本站直接渲染并支持深色模式。
- SQL 代码块带语法高亮；表格、提示块与执行计划输出尽量保留 `psql` 风格。
- 所有查询示例都在示例库上执行过；结果中的数字来自示例数据，重新初始化后应保持一致。执行计划与并发时序强调“机制 + 可复现实验”，不把某一次执行的计划当成永恒结论。

## 配套文件

- [`sql/00-schema.sql`](https://github.com/wrm244/postgresql-19-tutorial/blob/main/sql/00-schema.sql)：示例库结构
- [`sql/01-seed.sql`](https://github.com/wrm244/postgresql-19-tutorial/blob/main/sql/01-seed.sql)：示例数据
- [附录 B：示例库结构](/chapters/appendix-b-schema) 对表、约束、索引与数据规模做了汇总
- [GitHub 仓库](https://github.com/wrm244/postgresql-19-tutorial)：问题反馈与本地克隆

现在从[第 1 章 PostgreSQL 与 SQL 全景](/chapters/01-overview)开始。
