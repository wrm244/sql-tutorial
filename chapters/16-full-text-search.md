# 第 16 章 全文检索

前面几章处理的查询大多是“精确条件”或“结构化条件”：等值、范围、排序、聚合、JSON 路径。但现实中还有另一类需求：

- 在一篇文章、商品描述或工单正文里搜索关键词；
- 按相关性把最匹配的结果排在前面；
- 支持短语、词干、停用词、前缀和“排除某个词”；
- 在几十万、几百万行文本上仍然能快速返回结果。

用 `LIKE '%关键词%'` 也能做子串匹配，但它有几个根本限制：前置通配符通常无法使用普通 B-tree 索引；它不会做词形还原；它不会区分词频、标题和正文的权重；它也不擅长“包含 A 和 B 但不包含 C”以及“A 和 B 相邻”这样的查询。

PostgreSQL 内置了完整的全文检索（Full Text Search，FTS）能力：`tsvector`、`tsquery`、`@@`、词典与配置、GIN/GiST 索引、`ts_rank` 排序、`ts_headline` 高亮，以及 `ts_stat`、`ts_rewrite` 等维护工具。本章以 PostgreSQL 19 为准，从概念、查询构造、排序高亮、索引与性能，一直讲到中文场景和实战维护。

> **本章约定**
>
> - 示例在 `shop` schema 下运行，使用本地 PostgreSQL 19 验证。
> - 全文检索在 PostgreSQL 8.3 就已内置；本章会标注 `websearch_to_tsquery`、生成列、JSON 文本搜索等较新特性的版本。
> - `tsvector` 的文本搜索配置决定了分词和词干化结果；同一个文本在不同配置下可能得到不同的 lexeme。

---

## 16.0 本章准备

### 16.0.1 演示表与数据

本章使用五张演示表：

| 表 | 行数 | 用途 |
|---|---:|---|
| `shop.fts_articles` | 12 | 文章搜索、排序、高亮；`tsv` 是 stored generated column，标题权重 A、正文权重 D |
| `shop.fts_docs` | 2 | 用触发器维护 `tsvector` 的对照示例 |
| `shop.fts_products` | 20 | 中文商品名，用于 `pg_trgm` 模糊匹配 |
| `shop.fts_aliases` | 2 | `ts_rewrite` 的查询同义词表 |
| `shop.fts_big_articles` | 20000 | 演示 GIN/GiST 索引和执行计划的大表 |

在 `psql` 中执行下面的准备脚本。脚本会删除并重建本章对象，可以重复执行：

```sql
\set ON_ERROR_STOP on

DROP TABLE IF EXISTS
    shop.fts_articles,
    shop.fts_docs,
    shop.fts_products,
    shop.fts_aliases,
    shop.fts_big_articles
CASCADE;

DROP FUNCTION IF EXISTS shop.fts_docs_trigger() CASCADE;

CREATE EXTENSION IF NOT EXISTS pg_trgm;

CREATE TABLE shop.fts_articles (
    article_id integer PRIMARY KEY,
    title text,
    body text NOT NULL,
    author text NOT NULL,
    category text NOT NULL,
    tags text[] NOT NULL DEFAULT '{}',
    published_at date NOT NULL,
    views integer NOT NULL DEFAULT 0,
    tsv tsvector GENERATED ALWAYS AS (
        setweight(to_tsvector('english', coalesce(title, '')), 'A') ||
        setweight(to_tsvector('english', coalesce(body, '')), 'D')
    ) STORED
);

INSERT INTO shop.fts_articles
    (article_id, title, body, author, category, tags, published_at, views)
VALUES
(1, 'PostgreSQL Full Text Search: Indexing and Ranking',
 'PostgreSQL full text search lets you index documents and answer queries with ranking. A tsvector stores normalized lexemes, while a tsquery describes the search terms. GIN indexes make searches fast, and ts_rank or ts_rank_cd orders matching documents by relevance. Searching with plainto_tsquery is forgiving; websearch_to_tsquery accepts quoted phrases, OR, and minus signs.',
 'Alice', 'tech', ARRAY['postgresql', 'search'], '2025-01-15', 1200),
(2, 'Understanding PostgreSQL Indexes',
 'B-tree, hash, GiST, GIN, and BRIN indexes solve different problems. A query planner uses statistics to choose an index. Indexing text columns for search is different from indexing equality comparisons. Good indexes improve performance, but every index adds write cost and must be maintained.',
 'Bob', 'tech', ARRAY['postgresql', 'index'], '2025-02-10', 900),
(3, 'MVCC and Transaction Isolation in PostgreSQL',
 'PostgreSQL uses multiversion concurrency control so readers do not block writers. Transactions see snapshots, and isolation levels control which concurrent effects are visible. Repeatable Read prevents phantoms, while Serializable can abort transactions with serialization failures. Write skew is a classic anomaly to understand.',
 'Carol', 'database', ARRAY['postgresql', 'transactions'], '2025-03-05', 1500),
(4, 'JSONB in Practice',
 'JSONB stores binary JSON documents and supports GIN indexes, containment queries, and path queries. Use JSONB for flexible attributes, but keep important fields in relational columns. A JSON path query can search nested arrays and objects, and generated columns can expose frequently queried fields.',
 'David', 'tech', ARRAY['postgresql', 'jsonb'], '2025-04-01', 700),
(5, 'Backup and Recovery Strategies',
 'A backup plan should include base backups, WAL archiving, and regular restore drills. Point-in-time recovery lets you restore to a specific moment. Test recovery before an incident, monitor archive failures, and document recovery time objectives and recovery point objectives.',
 'Eve', 'ops', ARRAY['backup', 'recovery'], '2025-05-12', 500),
(6, 'Query Tuning with EXPLAIN',
 'EXPLAIN shows the query plan, and EXPLAIN ANALYZE shows actual execution time and row counts. Look for sequential scans on large tables, bad row estimates, nested loops with many iterations, and missing indexes. Statistics and maintenance work affect plan quality and query performance.',
 'Frank', 'tech', ARRAY['postgresql', 'performance'], '2025-06-20', 1100),
(7, '中文全文检索笔记',
 '中文全文检索需要分词插件，否则整段连续汉字会被当成一个词。PostgreSQL 内置的解析器没有中文分词器；可以安装 zhparser 或 pg_jieba 等扩展，或者使用 pg_trgm 做子串和模糊匹配。',
 '王强', 'database', ARRAY['chinese', 'search'], '2025-07-08', 300),
(8, 'Replication Basics',
 'Streaming replication sends WAL records from a primary to one or more standbys. A replica can serve read-only queries, and failover promotes a standby when the primary fails. Monitor replication lag and ensure the failover procedure is tested.',
 'Grace', 'ops', ARRAY['replication', 'wal'], '2025-08-19', 800),
(9, 'PostgreSQL Performance Checklist',
 'Check slow query logs, index usage, table bloat, vacuum and analyze health, connection counts, and cache hit ratios. For full text search, verify that the query uses the GIN index and that ranking does not scan too many rows. Performance work should be measured, not guessed.',
 'Henry', 'tech', ARRAY['postgresql', 'performance', 'search'], '2025-09-01', 1600),
(10, NULL,
 'A document without a title still needs indexing. This article has a NULL title to demonstrate coalesce in a generated tsvector column.',
 'Ivy', 'misc', ARRAY['edge-case'], '2025-10-11', 50),
(11, 'Phrase Search and Stop Words',
 'The fat cat sat on the mat. A fat cat ate a rat. The query parser removes stop words such as the and on. Searching for exact phrases requires phrase queries, and the distance operator lets a stop word appear between two terms. Satisfy, satisfies, and satisfied all normalize to the same lexeme.',
 'Jack', 'tech', ARRAY['search', 'phrase'], '2025-11-02', 400),
(12, 'Search Quality Evaluation',
 'Search relevance depends on ranking, query terms, document length, and user feedback. Evaluate search quality with precision and recall. A long document may contain a term many times, so normalization options can reduce length bias. Searching and search both map to the same lexeme.',
 'Kate', 'tech', ARRAY['search', 'quality'], '2025-12-01', 600);

CREATE TABLE shop.fts_docs (
    doc_id integer GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    title text,
    body text NOT NULL,
    tsv tsvector
);

CREATE FUNCTION shop.fts_docs_trigger()
RETURNS trigger
LANGUAGE plpgsql
AS $$
BEGIN
    NEW.tsv :=
        setweight(to_tsvector('english', coalesce(NEW.title, '')), 'A') ||
        setweight(to_tsvector('english', coalesce(NEW.body, '')), 'D');
    RETURN NEW;
END;
$$;

CREATE TRIGGER fts_docs_tsv
BEFORE INSERT OR UPDATE OF title, body
ON shop.fts_docs
FOR EACH ROW
EXECUTE FUNCTION shop.fts_docs_trigger();

INSERT INTO shop.fts_docs (title, body) VALUES
('Trigger-based search document', 'This document uses a trigger to maintain its tsvector column.'),
('Second document', 'The trigger updates the vector when the body changes.');

CREATE TABLE shop.fts_products (
    product_id integer GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    name text NOT NULL,
    description text
);

INSERT INTO shop.fts_products (name, description) VALUES
('PostgreSQL 实战教程', '从基础 SQL 到索引与事务'),
('PostgreSQL 性能优化', '执行计划、统计信息与索引调优'),
('PostgreSQL 从入门到精通', '系统学习 PostgreSQL'),
('PostgreSQL 高可用方案', '复制、备份与故障切换'),
('Postgres Pro 入门', 'Postgres Pro 发行版介绍'),
('pgAdmin 工具指南', '图形化管理 PostgreSQL'),
('SQL 进阶', '窗口函数与 CTE'),
('数据库系统概念', '数据库原理经典教材'),
('Redis 实战', '内存数据库与缓存'),
('Python 数据分析', 'Pandas 与数据可视化'),
('全文检索指南', '倒排索引与搜索排序'),
('PostgreSQL 源码阅读', '查询优化器与执行器'),
('PostgreSQL 扩展开发', '编写 C 扩展和 contrib 模块'),
('PostgreSQL 安全加固', '认证、权限与审计'),
('PostgreSQL 备份恢复', '逻辑备份与物理备份'),
('SQL 性能调优', '查询重写与执行计划'),
('MySQL 实战', '关系数据库开发'),
('MongoDB 实战', '文档数据库'),
('Elasticsearch 实战', '搜索引擎实践'),
('DuckDB 入门', '嵌入式分析数据库');

CREATE TABLE shop.fts_aliases (
    target tsquery PRIMARY KEY,
    substitute tsquery NOT NULL
);

INSERT INTO shop.fts_aliases VALUES
(to_tsquery('english', 'postgres'), to_tsquery('english', 'postgresql | postgres')),
(to_tsquery('english', 'fts'), to_tsquery('english', 'search | fulltext'));

CREATE TABLE shop.fts_big_articles (
    article_id integer PRIMARY KEY,
    title text NOT NULL,
    body text NOT NULL,
    tsv tsvector GENERATED ALWAYS AS (
        setweight(to_tsvector('english', title), 'A') ||
        setweight(to_tsvector('english', body), 'D')
    ) STORED
);

INSERT INTO shop.fts_big_articles (article_id, title, body)
SELECT i,
       CASE WHEN i % 1000 = 0
            THEN 'PostgreSQL rareterm article ' || i
            ELSE 'PostgreSQL study note ' || i
       END,
       'This article covers postgresql database search indexing performance query planning transactions replication backup '
       || repeat('filler ', i % 17)
FROM generate_series(1, 20000) AS i;
```

执行完成后，可以检查各表演示数据的规模：

```sql
SELECT 'articles' AS object, count(*) AS rows FROM shop.fts_articles
UNION ALL SELECT 'docs', count(*) FROM shop.fts_docs
UNION ALL SELECT 'products', count(*) FROM shop.fts_products
UNION ALL SELECT 'aliases', count(*) FROM shop.fts_aliases
UNION ALL SELECT 'big_articles', count(*) FROM shop.fts_big_articles;
```

```text
    object    | rows  
--------------+-------
 articles     |    12
 docs         |     2
 products     |    20
 aliases      |     2
 big_articles | 20000
(5 rows)
```

`fts_articles.tsv` 和 `fts_big_articles.tsv` 都是 **stored generated column**（PostgreSQL 12+）：插入或更新 `title`/`body` 时，数据库自动重新计算 `tsvector`；不需要应用代码或触发器手动维护。`fts_docs.tsv` 则故意使用触发器维护，方便在 16.4 节做对比。

> **关于 `coalesce(title, '')`**
>
> `to_tsvector(NULL)` 返回 `NULL`，而 `NULL || tsvector` 的结果也是 `NULL`。第 10 篇文章的 `title` 是 `NULL`，所以生成列里用 `coalesce(title, '')` 把标题部分变成空串，正文部分仍然会被索引。

---

## 16.1 全文检索基础

### 16.1.1 为什么 `LIKE` 不够

假设我们要找“正文里提到 PostgreSQL 和 search 的文章”，最直接的想法是：

```sql
SELECT article_id, title
FROM shop.fts_articles
WHERE body ILIKE '%PostgreSQL%'
  AND body ILIKE '%search%';
```

这条查询能返回结果，但它有几个问题：

1. **不能有效利用普通 B-tree 索引**。`%PostgreSQL%` 是前置通配符，B-tree 无法按前缀定位；数据量大时通常是顺序扫描。`pg_trgm` 扩展可以给 `ILIKE` 提供 GIN/GiST 索引，这会在 16.5 节介绍。
2. **不理解词形**。搜索 `satisfies` 时，`LIKE '%satisfies%'` 找不到文本里的 `satisfy` 或 `satisfied`；全文检索会先把它们规范化为同一个 lexeme `satisfi`。
3. **不理解停用词和短语**。用户搜 `the fat cat` 时，`the` 这类高频词通常不参与匹配；而短语查询需要保留词与词之间的位置关系。
4. **没有相关性排序**。`LIKE` 只能告诉我们“匹配/不匹配”，不能按标题命中、词频、覆盖密度排序。
5. **查询表达能力弱**。要实现“包含 A 和 B，但不包含 C”“A 与 B 相邻”“A 出现在 B 前面 3 个词以内”，用多个 `LIKE` 拼起来既慢又容易写错。

全文检索用倒排索引解决这些问题：先把文本拆成 lexeme 并记录位置和权重，再建立从 lexeme 到文档的映射；查询时把用户输入转成 `tsquery`，用 `@@` 判断文档是否匹配，用 `ts_rank` 排序，用 `ts_headline` 生成摘要。

### 16.1.2 核心对象与处理流程

```mermaid
flowchart LR
    A["原始文本<br/>title + body"] --> B["解析器 Parser<br/>ts_parse"]
    B --> C["词典 Dictionaries<br/>停用词 / 词干 / 同义词"]
    C --> D["tsvector<br/>lexeme + 位置 + 权重"]
    D --> E["GIN / GiST 索引"]
    F["用户查询文本"] --> G["查询解析<br/>to_tsquery / plainto_tsquery / websearch_to_tsquery"]
    G --> H["tsquery<br/>& | ! &lt;-&gt;"]
    H --> I["@@ 匹配"]
    E --> I
    I --> J["排序<br/>ts_rank / ts_rank_cd"]
    I --> K["高亮<br/>ts_headline"]
```

几个核心对象：

| 对象 | 作用 |
|---|---|
| **document（文档）** | 被索引的文本单元，可以是一行、一篇文章、一个 JSON 文档，或 `title || body` 的拼接 |
| **lexeme（词位）** | 经过解析器和词典处理后的规范化词元，例如 `satisfies` → `satisfi`、`rats` → `rat` |
| **`tsvector`** | 文档的全文检索表示：有序的 lexeme 列表，每个 lexeme 带位置和权重 |
| **`tsquery`** | 查询的全文检索表示：由 lexeme 和 `&`、`\|`、`!`、`<->` 等操作符组成的树 |
| **`@@`** | 匹配操作符：`tsvector @@ tsquery` 返回布尔值 |
| **text search configuration** | 解析器 + 词典映射的组合，决定如何把文本转成 lexeme，例如 `english`、`simple` |
| **text search dictionary** | 负责停用词过滤、词干化、同义词等转换，例如 `english_stem`、`simple` |
| **GIN / GiST 索引** | 加速 `@@` 匹配；GIN 是默认推荐选择，GiST 是有损签名索引 |

### 16.1.3 `tsvector`：文档的检索表示

`tsvector` 的值长这样：

```sql
SELECT 'fat:2,4 cat:3 rat:5A'::tsvector AS v;
```

```text
             v              
----------------------------
 'cat':3 'fat':2,4 'rat':5A
(1 row)
```

- `cat:3` 表示 lexeme `cat` 出现在位置 3；
- `fat:2,4` 表示 `fat` 出现在位置 2 和 4；
- `rat:5A` 表示 `rat` 出现在位置 5，权重为 `A`；
- 没有位置信息的 lexeme 只写词本身（例如 `strip` 之后）。

权重有四个等级，默认排序权重如下：

| 权重 | 默认分值 | 常见用途 |
|---|---|---:|
| `A` | 1.0 | 标题、商品名、重要字段 |
| `B` | 0.4 | 副标题、摘要 |
| `C` | 0.2 | 标签、分类 |
| `D` | 0.1 | 正文 |

用 `to_tsvector` 把文本转成 `tsvector`：

```sql
SELECT to_tsvector('english', 'The Fat Rats are satisfying their needs') AS tsv;
```

```text
                  tsv                   
----------------------------------------
 'fat':2 'need':7 'rat':3 'satisfi':5
(1 row)
```

可以看到：

- `The`、`are`、`their` 是停用词，被词典过滤掉；
- `Rats` → `rat`，`satisfying` → `satisfi`，`needs` → `need`；
- 每个 lexeme 保留了它在原文本中的位置；
- 大小写被规范化，标点被解析器当作分隔符。

`tsvector` 支持拼接、截断位置、设置权重、拆成数组等操作：

```sql
SELECT length('fat:2,4 cat:3 rat:5A'::tsvector) AS lexeme_count,
       strip('fat:2,4 cat:3 rat:5A'::tsvector) AS stripped,
       setweight('fat:2,4 cat:3 rat:5A'::tsvector, 'B') AS all_b,
       setweight('fat:2,4 cat:3 rat:5B'::tsvector, 'A', ARRAY['cat', 'rat']) AS selected_a;
```

```text
 lexeme_count |        stripped         |              all_b              |            selected_a            
--------------+-------------------------+---------------------------------+----------------------------------
            3 | 'cat' 'fat' 'rat'       | 'cat':3B 'fat':2B,4B 'rat':5B   | 'cat':3A 'fat':2,4 'rat':5A
(1 row)
```

`setweight(vector, weight)` 把所有权重设为指定值；`setweight(vector, weight, lexemes)` 只修改指定 lexeme 的权重。`strip(vector)` 去掉位置和权重，只保留 lexeme 集合，适合做“是否包含某个词”的过滤，但会失去短语匹配和排名能力。

`tsvector_to_array` 和 `unnest` 可以把 `tsvector` 拆开：

```sql
SELECT tsvector_to_array('fat:2,4 cat:3 rat:5A'::tsvector) AS lexemes;

SELECT lexeme, positions, weights
FROM unnest('fat:2,4 cat:3 rat:5A'::tsvector);
```

```text
        lexemes         
------------------------
 {cat,fat,rat}
(1 row)

 lexeme | positions | weights 
--------+-----------+---------
 fat    | {2,4}     | {D,D}
 cat    | {3}       | {D}
 rat    | {5}       | {A}
(3 rows)
```

对于文章表，`tsv` 用 `setweight(... title ..., 'A') || setweight(... body ..., 'D')` 构造，所以标题命中的排名会明显高于正文命中。`ts_filter(tsv, '{a}')` 可以只保留 A 权重（标题）的 lexeme：

```sql
SELECT ts_filter(tsv, '{a}') AS title_lexemes
FROM shop.fts_articles
WHERE article_id = 1;
```

```text
                            title_lexemes                             
----------------------------------------------------------------------
 'full':2A 'index':5A 'postgresql':1A 'rank':7A 'search':4A 'text':3A
(1 row)
```

### 16.1.4 `tsquery`：查询的检索表示

`tsquery` 由 lexeme 和操作符组成。常用操作符：

| 操作符 | 含义 | 例子 |
|---|---|---|
| `&` | 与（AND） | `'fat' & 'rat'` |
| `\|` | 或（OR） | `'fat' \| 'rat'` |
| `!` | 非（NOT） | `! 'rat'` |
| `<->` | 相邻（短语） | `'fat' <-> 'rat'` |
| `<N>` | 距离：两个词之间最多/恰好相隔 N-1 个位置 | `'fat' <2> 'rat'` |
| `<0>` | 同位置 | `'fat' <0> 'rat'` |

优先级从低到高大致是：`|`、`&`、`<->`、`!`。因此 `a & b | c` 表示 `(a & b) | c`。如果对优先级没有把握，使用括号。

```sql
SELECT to_tsquery('english', 'fat & rat') AS and_q,
       to_tsquery('english', 'fat & !rat') AS not_q,
       to_tsquery('english', 'fat <-> rat') AS phrase_q,
       to_tsquery('english', 'fat <2> rat') AS dist_q,
       to_tsquery('english', 'fat | rat') AS or_q;
```

```text
     and_q     |     not_q      |    phrase_q     |     dist_q      |     or_q      
---------------+----------------+-----------------+-----------------+---------------
 'fat' & 'rat' | 'fat' & !'rat' | 'fat' <-> 'rat' | 'fat' <2> 'rat' | 'fat' | 'rat'
(1 row)
```

`to_tsquery` 是最灵活也最“严格”的构造函数：它支持完整的操作符语法、前缀匹配（`search:*`）、词位权重过滤（`search:A`），但**语法错误会直接报错**：

```sql
SELECT to_tsquery('english', 'postgresql &');
```

```text
ERROR:  no operand in tsquery: "postgresql &"
```

生产环境接收用户输入时，通常不要直接把用户输入拼进 `to_tsquery`。`plainto_tsquery`、`phraseto_tsquery`、`websearch_to_tsquery` 会把普通文本安全地转成查询：

| 函数 | 输入理解方式 | 适合场景 |
|---|---|---|
| `to_tsquery(config, text)` | 完整 tsquery 语法；支持 `&`、`\|`、`!`、`<->`、`:*`、`:AB` | 应用自己构造查询，输入可控 |
| `plainto_tsquery(config, text)` | 把文本按空格/标点切分，所有词用 `&` 连接；忽略操作符 | 简单的“所有词都要包含”搜索框 |
| `phraseto_tsquery(config, text)` | 把文本转成短语查询，保留词序和停用词造成的距离 | 精确短语搜索 |
| `websearch_to_tsquery(config, text)` | 类似网页搜索：引号表示短语，`OR` 表示或，`-` 表示排除；**不会因语法错误报错** | 直接接收用户搜索框输入（PostgreSQL 11+） |

```sql
SELECT plainto_tsquery('english', 'The Fat Rats') AS plain,
       phraseto_tsquery('english', 'the cats ate the rats') AS phrase,
       websearch_to_tsquery('english', '"supernovae stars" -crab') AS websearch,
       websearch_to_tsquery('english', 'postgresql "full text" or ranking -mysql') AS websearch2,
       websearch_to_tsquery('english', '""" )( dummy \\ query <->') AS malformed;
```

```text
        plain        |             phrase              |         websearch         |                        websearch2                        |      malformed       
---------------------+---------------------------------+---------------------------+----------------------------------------------------------+----------------------
 'fat' & 'rat'       | 'cat' <-> 'ate' <2> 'rat'       | 'supernova' <-> 'star' & !'crab' | 'postgresql' & 'full' <-> 'text' | 'rank' & !'mysql' | 'dummi' <-> 'queri'
(1 row)
```

> **注意 `websearch_to_tsquery` 的边界**
>
> 它不会把 `&`、`|`、`!`、`<->` 当作 tsquery 操作符，也不支持前缀 `:*` 或权重 `:AB`。它只识别网页搜索风格的引号、`OR` 和减号。因此它非常适合“用户搜索框”，但不适合让用户直接写 tsquery 语法。

`numnode` 返回查询树中的节点数，`querytree` 返回可读的查询树；`tsquery_phrase` 可以构造短语查询：

```sql
SELECT numnode(plainto_tsquery('english', 'the and of')) AS stopword_nodes,
       querytree(to_tsquery('english', '!postgres')) AS not_tree,
       querytree(to_tsquery('english', 'postgres & search')) AS and_tree;

SELECT tsquery_phrase(to_tsquery('english', 'fat'), to_tsquery('english', 'rat')) AS phrase1,
       tsquery_phrase(to_tsquery('english', 'fat'), to_tsquery('english', 'rat'), 3) AS phrase3;
```

```text
 stopword_nodes | not_tree |        and_tree        
----------------+----------+------------------------
              0 | T        | 'postgr' & 'search'
(1 row)

     phrase1     |     phrase3     
-----------------+-----------------
 'fat' <-> 'rat' | 'fat' <3> 'rat'
(1 row)
```

`plainto_tsquery` 在输入全是停用词时会给出 `NOTICE`，并返回空查询（`numnode = 0`）；这不会报错，但匹配不到任何文档。

### 16.1.5 文本搜索配置、解析器与词典

`to_tsvector` 和 `to_tsquery` 的第一个参数可以是文本搜索配置名。配置决定：

- 使用哪个 **parser** 把文本切成 token；
- 每类 token 交给哪个 **dictionary** 处理；
- 是否去掉停用词、是否做词干化、是否做同义词映射。

查看当前默认配置：

```sql
SHOW default_text_search_config;
```

```text
 default_text_search_config 
----------------------------
 pg_catalog.english
(1 row)
```

`ts_debug` 可以展示一个文本经过解析器和词典后的中间结果：

```sql
SELECT alias, token, lexemes
FROM ts_debug('english', 'a fat cat sat on a mat - it ate a fat rats')
WHERE cardinality(lexemes) > 0;
```

```text
   alias   | token | lexemes 
-----------+-------+---------
 asciiword | fat   | {fat}
 asciiword | cat   | {cat}
 asciiword | sat   | {sat}
 asciiword | mat   | {mat}
 asciiword | ate   | {ate}
 asciiword | fat   | {fat}
 asciiword | rats  | {rat}
(7 rows)
```

`ts_debug` 的完整输出还会显示 `blank` 等 token 类型以及停用词（`lexemes` 为空数组）。`ts_lexize` 直接查看某个词典对单词的处理结果：

```sql
SELECT ts_lexize('english_stem', 'stars') AS stars,
       ts_lexize('english_stem', 'star') AS star,
       ts_lexize('english_stem', 'the') AS the;
```

```text
 stemmed | stemmed2 | stopword 
---------+----------+----------
 {star}  | {star}   | {}
(1 row)
```

`the` 被识别为停用词，返回空数组；`stars` 和 `star` 都被词干化为 `star`。

常用的内置配置有：

| 配置 | 特点 |
|---|---|
| `english` | 英文停用词 + Snowball 词干化；最常用于英文文本 |
| `simple` | 只做小写化，不做停用词过滤和词干化；适合精确 token 匹配或配合自定义词典 |
| `pg_catalog.english` | 显式指定 schema，适合在索引表达式和触发器中固定配置 |

> **固定配置，避免索引失效**
>
> 如果索引表达式写成 `to_tsvector(body)` 而没有显式传配置，它会使用 `default_text_search_config`。一旦会话或数据库的默认配置变化，索引表达式就可能不再与查询表达式匹配。写表达式索引、生成列或触发器时，应显式写 `to_tsvector('english', ...)`（必要时写 `'pg_catalog.english'`）。

#### 中文文本的现状

PostgreSQL 内置的 `english`、`simple` 等配置**没有中文分词器**。连续汉字会被当作一个 token：

```sql
SELECT to_tsvector('simple', 'PostgreSQL 中文全文检索') AS simple_tsv,
       to_tsvector('english', 'PostgreSQL 中文全文检索') AS english_tsv;
```

```text
           simple_tsv            |           english_tsv           
---------------------------------+---------------------------------
 'postgresql':1 '中文全文检索':2 | 'postgresql':1 '中文全文检索':2
(1 row)
```

对中文句子的影响：

```sql
SELECT article_id, title
FROM shop.fts_articles
WHERE tsv @@ to_tsquery('simple', '中文全文检索需要分词插件')
ORDER BY article_id;

SELECT article_id, title
FROM shop.fts_articles
WHERE tsv @@ websearch_to_tsquery('english', '中文')
ORDER BY article_id;

SELECT article_id, title
FROM shop.fts_articles
WHERE tsv @@ to_tsquery('simple', '中文:*')
ORDER BY article_id;
```

```text
 article_id |      title       
------------+------------------
          7 | 中文全文检索笔记
(1 row)

 article_id | title 
------------+-------
(0 rows)

 article_id |      title       
------------+------------------
          7 | 中文全文检索笔记
(1 row)
```

第 7 篇文章的正文包含完整句子“中文全文检索需要分词插件”，所以整句 token 能匹配；单独搜索“中文”匹配不到，只有用前缀 `中文:*` 才能匹配以“中文”开头的 token。要真正按中文词语检索，可以：

- 安装第三方中文分词扩展，如 `zhparser`、`pg_jieba`（需要编译/安装，不是 PostgreSQL contrib 自带）；
- 使用 `pg_trgm` 做子串和模糊匹配（16.5 节）；
- 在应用层先分词，再把词序列写入 `tsvector` 或单独的搜索字段；
- 对复杂中文搜索需求，考虑外部搜索引擎（Elasticsearch、OpenSearch 等），但要评估数据同步和运维成本。

检查本机可用扩展：

```sql
SELECT name, default_version, installed_version
FROM pg_available_extensions
WHERE name IN ('unaccent', 'pg_trgm', 'zhparser', 'pg_jieba', 'pg_bigm')
ORDER BY name;
```

```text
   name   | default_version | installed_version 
----------+-----------------+-------------------
 pg_trgm  | 1.6             | 1.6
 unaccent | 1.1             | 
(2 rows)
```

本机没有 `zhparser`、`pg_jieba`、`pg_bigm`，但有 `pg_trgm` 和 `unaccent`。

### 16.1.6 版本与限制

| 特性 | 版本说明 |
|---|---|
| 内置全文检索（`tsvector`、`tsquery`、`@@`、GIN/GiST） | PostgreSQL 8.3 起 |
| `websearch_to_tsquery` | PostgreSQL 11 起 |
| JSON/JSONB 文本搜索（`to_tsvector(json)`、`json_to_tsvector`、`ts_headline(json)` 等） | PostgreSQL 11 起 |
| 生成列（generated column） | PostgreSQL 12 起；本章用它维护 `tsv` |
| `pg_trgm` 扩展 | contrib 扩展，需 `CREATE EXTENSION` |
| `unaccent` 扩展 | contrib 扩展，需 `CREATE EXTENSION` |

使用全文检索时需要知道的限制：

| 限制 | 说明 |
|---|---|
| 单个 lexeme 长度 | 小于 2 KB |
| 每个 lexeme 的位置数 | 最多 256 个 |
| 位置编号范围 | 1 到 16383 |
| `tsvector` 大小 | 小于 1 MB |
| `tsquery` 大小 | 小于 1 MB |
| `<N>` 距离 | `N` 最大 16384 |
| 排序 | `ts_rank` 只使用当前行的统计信息，不是全局语料统计；对超大语料的相关性要求高时，需要评估外部搜索或自定义排序 |

---

## 16.2 构造查询与匹配

### 16.2.1 用 `@@` 匹配文档

`@@` 是全文检索的匹配操作符：

```sql
SELECT article_id, title
FROM shop.fts_articles
WHERE tsv @@ websearch_to_tsquery('english', 'postgresql search')
ORDER BY article_id;
```

```text
 article_id |                       title                       
------------+---------------------------------------------------
          1 | PostgreSQL Full Text Search: Indexing and Ranking
          2 | Understanding PostgreSQL Indexes
          9 | PostgreSQL Performance Checklist
(3 rows)
```

`@@` 也支持文本形式：`text @@ tsquery` 会隐式把左边转成 `to_tsvector`，`text @@ text` 等价于 `to_tsvector(left) @@ plainto_tsquery(right)`：

```sql
SELECT 'fat cats'::text @@ to_tsquery('english', 'fat & cat') AS text_tsquery,
       'fat cats'::text @@ 'fat cat'::text AS text_text;
```

```text
 text_tsquery | text_text 
--------------+-----------
 t            | t
(1 row)
```

文本形式适合临时测试，但生产查询应显式使用 `tsvector` 列和配置，避免隐式转换带来的配置/索引问题。

### 16.2.2 短语、前缀和排除

`phraseto_tsquery` 保留词序；`websearch_to_tsquery` 的引号也表示短语；`to_tsquery` 的 `:*` 表示前缀匹配：

```sql
SELECT article_id, title
FROM shop.fts_articles
WHERE tsv @@ phraseto_tsquery('english', 'full text search')
ORDER BY article_id;

SELECT article_id, title
FROM shop.fts_articles
WHERE tsv @@ websearch_to_tsquery('english', '"full text" -mysql')
ORDER BY article_id;

SELECT article_id, title
FROM shop.fts_articles
WHERE tsv @@ to_tsquery('english', 'search:*')
ORDER BY article_id;
```

```text
 article_id |                       title                       
------------+---------------------------------------------------
          1 | PostgreSQL Full Text Search: Indexing and Ranking
          9 | PostgreSQL Performance Checklist
(2 rows)

 article_id |                       title                       
------------+---------------------------------------------------
          1 | PostgreSQL Full Text Search: Indexing and Ranking
          9 | PostgreSQL Performance Checklist
(2 rows)

 article_id |                       title                       
------------+---------------------------------------------------
          1 | PostgreSQL Full Text Search: Indexing and Ranking
          2 | Understanding PostgreSQL Indexes
          4 | JSONB in Practice
          9 | PostgreSQL Performance Checklist
         11 | Phrase Search and Stop Words
         12 | Search Quality Evaluation
(6 rows)
```

`search:*` 能匹配 `search`、`searching`、`searches`、`searched` 等所有以 `search` 开头的 lexeme；文章 4 的正文有 `search`，文章 12 的标题/正文有 `Searching`/`search`，所以它们都被返回。

停用词会影响短语查询，但 `phraseto_tsquery` 会保留停用词造成的距离：

```sql
SELECT phraseto_tsquery('english', 'the cats ate the rats') AS phrase_query,
       to_tsquery('english', 'cat <-> ate <2> rat') AS explicit_query;
```

```text
             phrase_query              |        explicit_query        
---------------------------------------+------------------------------
 'cat' <-> 'ate' <2> 'rat'             | 'cat' <-> 'ate' <2> 'rat'
(1 row)
```

文章 11 的文本包含 `The fat cat sat on the mat` 和 `A fat cat ate a rat`，可以用来验证词干、停用词和短语：

```sql
SELECT article_id, title
FROM shop.fts_articles
WHERE tsv @@ to_tsquery('english', 'satisfy')
ORDER BY article_id;

SELECT article_id, title
FROM shop.fts_articles
WHERE tsv @@ websearch_to_tsquery('english', 'fat cat')
ORDER BY article_id;
```

```text
 article_id |            title             
------------+------------------------------
         11 | Phrase Search and Stop Words
(1 row)

 article_id |            title             
------------+------------------------------
         11 | Phrase Search and Stop Words
(1 row)
```

`satisfy`、`satisfies`、`satisfied` 都被词干化为 `satisfi`，所以查询 `satisfy` 能命中文章 11。

### 16.2.3 查看查询树与词位权重

```sql
SELECT to_tsquery('english', 'search:AB') AS weighted_query,
       to_tsvector('english', 'search') @@ to_tsquery('english', 'search:AB') AS weighted_match,
       setweight(to_tsvector('english', 'search'), 'A') @@ to_tsquery('english', 'search:A') AS a_match;
```

```text
 weighted_query | weighted_match | a_match 
----------------+----------------+---------
 'search':AB    | f              | t
(1 row)
```

`search:AB` 只匹配权重为 A 或 B 的 lexeme；普通的 `to_tsvector('english', 'search')` 产生的是 D 权重，所以 `weighted_match` 是 `f`。给 lexeme 设置 A 权重后，`search:A` 才匹配。这个特性适合“只在标题中搜索”或“只匹配重要字段”的场景；如果只是想过滤字段，通常直接对 `setweight` 后的 `tsvector` 使用 `ts_filter` 或单独建标题索引更清晰。

### 16.2.4 查询重写与同义词

`ts_rewrite` 可以根据一张映射表把查询中的某些子查询替换成另一个查询，实现简单的同义词/别名扩展。演示表 `shop.fts_aliases` 有两行：

```sql
SELECT target, substitute FROM shop.fts_aliases ORDER BY target;
```

```text
   target    |        substitute         
-------------+---------------------------
 'fts'       | 'search' | 'fulltext'
 'postgr'    | 'postgresql' | 'postgres'
(2 rows)
```

```sql
SELECT ts_rewrite(
           to_tsquery('english', 'postgres & search'),
           'SELECT target, substitute FROM shop.fts_aliases ORDER BY target'
       ) AS rewritten;

SELECT ts_rewrite(
           to_tsquery('english', 'postgres & fts'),
           'SELECT target, substitute FROM shop.fts_aliases ORDER BY target'
       ) AS rewritten2;
```

```text
               rewritten                
----------------------------------------
 'search' & ( 'postgr' | 'postgresql' )
(1 row)

                       rewritten2                        
---------------------------------------------------------
 ( 'fulltext' | 'search' ) & ( 'postgr' | 'postgresql' )
(1 row)
```

`ts_rewrite` 的第二个参数是一条返回 `(target tsquery, substitute tsquery)` 的 SQL 查询；它会反复应用规则，直到没有可替换的节点。规则表要控制好数量，避免循环重写和查询树膨胀。对于复杂的同义词、拼写纠错和分词需求，通常还是应该在应用层或搜索服务中处理。

### 16.2.5 用 `ts_stat` 统计词频

`ts_stat` 扫描一个返回 `tsvector` 的查询，统计每个 lexeme 出现在多少文档（`ndoc`）以及总共出现多少次（`nentry`）：

```sql
SELECT word, ndoc, nentry
FROM ts_stat($$SELECT tsv FROM shop.fts_articles$$)
ORDER BY ndoc DESC, nentry DESC, word
LIMIT 10;
```

```text
    word    | ndoc | nentry 
------------+------+--------
 queri      |    8 |     15
 index      |    6 |     15
 search     |    6 |     15
 document   |    5 |      7
 postgresql |    5 |      7
 gin        |    4 |      4
 use        |    4 |      4
 rank       |    3 |      6
 column     |    3 |      4
 perform    |    3 |      4
(10 rows)
```

`ts_stat` 的第二个参数可以限制统计哪些权重：

```sql
SELECT word, ndoc, nentry
FROM ts_stat($$SELECT tsv FROM shop.fts_articles$$, 'A')
ORDER BY nentry DESC, word
LIMIT 10;
```

```text
       word       | ndoc | nentry 
------------------+------+--------
 postgresql       |    4 |      4
 search           |    3 |      3
 index            |    2 |      2
 中文全文检索笔记 |    1 |      1
 backup           |    1 |      1
 basic            |    1 |      1
 checklist        |    1 |      1
 evalu            |    1 |      1
 explain          |    1 |      1
 full             |    1 |      1
(10 rows)
```

`ts_stat` 适合做“词云”、索引质量检查、停用词候选发现和查询词分析；它扫描的是你传入的 `tsvector` 集合，不是数据库级全局统计。

---

## 16.3 排序与高亮

### 16.3.1 相关性排序：`ts_rank` 与 `ts_rank_cd`

全文检索匹配到多行后，通常需要按相关性排序。PostgreSQL 提供两个排序函数：

- `ts_rank`：基于词频和权重；对词的位置不敏感；
- `ts_rank_cd`：基于“覆盖密度”（cover density），会考虑查询词之间的位置距离，短语相邻的文档得分更高。

完整签名：

```text
ts_rank([ weights float4[], ] vector tsvector, query tsquery [, normalization integer])
ts_rank_cd([ weights float4[], ] vector tsvector, query tsquery [, normalization integer])
```

> **参数顺序容易写错**
>
> `weights` 必须放在最前面，并且类型是 `real[]`/`float4[]`。写成 `ts_rank(tsv, query, '{...}'::real[])` 会报 `function ts_rank(tsvector, tsquery, real[]) does not exist`；权重应放在第一个参数，例如 `ts_rank('{0.1,0.2,0.4,1.0}'::real[], tsv, query)`。

默认权重是 `{0.1, 0.2, 0.4, 1.0}`，顺序对应 `{D, C, B, A}`。每个权重应在 0 到 1 之间；超出范围会报错：

```sql
SELECT ts_rank(tsv, websearch_to_tsquery('english', 'postgresql search')) AS rank,
       ts_rank_cd(tsv, websearch_to_tsquery('english', 'postgresql search')) AS rank_cd
FROM shop.fts_articles
WHERE article_id = 1;

SELECT ts_rank('{0.1, 0.2, 0.4, 2.0}'::real[], tsv, websearch_to_tsquery('english', 'postgresql search'))
FROM shop.fts_articles WHERE article_id = 1;
```

```text
      rank      |   rank_cd   
----------------+-------------
 0.9854463      | 0.4121212
(1 row)

ERROR:  weight out of range
```

按排名排序：

```sql
SELECT article_id, title,
       ts_rank(tsv, query) AS rank,
       ts_rank_cd(tsv, query) AS rank_cd
FROM shop.fts_articles,
     websearch_to_tsquery('english', 'postgresql search') AS query
WHERE tsv @@ query
ORDER BY rank DESC, article_id;
```

```text
 article_id |                       title                       |     rank      |   rank_cd   
------------+---------------------------------------------------+---------------+-------------
          1 | PostgreSQL Full Text Search: Indexing and Ranking |     0.9854463 |   0.4121212
          9 | PostgreSQL Performance Checklist                  |   0.001289585 | 0.007575758
          2 | Understanding PostgreSQL Indexes                  | 0.00047441525 | 0.006734007
(3 rows)
```

文章 1 的标题和正文都命中 `PostgreSQL` 和 `search`，并且标题权重 A 拉高了得分；文章 9 和 2 只在正文或标题的少量位置命中，得分明显更低。`ts_rank_cd` 在文章 1 上也更高，因为两个查询词出现得更集中。

#### 归一化选项

不同文档长度不同：长文档出现某个词很多次，不代表它一定更相关。`normalization` 是一个位掩码，用来调整排名：

| 值 | 含义 |
|---:|---|
| 0 | 忽略文档长度（默认） |
| 1 | 除以 `1 + log(length)` |
| 2 | 除以 `length` |
| 4 | 除以平均词间距离（仅 `ts_rank_cd`） |
| 8 | 除以文档中唯一词的数量 |
| 16 | 除以 `1 + log(唯一词数量)` |
| 32 | 将排名归一化到 `rank / (rank + 1)` |

```sql
SELECT article_id, title,
       round(ts_rank(tsv, query, 32)::numeric, 4) AS rank_norm32,
       round(ts_rank_cd(tsv, query, 32)::numeric, 4) AS cd_norm32
FROM shop.fts_articles,
     websearch_to_tsquery('english', 'postgresql search') AS query
WHERE tsv @@ query
ORDER BY rank_norm32 DESC, article_id;
```

```text
 article_id |                       title                       | rank_norm32 | cd_norm32 
------------+---------------------------------------------------+-------------+-----------
          1 | PostgreSQL Full Text Search: Indexing and Ranking |      0.4963 |    0.2918
          9 | PostgreSQL Performance Checklist                  |      0.0013 |    0.0075
          2 | Understanding PostgreSQL Indexes                  |      0.0005 |    0.0067
(3 rows)
```

`ts_rank` 的权重数组可以调整各字段的重要性；例如让标题权重更高：

```sql
SELECT article_id, title,
       round(ts_rank('{0.1, 0.2, 0.4, 1.0}'::real[], tsv, query, 0)::numeric, 4) AS rank_default,
       round(ts_rank('{0.05, 0.1, 0.2, 0.5}'::real[], tsv, query, 0)::numeric, 4) AS rank_low
FROM shop.fts_articles,
     websearch_to_tsquery('english', 'postgresql search') AS query
WHERE article_id IN (1, 9)
ORDER BY article_id;
```

```text
 article_id |                       title                       | rank_default | rank_low 
------------+---------------------------------------------------+--------------+----------
          1 | PostgreSQL Full Text Search: Indexing and Ranking |       0.9854 |   0.6115
          9 | PostgreSQL Performance Checklist                  |       0.0013 |   0.0006
(2 rows)
```

`ts_rank_cd` 对 `strip` 掉位置的 `tsvector` 无法计算覆盖密度，会返回 0：

```sql
SELECT ts_rank_cd(strip(tsv), websearch_to_tsquery('english', 'postgresql search')) AS stripped_rank
FROM shop.fts_articles WHERE article_id = 1;
```

```text
 stripped_rank 
---------------
             0
(1 row)
```

> **排序不是全局相关性**
>
> `ts_rank` 只使用当前行内的词频、权重和位置信息，不统计整个语料库的 IDF，也不理解用户点击行为。对于小中型站内搜索，它通常足够；对搜索质量要求很高的场景，需要评估外部搜索引擎或自定义排序模型。

### 16.3.2 高亮摘要：`ts_headline`

`ts_headline` 从文档中提取包含查询词的片段，并用标记包住匹配词。它接收原始文本（`text`、`json` 或 `jsonb`），**不是** `tsvector`：

```sql
SELECT article_id,
       ts_headline('english', body, websearch_to_tsquery('english', 'postgresql search')) AS default_snippet
FROM shop.fts_articles
WHERE article_id = 1;
```

```text
 article_id |                                                default_snippet                                                 
------------+----------------------------------------------------------------------------------------------------------------
          1 | <b>PostgreSQL</b> full text <b>search</b> lets you index documents and answer queries with ranking. A tsvector
(1 row)
```

默认标记是 `<b>` 和 `</b>`；可以通过选项自定义：

```sql
SELECT article_id,
       ts_headline('english', body, websearch_to_tsquery('english', 'postgresql search'),
                   'StartSel=<mark>, StopSel=</mark>, MaxWords=18, MinWords=8, MaxFragments=2, FragmentDelimiter=" ... "') AS snippet
FROM shop.fts_articles
WHERE article_id = 1;
```

```text
 article_id |                                                                       snippet                                                                        
------------+------------------------------------------------------------------------------------------------------------------------------------------------------
          1 | <mark>PostgreSQL</mark> full text <mark>search</mark> lets you index documents and answer queries with ranking. A tsvector stores normalized lexemes
(1 row)
```

常用选项：

| 选项 | 默认值 | 含义 |
|---|---|---|
| `MaxWords` | 35 | 每个片段最多保留的词数 |
| `MinWords` | 15 | 每个片段最少保留的词数 |
| `ShortWord` | 3 | 片段边界处短于该长度的词会被忽略 |
| `HighlightAll` | `false` | 是否高亮整个文档 |
| `MaxFragments` | 0 | 最多返回多少个片段；0 表示只返回一个片段 |
| `StartSel` / `StopSel` | `<b>` / `</b>` | 高亮开始/结束标记 |
| `FragmentDelimiter` | ` ... ` | 多片段之间的分隔符 |

`ts_headline` 也支持 JSON/JSONB 文档（PostgreSQL 11+）：

```sql
SELECT ts_headline('english', '{"title": "PostgreSQL search", "body": "Full text search and ranking."}'::jsonb,
                   websearch_to_tsquery('english', 'search')) AS json_headline;
```

```text
                                     json_headline                                     
---------------------------------------------------------------------------------------
 {"body": "Full text <b>search</b> and ranking.", "title": "PostgreSQL <b>search</b>"}
(1 row)
```

> **安全警告：`ts_headline` 的输出不是 HTML 安全的**
>
> 文档内容会原样出现在输出中，只有匹配词被加上标记。如果文档来自不可信用户输入，直接作为 HTML 返回会造成 XSS。必须在应用层对输出做 HTML 转义，或使用纯文本输出/自定义安全的渲染流程。`ts_headline` 需要读取原始文本，比单纯 `@@` 匹配更昂贵，通常只对当前页的少量结果调用。

### 16.3.3 综合搜索示例

把查询构造、匹配、排序、高亮组合起来，写一个“技术类文章搜索”的查询：

```sql
SELECT article_id, title,
       round(ts_rank(tsv, query)::numeric, 4) AS rank,
       ts_headline('english', body, query,
                   'StartSel=<mark>, StopSel=</mark>, MaxWords=20, MinWords=8, MaxFragments=1') AS snippet
FROM shop.fts_articles,
     websearch_to_tsquery('english', 'postgresql search') AS query
WHERE tsv @@ query
  AND category = 'tech'
ORDER BY rank DESC, article_id
LIMIT 3;
```

```text
 article_id |                       title                       |  rank  |                                                                           snippet                                                                           
------------+---------------------------------------------------+--------+-------------------------------------------------------------------------------------------------------------------------------------------------------------
          1 | PostgreSQL Full Text Search: Indexing and Ranking | 0.9854 | <mark>PostgreSQL</mark> full text <mark>search</mark> lets you index documents and answer queries with ranking. A tsvector stores normalized lexemes, while
          9 | PostgreSQL Performance Checklist                  | 0.0013 | Check slow query logs, index usage, table bloat
          2 | Understanding PostgreSQL Indexes                  | 0.0005 | B-tree, hash, GiST, GIN, and BRIN indexes
(3 rows)
```

这里：

- `websearch_to_tsquery` 安全地解析用户搜索词；
- `WHERE tsv @@ query AND category = 'tech'` 先用全文检索和普通列过滤缩小结果集；
- `ORDER BY rank DESC` 按相关性排序；
- `ts_headline` 只对返回的前 3 行生成摘要；
- `LIMIT 3` 避免为大量结果生成高亮。

在实际应用中，排序和高亮通常分成两步：先查出当前页的文章 ID 和排名，再只对当前页的 ID 生成 `ts_headline`，避免对大结果集执行昂贵的文本处理。

---

## 16.4 索引与性能

全文检索的查询性能主要取决于两点：`WHERE tsv @@ query` 能否使用索引快速筛出候选行，以及排序、高亮等操作是否只作用于少量候选行。PostgreSQL 为 `tsvector` 提供 GIN 和 GiST 两种索引，其中 GIN 是全文检索的首选。

### 16.4.1 GIN 与 GiST：两种全文索引

| 维度 | GIN（Generalized Inverted Index） | GiST（Generalized Search Tree） |
|---|---|---|
| 索引结构 | 倒排索引：每个词位（lexeme）对应一组匹配位置 | 签名索引：把文档的词哈希成一个固定长度位串 |
| 查询性能 | 通常更快，尤其适合多词查询和 `@@` 匹配 | 较快，但可能产生误报，需要回表检查 |
| 索引大小 | 通常更大，因为保存词位和位置信息 | 通常更小，但签名越短误报越多 |
| 写入成本 | 较高，批量写入后需要维护 GIN pending list | 通常更低 |
| 权重查询 | 不保存权重标签，带权重的查询需要回表 recheck | 签名同样不保存权重，带权重的查询需要回表 recheck |
| 适用场景 | 读多写少、需要高效全文搜索 | 写多读少、数据量较小或需要支持 `tsquery` 索引 |

GIN 索引保存的是文档中的词位及匹配位置，而不是完整的 `tsvector`。因此，当查询涉及权重（例如 `ts_rank` 使用 A/B/C/D 权重）时，PostgreSQL 需要读取堆表中的 `tsvector` 做精确检查；这属于正常行为，不代表索引失效。

先在 20,000 行的 `shop.fts_big_articles` 上创建 GIN 索引：

```sql
CREATE INDEX fts_big_articles_tsv_gin
    ON shop.fts_big_articles USING gin (tsv);

ANALYZE shop.fts_big_articles;
```

```text
CREATE INDEX
ANALYZE
```

`rareterm` 只出现在每 1,000 行中的一行，选择性很好：

```sql
EXPLAIN (COSTS OFF)
SELECT article_id, title
FROM shop.fts_big_articles
WHERE tsv @@ to_tsquery('english', 'rareterm')
LIMIT 5;
```

```text
                         QUERY PLAN                         
------------------------------------------------------------
 Limit
   ->  Bitmap Heap Scan on fts_big_articles
         Recheck Cond: (tsv @@ '''rareterm'''::tsquery)
         ->  Bitmap Index Scan on fts_big_articles_tsv_gin
               Index Cond: (tsv @@ '''rareterm'''::tsquery)
(5 rows)
```

```sql
SELECT count(*) AS rareterm_rows
FROM shop.fts_big_articles
WHERE tsv @@ to_tsquery('english', 'rareterm');

SELECT article_id, title
FROM shop.fts_big_articles
WHERE tsv @@ to_tsquery('english', 'rareterm')
ORDER BY article_id
LIMIT 3;
```

```text
 rareterm_rows 
---------------
            20
(1 row)

 article_id |                 title                 
------------+---------------------------------------
       1000 | PostgreSQL rareterm article 1000
       2000 | PostgreSQL rareterm article 2000
       3000 | PostgreSQL rareterm article 3000
(3 rows)
```

如果查询词匹配几乎所有行，情况就不同了。下面的查询匹配全部 20,000 行，还需要按 `ts_rank` 排序后取前 5 行：

```sql
EXPLAIN (COSTS OFF)
SELECT article_id, title,
       ts_rank(tsv, to_tsquery('english', 'postgresql & search')) AS rank
FROM shop.fts_big_articles
WHERE tsv @@ to_tsquery('english', 'postgresql & search')
ORDER BY rank DESC
LIMIT 5;
```

```text
                                  QUERY PLAN                                   
-------------------------------------------------------------------------------
 Limit
   ->  Sort
         Sort Key: (ts_rank(tsv, '''postgresql'' & ''search'''::tsquery)) DESC
         ->  Seq Scan on fts_big_articles
               Filter: (tsv @@ '''postgresql'' & ''search'''::tsquery)
(5 rows)
```

这里规划器选择顺序扫描，因为几乎所有行都满足条件：使用 GIN 索引会访问大量堆页，再对每一行计算排名，成本反而更高。`LIMIT 5` 也不能让排序提前结束，因为必须先计算所有候选行的排名才能知道哪 5 行最高。这个例子说明：

- 全文索引解决的是“快速找到匹配行”，不是“替代排序”；
- 排序和 `LIMIT` 在匹配行很多时仍然昂贵；
- 应用层应尽量先用结构化条件（分类、时间、状态、租户等）缩小范围，再按相关性排序；
- 对于高频、超大结果集的搜索，考虑外部搜索引擎或离线预计算。

GiST 索引适合较小的表或写入频繁的场景。下面的示例在 12 行的 `shop.fts_articles` 上创建 GiST 索引，并临时关闭顺序扫描以观察索引访问路径：

```sql
CREATE INDEX fts_articles_tsv_gist
    ON shop.fts_articles USING gist (tsv);

SET enable_seqscan = off;
EXPLAIN (COSTS OFF)
SELECT article_id, title
FROM shop.fts_articles
WHERE tsv @@ websearch_to_tsquery('english', 'postgresql search');
RESET enable_seqscan;
```

```text
SET
                          QUERY PLAN                           
---------------------------------------------------------------
 Index Scan using fts_articles_tsv_gist on fts_articles
   Index Cond: (tsv @@ '''postgresql'' & ''search'''::tsquery)
(2 rows)

RESET
```

在 12 行的小表上，正常执行时规划器通常会选择顺序扫描，这是合理的。GiST 索引的签名长度由 `siglen` 控制，默认 124 字节，最大 2024 字节：

```text
CREATE INDEX ... USING gist (tsv WITH (siglen = 256));
```

更长的签名可以减少哈希冲突导致的误报，但会增加索引大小和构建成本。生产环境选择索引类型时，应基于真实数据量、读写比例和执行计划做基准测试，而不是只看理论。

### 16.4.2 生成列、表达式索引与触发器

维护 `tsvector` 有三种常见方式：

| 方式 | 优点 | 注意点 |
|---|---|---|
| 生成列（`GENERATED ALWAYS AS ... STORED`） | 自动随源列更新，应用无需关心，查询直接使用 `tsv` | 需要修改表结构；生成列表达式必须确定；不能直接写入生成列 |
| 表达式索引 | 不改表结构即可为已有列建全文索引 | 查询表达式必须与索引表达式完全一致；配置、`coalesce`、连接方式都要一致 |
| 触发器 | 灵活，可做条件更新、跨列组合、自定义逻辑 | 每行触发有开销；需要维护函数和触发器；容易漏掉更新路径 |

本章的 `shop.fts_articles` 和 `shop.fts_big_articles` 使用生成列；`shop.fts_docs` 使用触发器。先看触发器维护的文档表：

```sql
SELECT doc_id, title, tsv
FROM shop.fts_docs
ORDER BY doc_id;
```

```text
 doc_id |             title             |                                                             tsv                                                             
--------+-------------------------------+-----------------------------------------------------------------------------------------------------------------------------
      1 | Trigger-based search document | 'base':3A 'column':15 'document':5A,7 'maintain':12 'search':4A 'trigger':2A,10 'trigger-bas':1A 'tsvector':14 'use':8
      2 | Second document               | 'bodi':10 'chang':11 'document':2A 'second':1A 'trigger':4 'updat':5 'vector':7
(2 rows)
```

当 `body` 更新时，触发器会重新计算整行 `tsv`：

```sql
UPDATE shop.fts_docs
SET body = 'The trigger recalculates the vector when the body changes, including new terms such as ranking.'
WHERE doc_id = 2
RETURNING doc_id, tsv;
```

```text
 doc_id |                                                                                             tsv                                                                                             
--------+-----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------
      2 | 'bodi':10 'chang':11 'document':2A 'includ':12 'new':13 'rank':17 'recalcul':5 'second':1A 'term':14 'trigger':4 'vector':7
(1 row)

UPDATE 1
```

生成列同样会自动更新。下面的更新在事务中执行后立即回滚，便于观察 `ts_filter` 的变化而不改变演示数据：

```sql
BEGIN;
UPDATE shop.fts_articles
SET title = 'PostgreSQL Full Text Search: Indexing and Ranking, Query Tuning'
WHERE article_id = 1
RETURNING article_id, ts_filter(tsv, '{a}');
ROLLBACK;
```

```text
BEGIN
 article_id |                                         ts_filter                                         
------------+-------------------------------------------------------------------------------------------
          1 | 'full':2A 'index':5A 'postgresql':1A 'queri':8A 'rank':7A 'search':4A 'text':3A 'tune':9A
(1 row)

UPDATE 1
ROLLBACK
```

PostgreSQL 还内置了 `tsvector_update_trigger`，不需要自己写 PL/pgSQL 函数。注意触发器中使用的配置名必须是 schema-qualified 的（例如 `pg_catalog.english`），否则函数可能找不到配置：

```sql
DROP TABLE IF EXISTS fts_builtin_demo;
CREATE TEMP TABLE fts_builtin_demo (
    id integer,
    title text,
    body text,
    tsv tsvector
);

CREATE TRIGGER fts_builtin_demo_tsv
BEFORE INSERT OR UPDATE OF title, body
ON fts_builtin_demo
FOR EACH ROW
EXECUTE FUNCTION tsvector_update_trigger(tsv, 'pg_catalog.english', title, body);

INSERT INTO fts_builtin_demo (id, title, body)
VALUES (1, 'Title Here', 'The body text is here');

SELECT id, tsv FROM fts_builtin_demo;
```

```text
 id |            tsv             
----+----------------------------
  1 | 'bodi':4 'text':5 'titl':1
(1 row)
```

表达式索引的优点是无需修改表结构，但查询必须重复完全相同的表达式。下面的表达式索引使用 `coalesce` 处理可空列：

```sql
CREATE INDEX fts_big_articles_expr_gin
    ON shop.fts_big_articles
    USING gin (to_tsvector('english', coalesce(title, '') || ' ' || coalesce(body, '')));

ANALYZE shop.fts_big_articles;

EXPLAIN (COSTS OFF)
SELECT article_id, title
FROM shop.fts_big_articles
WHERE to_tsvector('english', coalesce(title, '') || ' ' || coalesce(body, '')) @@ to_tsquery('english', 'rareterm')
LIMIT 5;
```

```text
                                                        QUERY PLAN                                                        
--------------------------------------------------------------------------------------------------------------------------
 Limit
   ->  Bitmap Heap Scan on fts_big_articles
         Recheck Cond: (to_tsvector('english'::regconfig, ((title || ' '::text) || body)) @@ '''rareterm'''::tsquery)
         ->  Bitmap Index Scan on fts_big_articles_expr_gin
               Index Cond: (to_tsvector('english'::regconfig, ((title || ' '::text) || body)) @@ '''rareterm'''::tsquery)
(5 rows)
```

这个例子中 `title` 和 `body` 都声明为 `NOT NULL`，规划器把 `coalesce(title, '') || ' ' || coalesce(body, '')` 化简成了 `title || ' ' || body`，仍然能匹配索引表达式。如果查询写成 `to_tsvector('simple', ...)`、使用不同的分隔符，或者漏掉 `coalesce` 而索引里有时又包含它，规划器就无法使用这个索引。因此，**生成列通常比表达式索引更容易保持一致**：把表达式定义在表结构里，所有查询都只引用 `tsv` 列。

### 16.4.3 维护与监控

索引不是建完就不用管。GIN 的 `fastupdate` 默认开启，新写入的索引项先进入 pending list，查询会合并 pending list 与主索引；当 pending list 过大时，查询和写入性能都会下降。`VACUUM` 或 `gin_clean_pending_list` 可以清理 pending list：

```sql
VACUUM (ANALYZE) shop.fts_big_articles;

SELECT gin_clean_pending_list('shop.fts_big_articles_tsv_gin') AS cleaned;
```

```text
VACUUM
 cleaned 
---------
       0
(1 row)
```

查看本章创建的全文相关索引大小：

```sql
SELECT relname,
       indexrelname,
       pg_size_pretty(pg_relation_size(indexrelid)) AS size
FROM pg_stat_user_indexes
WHERE relname IN ('fts_articles', 'fts_big_articles', 'fts_products')
  AND indexrelname NOT LIKE '%_pkey'
ORDER BY pg_relation_size(indexrelid) DESC, indexrelname;
```

```text
        relname        |         indexrelname         |   size   
-----------------------+------------------------------+----------
 fts_big_articles      | fts_big_articles_expr_gin    | 1584 kB
 fts_big_articles      | fts_big_articles_tsv_gin     | 1584 kB
 fts_articles          | fts_articles_tsv_gist        | 8192 bytes
(3 rows)
```

在 PostgreSQL 19 中，可以使用 `REINDEX INDEX CONCURRENTLY` 在不阻塞写入的情况下重建索引；`CREATE INDEX CONCURRENTLY` 和 `DROP INDEX CONCURRENTLY` 也适用于在线变更，但它们不能在事务块中执行：

```sql
REINDEX INDEX CONCURRENTLY shop.fts_big_articles_tsv_gin;
```

```text
REINDEX
```

```text
-- 在线创建/删除索引的语法示例（不能放在 BEGIN ... COMMIT 中）
CREATE INDEX CONCURRENTLY fts_big_articles_body_trgm
    ON shop.fts_big_articles USING gin (body gin_trgm_ops);
DROP INDEX CONCURRENTLY fts_big_articles_body_trgm;
```

日常维护清单：

- 大批量导入后执行 `ANALYZE`，让规划器获得最新的行数和分布统计；
- 监控 GIN 索引大小、`idx_scan` 和查询延迟，避免索引膨胀；
- 写入高峰时关注 GIN pending list 和 `fastupdate` 的影响，必要时调整 `gin_pending_list_limit` 或定期 `VACUUM`；
- 使用 `REINDEX INDEX CONCURRENTLY` 重建膨胀索引，避免长时间阻塞写入；
- 通过 `ts_stat`、`ts_debug` 和慢查询日志检查词位质量与查询计划。

---

## 16.5 中文与 `pg_trgm`

### 16.5.1 中文分词限制回顾

16.1 节已经看到：PostgreSQL 内置解析器不会把连续的中文切成词，`to_tsvector('simple', '中文全文检索')` 会把整段当成一个词位。对于中文内容，常见方案有：

1. 安装第三方中文分词扩展（如 `zhparser`、`pg_jieba`），创建自定义文本搜索配置；
2. 使用 `pg_trgm` 做子串、模糊匹配和相似度排序；
3. 在应用层分词后写入单独的 `tsvector` 列，查询时使用相同的分词规则；
4. 对搜索质量要求很高时，使用 Elasticsearch、OpenSearch 等外部搜索引擎。

本章环境没有安装中文分词扩展，因此下面用 `pg_trgm` 演示中文商品名的模糊搜索。先看 `simple` 配置对中文商品名的实际效果：

```sql
SELECT product_id, name
FROM shop.fts_products
WHERE to_tsvector('simple', name) @@ to_tsquery('simple', '实战')
ORDER BY product_id;
```

```text
 product_id |        name        
------------+--------------------
          9 | Redis 实战
         17 | MySQL 实战
         18 | MongoDB 实战
         19 | Elasticsearch 实战
(4 rows)
```

```sql
SELECT product_id, name
FROM shop.fts_products
WHERE to_tsvector('simple', name) @@ to_tsquery('simple', '实战:*')
ORDER BY product_id;
```

```text
 product_id |         name         
------------+----------------------
          1 | PostgreSQL 实战教程
          9 | Redis 实战
         17 | MySQL 实战
         18 | MongoDB 实战
         19 | Elasticsearch 实战
(5 rows)
```

注意“实战教程”是一个连续 token，所以查询 `'实战'` 不会命中它；使用前缀匹配 `'实战:*'` 才会命中。这种“空格分隔的词能匹配、连续中文只能整词或前缀匹配”的行为，正是内置解析器没有中文分词器导致的。

### 16.5.2 `pg_trgm` 原理与函数

`pg_trgm` 把字符串切成连续的三字符片段（trigram），并为每个片段建立索引。它不依赖分词，因此适合：

- `LIKE` / `ILIKE` 子串搜索；
- 拼写错误、近似词的模糊匹配；
- 中文按字符片段匹配（虽然按字节编码，但对 CJK 字符串同样能工作）；
- 与全文检索组合：全文检索负责词和相关性，`pg_trgm` 负责子串和容错。

创建扩展并查看函数和阈值：

```sql
CREATE EXTENSION IF NOT EXISTS pg_trgm;

LOAD 'pg_trgm';
SHOW pg_trgm.similarity_threshold;
SHOW pg_trgm.word_similarity_threshold;
SHOW pg_trgm.strict_word_similarity_threshold;
```

```text
 pg_trgm.similarity_threshold 
------------------------------
 0.3
(1 row)

 pg_trgm.word_similarity_threshold 
-----------------------------------
 0.6
(1 row)

 pg_trgm.strict_word_similarity_threshold 
------------------------------------------
 0.5
(1 row)
```

在 PostgreSQL 中，`pg_trgm` 的 GUC 参数只有在扩展库加载到当前会话后才可见。如果在新会话中直接 `SHOW pg_trgm.similarity_threshold` 报 `unrecognized configuration parameter`，先调用一次 `similarity()` 等函数，或执行 `LOAD 'pg_trgm';`。

`show_trgm` 展示字符串被切成的 trigram：

```sql
SELECT show_trgm('cat') AS trigrams,
       show_trgm('中文') AS cjk_trigrams;
```

```text
           trigrams            |            cjk_trigrams            
-------------------------------+------------------------------------
 {"  c"," ca","at ",cat}       | {0xb25ffd,0xb30af1,0x780fe8}
(1 row)
```

字符串首尾会补空格，因此短字符串也能生成片段。中文 trigram 在输出中显示为十六进制字节，这是正常的内部表示。

相似度函数和操作符：

```sql
SELECT similarity('PostgreSQL 实战教程', 'postgres') AS sim_en,
       similarity('中文全文检索', '全文检索') AS sim_zh,
       word_similarity('全文检索', '中文全文检索') AS word_sim;
```

```text
   sim_en   |   sim_zh   | word_sim 
------------+------------+----------
 0.47058824 | 0.33333334 |      0.6
(1 row)
```

常用的 `pg_trgm` 操作符：

| 操作符 | 含义 | 索引支持 |
|---|---|---|
| `%` | 相似度是否超过 `pg_trgm.similarity_threshold` | GIN/GiST `trgm_ops` |
| `<%` / `%>` | 词相似（`word_similarity`）匹配，二者互为交换操作符 | GIN/GiST 支持相似度搜索 |
| `<<%` / `%>>` | 严格词相似（`strict_word_similarity`）匹配 | GIN/GiST 支持相似度搜索 |
| `<->` | 两个字符串的 trigram 距离（`1 - similarity`） | GiST 高效；GIN 不用于距离排序 |
| `<<->` / `<->>` | 词相似距离（`1 - word_similarity`），二者互为交换操作符 | GiST |
| `<<<->` / `<->>>` | 严格词相似距离（`1 - strict_word_similarity`） | GiST |

在商品表上按相似度排序：

```sql
SELECT product_id, name,
       round(similarity(name, 'Postgres')::numeric, 3) AS sim
FROM shop.fts_products
WHERE name % 'Postgres'
ORDER BY sim DESC, product_id;
```

```text
 product_id |          name           |  sim  
------------+-------------------------+-------
          5 | Postgres Pro 入门       | 0.600
          1 | PostgreSQL 实战教程     | 0.471
          2 | PostgreSQL 性能优化     | 0.471
         12 | PostgreSQL 源码阅读     | 0.471
         13 | PostgreSQL 扩展开发     | 0.471
         14 | PostgreSQL 安全加固     | 0.471
         15 | PostgreSQL 备份恢复     | 0.471
          4 | PostgreSQL 高可用方案   | 0.444
          3 | PostgreSQL 从入门到精通 | 0.421
(9 rows)
```

`ILIKE` 子串查询和 `%` 相似度查询的语义不同：前者要求包含子串，后者按 trigram 相似度判断。对于“用户输入一部分商品名”的场景，可以把两者组合起来，例如 `WHERE name ILIKE '%' || $1 || '%' OR name % $1`，并按 `similarity` 排序。

在 20,000 行的文章标题上创建 trigram GIN 索引：

```sql
CREATE INDEX fts_big_articles_title_trgm
    ON shop.fts_big_articles USING gin (title gin_trgm_ops);

ANALYZE shop.fts_big_articles;

EXPLAIN (COSTS OFF)
SELECT article_id, title
FROM shop.fts_big_articles
WHERE title ILIKE '%rareterm%'
ORDER BY article_id
LIMIT 5;
```

```text
                             QUERY PLAN                             
--------------------------------------------------------------------
 Limit
   ->  Sort
         Sort Key: article_id
         ->  Bitmap Heap Scan on fts_big_articles
               Recheck Cond: (title ~~* '%rareterm%'::text)
               ->  Bitmap Index Scan on fts_big_articles_title_trgm
                     Index Cond: (title ~~* '%rareterm%'::text)
(7 rows)
```

小表 `shop.fts_products` 同样可以创建 trigram 索引；20 行数据时规划器仍可能选择顺序扫描，但数据量增大后索引就会发挥作用：

```sql
CREATE INDEX fts_products_name_trgm
    ON shop.fts_products USING gin (name gin_trgm_ops);
```

`LIKE`、`ILIKE`、`~`、`~*` 都可以使用 trigram 索引；`pg_trgm` 的 GIN 操作类为 `gin_trgm_ops`，GiST 操作类为 `gist_trgm_ops`。对于小表（例如 20 行的 `shop.fts_products`），规划器通常仍会选择顺序扫描，这是正常的。

### 16.5.3 `unaccent`：忽略重音符号

`unaccent` 扩展可以把带重音符号的字符转换成基本字符，例如 `Hôtel` → `Hotel`。它常用于法语、西班牙语等拉丁字母语言的搜索，也可以和 `to_tsvector` 组合：

```sql
CREATE EXTENSION IF NOT EXISTS unaccent;

SELECT unaccent('Hôtel') AS plain,
       to_tsvector('english', unaccent('Hôtel PostgreSQL')) AS tsv;
```

```text
 plain |              tsv              
-------+-------------------------------
 Hotel | 'hotel':1 'postgresql':2
(1 row)
```

`unaccent()` 的易变性（volatility）是 `STABLE`，因为它的结果可能依赖字典配置。因此，不能直接在生成列或表达式索引中使用它；如果确实需要索引，可以创建一个 `IMMUTABLE` 包装函数，但要固定字典并注意 schema 和 `search_path`：

```sql
CREATE OR REPLACE FUNCTION shop.immutable_unaccent(text)
RETURNS text
LANGUAGE sql
IMMUTABLE
PARALLEL SAFE
STRICT
AS $$
    SELECT unaccent($1)
$$;

SELECT shop.immutable_unaccent('Hôtel PostgreSQL') AS wrapped;

DROP FUNCTION shop.immutable_unaccent(text);
```

```text
     wrapped      
------------------
 Hotel PostgreSQL
(1 row)
```

> **注意**
>
> `CREATE EXTENSION IF NOT EXISTS unaccent` 会把扩展安装在当前 `search_path` 的第一个 schema 中。上面的包装函数使用了未限定的 `unaccent($1)`；如果扩展安装在 `shop` schema，调用时应确保 `search_path` 包含 `shop`，或者把函数写成 `shop.unaccent($1)`。生产环境中还应固定字典和 `search_path`，否则“不可变”假设可能被破坏。

### 16.5.4 中文商品搜索实战

对于中文商品名，可以用 `pg_trgm` 做近似匹配，也可以把 `simple` 配置与前缀查询组合，或者用应用层分词后的结果维护 `tsvector`。下面的查询同时展示前缀匹配和模糊匹配：

```sql
SELECT product_id, name
FROM shop.fts_products
WHERE to_tsvector('simple', name) @@ to_tsquery('simple', '实战:*')
ORDER BY product_id;
```

```text
 product_id |         name         
------------+----------------------
          1 | PostgreSQL 实战教程
          9 | Redis 实战
         17 | MySQL 实战
         18 | MongoDB 实战
         19 | Elasticsearch 实战
(5 rows)
```

```sql
SELECT product_id, name,
       round(similarity(name, 'Postgres')::numeric, 3) AS sim
FROM shop.fts_products
WHERE name % 'Postgres'
ORDER BY sim DESC, product_id
LIMIT 5;
```

```text
 product_id |         name          |  sim  
------------+-----------------------+-------
          5 | Postgres Pro 入门     | 0.600
          1 | PostgreSQL 实战教程   | 0.471
          2 | PostgreSQL 性能优化   | 0.471
         12 | PostgreSQL 源码阅读   | 0.471
         13 | PostgreSQL 扩展开发   | 0.471
(5 rows)
```

如果应用需要“输入中文片段就能匹配”，`pg_trgm` 通常比没有分词的 `simple` 配置更实用；如果应用需要按词相关性排序、停用词处理和高亮，最好引入中文分词扩展或外部搜索引擎。

---

## 16.6 实战：搜索、维护与安全

### 16.6.1 把全文检索放进真实查询

真实的搜索接口通常还会带有过滤条件、分页和排序稳定性要求。下面是一个带分类过滤和稳定排序的查询：

```sql
SELECT article_id, title,
       round(ts_rank(tsv, query)::numeric, 4) AS rank,
       ts_headline('english', body, query,
                   'StartSel=<mark>, StopSel=</mark>, MaxWords=20, MinWords=8, MaxFragments=1') AS snippet
FROM shop.fts_articles,
     websearch_to_tsquery('english', 'postgresql search') AS query
WHERE tsv @@ query
  AND category = 'tech'
ORDER BY rank DESC, article_id
LIMIT 3;
```

```text
 article_id |                       title                       |  rank  |                                                                           snippet                                                                           
------------+---------------------------------------------------+--------+-------------------------------------------------------------------------------------------------------------------------------------------------------------
          1 | PostgreSQL Full Text Search: Indexing and Ranking | 0.9854 | <mark>PostgreSQL</mark> full text <mark>search</mark> lets you index documents and answer queries with ranking. A tsvector stores normalized lexemes, while
          9 | PostgreSQL Performance Checklist                  | 0.0013 | Check slow query logs, index usage, table bloat
          2 | Understanding PostgreSQL Indexes                  | 0.0005 | B-tree, hash, GiST, GIN, and BRIN indexes
(3 rows)
```

应用层建议把“查询 ID/排名”和“生成摘要”分成两步：

1. 先按过滤条件、相关性和分页查出当前页的文章 ID 和标题；
2. 只对当前页的少量文章调用 `ts_headline` 生成摘要。

这样既能让分页查询更轻量，也能避免对成千上万条结果做昂贵的高亮处理。

### 16.6.2 维护与质量检查

更新触发器维护的 `shop.fts_docs` 并确认词位重新计算：

```sql
UPDATE shop.fts_docs
SET body = 'The trigger recalculates the vector when the body changes, including new terms such as ranking.'
WHERE doc_id = 2
RETURNING doc_id, tsv;
```

```text
 doc_id |                                                                                             tsv                                                                                             
--------+-----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------
      2 | 'bodi':10 'chang':11 'document':2A 'includ':12 'new':13 'rank':17 'recalcul':5 'second':1A 'term':14 'trigger':4 'vector':7
(1 row)

UPDATE 1
```

更新生成列并观察 A 权重词位（事务内执行，最后回滚）：

```sql
BEGIN;
UPDATE shop.fts_articles
SET title = 'PostgreSQL Full Text Search: Indexing and Ranking, Query Tuning'
WHERE article_id = 1
RETURNING article_id, ts_filter(tsv, '{a}');
ROLLBACK;
```

```text
BEGIN
 article_id |                                         ts_filter                                         
------------+-------------------------------------------------------------------------------------------
          1 | 'full':2A 'index':5A 'postgresql':1A 'queri':8A 'rank':7A 'search':4A 'text':3A 'tune':9A
(1 row)

UPDATE 1
ROLLBACK
```

检查索引大小并执行在线重建：

```sql
SELECT relname,
       indexrelname,
       pg_size_pretty(pg_relation_size(indexrelid)) AS size
FROM pg_stat_user_indexes
WHERE relname IN ('fts_articles', 'fts_big_articles', 'fts_products')
  AND indexrelname NOT LIKE '%_pkey'
ORDER BY pg_relation_size(indexrelid) DESC, indexrelname;

REINDEX INDEX CONCURRENTLY shop.fts_big_articles_tsv_gin;
```

```text
        relname        |          indexrelname          |   size   
-----------------------+--------------------------------+----------
 fts_big_articles      | fts_big_articles_expr_gin      | 1584 kB
 fts_big_articles      | fts_big_articles_tsv_gin       | 1584 kB
 fts_big_articles      | fts_big_articles_title_trgm    | 1120 kB
 fts_products          | fts_products_name_trgm         | 16 kB
 fts_articles          | fts_articles_tsv_gist          | 8192 bytes
(5 rows)

REINDEX
```

`ts_stat` 可以统计词位在不同文档中的出现情况，用来发现高频词、异常词和索引质量：

```sql
SELECT word, ndoc, nentry
FROM ts_stat('SELECT tsv FROM shop.fts_articles')
ORDER BY ndoc DESC, word
LIMIT 8;
```

```text
    word    | ndoc | nentry 
------------+------+--------
 queri      |    8 |     15
 index      |    6 |     15
 search     |    6 |     15
 document   |    5 |      7
 postgresql |    5 |      7
 gin        |    4 |      4
 use        |    4 |      4
 column     |    3 |      4
(8 rows)
```

`ts_debug` 可以检查某个文本会被如何解析、归一化以及使用了哪个字典：

```sql
SELECT token, alias, dictionaries, lexemes
FROM ts_debug('english', 'The fat rats are fat cats')
WHERE alias <> 'blank'
ORDER BY token;
```

```text
 token | alias | dictionaries  | lexemes 
-------+-------+---------------+---------
 are   | asciiword | {english_stem} | {}
 cats  | asciiword | {english_stem} | {cat}
 fat   | asciiword | {english_stem} | {fat}
 fat   | asciiword | {english_stem} | {fat}
 rats  | asciiword | {english_stem} | {rat}
 The   | asciiword | {english_stem} | {}
```

### 16.6.3 安全与最佳实践

全文检索直接处理用户输入和文档内容，需要同时考虑查询安全、输出安全和性能安全。

**1. 不要把用户输入直接拼进 `to_tsquery`**

`to_tsquery` 使用严格的查询语法，用户输入 `postgresql &` 会直接报错：

```text
ERROR:  no operand in tsquery: "postgresql &"
```

应用层应优先使用：

- `websearch_to_tsquery`：接受类似搜索引擎的输入（引号短语、`OR`、`-` 排除），不会因为普通语法错误而报错；
- `plainto_tsquery`：把普通文本转成 AND 查询，忽略操作符；
- `phraseto_tsquery`：把文本转成短语查询。

如果确实要使用 `to_tsquery`，必须对输入做严格解析和转义，或者使用参数化查询和错误处理，不能直接把原始字符串拼进 SQL。

**2. `ts_headline` 输出必须转义**

`ts_headline` 只给匹配词加标记，不会对文档中的 HTML 做转义。如果文档来自用户输入，直接把结果作为 HTML 返回会导致 XSS。正确做法是：

- 在应用层对 `ts_headline` 的结果做 HTML 转义；
- 或者使用纯文本片段，不渲染用户提供的 HTML；
- 设置合理的 `MaxWords`、`MaxFragments` 和超时，避免超大文档消耗过多 CPU。

**3. 先过滤，再排序，再高亮**

全文检索的昂贵操作是排序、高亮和回表。查询应尽量利用结构化条件缩小候选集，并只对当前页生成摘要。对于超大规模数据，考虑外部搜索引擎、预计算热门查询或异步搜索服务。

**4. 显式指定文本搜索配置**

索引、查询、生成列和触发器必须使用相同的配置。`default_text_search_config` 改变后，未显式指定配置的查询可能无法使用旧索引。生产 SQL 中建议总是写出配置名，例如 `to_tsvector('english', ...)`、`websearch_to_tsquery('english', ...)`。

**5. 监控索引和写入成本**

GIN 索引会放大写入成本，尤其在高频更新大文本列时。监控索引大小、查询延迟、GIN pending list 和磁盘 I/O；批量导入后执行 `ANALYZE`，定期 `VACUUM`，必要时在线重建索引。

### 16.6.4 限制与替代方案

| 限制 | 说明 | 可能的替代方案 |
|---|---|---|
| 中文分词 | 内置解析器不切分连续中文 | `zhparser`、`pg_jieba`、应用层分词、外部搜索引擎 |
| 拼写容错 | 全文检索按词位精确匹配，不能自动纠正拼写 | `pg_trgm`、外部搜索引擎的 fuzzy search |
| 相关性模型 | `ts_rank` 基于词频/权重/位置，不统计语料库 IDF | 外部搜索引擎、自定义排序或离线模型 |
| 复杂查询 | 不支持通配符、模糊短语、分面统计等全部搜索特性 | 组合 SQL、`pg_trgm`、外部搜索引擎 |
| 超大文档 | 单个词位和位置数量有限制 | 分块存储、摘要字段、外部搜索引擎 |
| 写入吞吐 | GIN 索引更新成本较高 | 批量写入、异步索引、GiST（小数据量） |

---

## 16.7 小结

本章从 `tsvector`、`tsquery` 和 `@@` 出发，覆盖了 PostgreSQL 内置全文检索的主要能力：

- `tsvector` 保存归一化后的词位、位置和权重；`tsquery` 描述查询词和逻辑/短语关系；
- `to_tsvector`、`to_tsquery`、`plainto_tsquery`、`phraseto_tsquery`、`websearch_to_tsquery` 负责构造文本搜索值；
- 文本搜索配置由解析器、字典和映射组成，`english` 配置会做词干化和停用词处理；
- `ts_rank`、`ts_rank_cd` 提供相关性排序，权重和 normalization 会影响分数；
- `ts_headline` 生成高亮摘要，但必须注意 HTML 转义和性能；
- GIN 是首选全文索引，GiST 适合特定写入场景；生成列、表达式索引和触发器各有适用场景；
- `pg_trgm` 提供子串和模糊匹配，`unaccent` 处理重音符号，中文场景通常需要分词扩展或外部搜索引擎；
- 维护全文检索需要关注 `ANALYZE`、`VACUUM`、GIN pending list、索引大小和在线重建。

---

## 16.8 练习

### 练习 1：不同查询构造函数的差异

分别用 `plainto_tsquery`、`phraseto_tsquery` 和 `websearch_to_tsquery` 处理输入 `postgresql search`，比较生成的 `tsquery`。

参考答案：

```sql
SELECT plainto_tsquery('english', 'postgresql search') AS plain,
       phraseto_tsquery('english', 'postgresql search') AS phrase,
       websearch_to_tsquery('english', 'postgresql search') AS web;
```

```text
          plain          |          phrase           |           web           
-------------------------+---------------------------+-------------------------
 'postgresql' & 'search' | 'postgresql' <-> 'search' | 'postgresql' & 'search'
```

三种构造函数都把输入转成了安全的查询；`plainto` 和 `websearch` 生成 AND 查询，`phraseto` 生成短语查询。实际词位取决于配置：这里 `postgresql` 保持为 `'postgresql'`，而 `postgres` 在 `english` 配置下会被词干化为 `'postgr'`。

### 练习 2：只按标题权重排序

查询 `shop.fts_articles` 中标题（A 权重）包含 `postgresql` 的文章，只使用标题权重计算排名，按排名降序返回（最多 5 篇）。

参考答案：

```sql
SELECT article_id, title,
       round(ts_rank('{0.1,0.2,0.4,1.0}'::real[],
                     ts_filter(tsv, '{a}'),
                     to_tsquery('english', 'postgresql'))::numeric, 4) AS title_rank
FROM shop.fts_articles
WHERE ts_filter(tsv, '{a}') @@ to_tsquery('english', 'postgresql')
ORDER BY title_rank DESC, article_id
LIMIT 5;
```

```text
 article_id |                       title                       | title_rank 
------------+---------------------------------------------------+------------
          1 | PostgreSQL Full Text Search: Indexing and Ranking |     0.6079
          2 | Understanding PostgreSQL Indexes                  |     0.6079
          3 | MVCC and Transaction Isolation in PostgreSQL      |     0.6079
          9 | PostgreSQL Performance Checklist                  |     0.6079
(4 rows)
```

`ts_filter(tsv, '{a}')` 只保留 A 权重词位。演示数据中只有 4 篇文章的标题包含 `postgresql`，它们的标题都只出现一次该词，因此排名相同；再按 `article_id` 排序保证结果稳定。

### 练习 3：标题和正文分开加权

把 `shop.fts_articles` 的标题权重设为 A、正文权重设为 B，构造一个查询 `postgresql & search`，按自定义权重数组 `'{0.05,0.1,0.2,1.0}'` 排序，返回前 3 篇。

参考答案：

```sql
SELECT article_id, title,
       round(ts_rank('{0.05,0.1,0.2,1.0}'::real[],
                     setweight(to_tsvector('english', coalesce(title, '')), 'A') ||
                     setweight(to_tsvector('english', coalesce(body, '')), 'B'),
                     websearch_to_tsquery('english', 'postgresql search'))::numeric, 4) AS custom_rank
FROM shop.fts_articles
WHERE tsv @@ websearch_to_tsquery('english', 'postgresql search')
ORDER BY custom_rank DESC, article_id
LIMIT 3;
```

```text
 article_id |                       title                       | custom_rank 
------------+---------------------------------------------------+-------------
          1 | PostgreSQL Full Text Search: Indexing and Ranking |      0.9900
          9 | PostgreSQL Performance Checklist                  |      0.0018
          2 | Understanding PostgreSQL Indexes                  |      0.0007
(3 rows)
```

### 练习 4：为 `ts_rank_cd` 关闭归一化

用 `ts_rank_cd` 和 normalization 0 计算文章 1、9 对 `postgresql search` 的排名，并与 normalization 32 对比。

参考答案：

```sql
SELECT article_id,
       round(ts_rank_cd(tsv, websearch_to_tsquery('english', 'postgresql search'), 0)::numeric, 4) AS no_norm,
       round(ts_rank_cd(tsv, websearch_to_tsquery('english', 'postgresql search'), 32)::numeric, 4) AS norm32
FROM shop.fts_articles
WHERE article_id IN (1, 9)
ORDER BY article_id;
```

```text
 article_id | no_norm | norm32 
------------+---------+--------
          1 |  0.4121 | 0.2918
          9 |  0.0076 | 0.0075
(2 rows)
```

### 练习 5：用 `ts_rewrite` 扩展同义词

用 `shop.fts_aliases` 把查询 `postgres & fts` 扩展为同义词查询，并查看改写后的 `tsquery`。

参考答案：

```sql
SELECT ts_rewrite(
           to_tsquery('english', 'postgres & fts'),
           'SELECT target, substitute FROM shop.fts_aliases'
       ) AS rewritten;
```

```text
                            rewritten                            
-----------------------------------------------------------------
 ( 'fulltext' | 'search' ) & ( 'postgr' | 'postgresql' )
(1 row)
```

### 练习 6：删除 `tsvector` 中的停用词和指定词位

从 `'fat:2,4 cat:3 rat:5A'::tsvector` 中删除 `rat`，再删除停用词 `cat`，分别返回结果。

参考答案：

```sql
SELECT ts_delete('fat:2,4 cat:3 rat:5A'::tsvector, 'rat') AS without_rat,
       ts_delete('fat:2,4 cat:3 rat:5A'::tsvector,
                 tsvector_to_array(to_tsvector('english', 'cat'))) AS without_cat;
```

```text
    without_rat    |    without_cat     
-------------------+--------------------
 'cat':3 'fat':2,4 | 'fat':2,4 'rat':5A
(1 row)
```

### 练习 7：用 `pg_trgm` 做模糊商品搜索

查询 `shop.fts_products` 中名称与 `Postgres` 相似度最高的 5 个商品，返回商品 ID、名称和保留 3 位小数的相似度。

参考答案：

```sql
SELECT product_id, name,
       round(similarity(name, 'Postgres')::numeric, 3) AS sim
FROM shop.fts_products
WHERE name % 'Postgres'
ORDER BY sim DESC, product_id
LIMIT 5;
```

```text
 product_id |         name          |  sim  
------------+-----------------------+-------
          5 | Postgres Pro 入门     | 0.600
          1 | PostgreSQL 实战教程   | 0.471
          2 | PostgreSQL 性能优化   | 0.471
         12 | PostgreSQL 源码阅读   | 0.471
         13 | PostgreSQL 扩展开发   | 0.471
(5 rows)
```

### 练习 8：检查触发器维护的文档

查询 `shop.fts_docs` 中标题包含 `trigger` 的文档，并返回 `ts_rank` 排名。

参考答案：

```sql
SELECT doc_id, title,
       round(ts_rank(tsv, websearch_to_tsquery('english', 'trigger'))::numeric, 4) AS rank
FROM shop.fts_docs
WHERE tsv @@ websearch_to_tsquery('english', 'trigger')
ORDER BY rank DESC, doc_id;
```

```text
 doc_id |             title             |  rank  
--------+-------------------------------+--------
      1 | Trigger-based search document | 0.6231
      2 | Second document               | 0.0608
(2 rows)
```

---

## 16.9 清理

删除本章创建的演示表和对象。索引会随表一起删除；`unaccent` 扩展如果是本章安装且没有其他用途，可以按需删除：

```sql
DROP TABLE IF EXISTS
    shop.fts_articles,
    shop.fts_docs,
    shop.fts_products,
    shop.fts_aliases,
    shop.fts_big_articles
CASCADE;

DROP FUNCTION IF EXISTS shop.fts_docs_trigger() CASCADE;
DROP FUNCTION IF EXISTS shop.immutable_unaccent(text);
```

```text
DROP TABLE
DROP FUNCTION
DROP FUNCTION
```

如果确认 `unaccent` 扩展只在本章使用，可以执行 `DROP EXTENSION IF EXISTS unaccent;`。注意：这会影响其他使用 `unaccent` 的对象，生产环境不要随意删除扩展。
