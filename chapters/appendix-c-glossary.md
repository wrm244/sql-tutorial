# 附录 C：术语与版本变更

本附录收录教程中反复出现的中英文术语，以及 PostgreSQL 主要版本的特性时间线。时间线只列与本书主题相关的代表性变化；完整清单以 PostgreSQL 官方 release notes 为准。标注“实验确认”的条目表示在本地环境实际验证过行为。

## C.1 核心术语

| 中文 | 英文 | 说明 |
|---|---|---|
| 关系数据库 | Relational Database | 以表、行、列和约束组织数据；PostgreSQL 是对象-关系数据库 |
| 模式 | Schema | 数据库内的命名空间；本书示例使用 `shop`、`audit`、`archive` |
| 表 | Table | 关系数据的基本存储单位，由列定义和行组成 |
| 主键 | Primary Key | 唯一标识行的约束，自动创建唯一索引并隐含 `NOT NULL` |
| 外键 | Foreign Key | 引用另一张表主键/唯一键的约束，控制引用完整性 |
| 约束 | Constraint | `NOT NULL`、`CHECK`、`UNIQUE`、`PRIMARY KEY`、`FOREIGN KEY`、`EXCLUDE` 等 |
| 索引 | Index | 加速查询的辅助结构；常见有 B-tree、Hash、GIN、GiST、SP-GiST、BRIN |
| 执行计划 | Query Plan | 优化器选择的访问路径、连接方式、排序/聚合方式；用 `EXPLAIN` 查看 |
| 统计信息 | Statistics | 优化器估算行数/选择率所需的数据；由 `ANALYZE` 更新 |
| 代价 | Cost | 优化器对执行路径的估算代价，不是毫秒；实际耗时用 `EXPLAIN ANALYZE` |
| 事务 | Transaction | 一组原子性 SQL 操作，以 `BEGIN` / `COMMIT` / `ROLLBACK` 控制 |
| MVCC | Multiversion Concurrency Control | 多版本并发控制；读写不互相阻塞，旧行版本由 VACUUM 回收 |
| 快照 | Snapshot | 事务看到的数据版本；隔离级别决定快照获取时机 |
| WAL | Write-Ahead Log | 预写日志；所有数据修改先写 WAL，用于崩溃恢复和复制 |
| LSN | Log Sequence Number | WAL 位置标识，如 `0/44AECB60` |
| 检查点 | Checkpoint | 把脏页刷盘并截断恢复起点；影响恢复时间与 I/O |
| VACUUM | Vacuum | 回收死元组、更新可见性映射、防止事务 ID 回卷 |
| ANALYZE | Analyze | 收集表和索引统计信息，供优化器估算 |
| 表膨胀 | Table Bloat | 死元组或空闲空间累积导致表占用过大 |
| TOAST | The Oversized-Attribute Storage Technique | 大字段压缩/行外存储机制；`pg_stat_toast` 等视图可观察 |
| 连接池 | Connection Pool | 复用数据库连接、控制并发；如 PgBouncer、应用侧池 |
| 事务模式连接池 | Transaction Pooling | 连接只在事务期间绑定客户端；不能依赖会话状态 |
| 游标 | Cursor | 逐行取结果集的机制；PL/pgSQL 与 SQL 均支持 |
| CTE | Common Table Expression | `WITH` 子查询；可递归、可物化/内联 |
| 窗口函数 | Window Function | 在行集分区上计算排名、偏移、累计等，不折叠行 |
| 聚合函数 | Aggregate Function | 把多行折叠为一行，如 `sum`、`count`、`jsonb_agg` |
| 分区表 | Partitioned Table | 按 RANGE/LIST/HASH 拆分存储，支持裁剪和分区维护 |
| 分区裁剪 | Partition Pruning | 优化器根据分区键条件跳过无关分区 |
| 全文检索 | Full-Text Search | 基于 `tsvector`/`tsquery` 的词法检索、排名与高亮 |
| JSONB | Binary JSON | PostgreSQL 的二进制 JSON 存储格式，支持索引与路径查询 |
| SQL/JSON | SQL/JSON Standard | SQL 标准 JSON 构造/查询语法，如 `jsonb_path_query`、`JSON_TABLE` |
| 行级安全 | Row-Level Security, RLS | 按策略过滤行；`ENABLE` / `FORCE ROW LEVEL SECURITY` |
| 安全定义者 | SECURITY DEFINER | 函数以所有者权限执行；需固定 `search_path` 并限制执行权限 |
| 默认权限 | Default Privileges | `ALTER DEFAULT PRIVILEGES` 设定未来对象的默认 ACL |
| 角色 | Role | 数据库用户/组的统一抽象；`LOGIN` 属性决定能否连接 |
| 扩展 | Extension | 打包安装的数据库功能，如 `pg_trgm`、`pg_stat_statements` |
| 外部数据包装器 | Foreign Data Wrapper, FDW | 访问外部数据源的接口；`postgres_fdw` 访问远程 PG |
| 向量检索 | Vector Search | 用 `pgvector` 等扩展存储 embedding 并建立 ANN 索引 |
| GUC | Grand Unified Configuration | PostgreSQL 配置参数，如 `work_mem`、`statement_timeout` |
| 逻辑复制 | Logical Replication | 基于发布/订阅复制数据变更；可复制表、序列等 |
| 物理复制 | Physical Replication | 基于 WAL 流复制整个实例，用于高可用/只读副本 |
| PITR | Point-in-Time Recovery | 利用基础备份 + WAL 归档恢复到指定时间点 |
| 基础备份 | Base Backup | `pg_basebackup` 生成的数据目录副本 |
| 逻辑备份 | Logical Dump | `pg_dump` / `pg_dumpall` 生成的 SQL 或归档 |
| SQLSTATE | SQL State Code | 5 字符错误码，如 `23505`、`40001`、`57014` |
| 子事务 | Subtransaction | `SAVEPOINT` 或 PL/pgSQL 异常块形成的嵌套事务层 |
| 死锁 | Deadlock | 两个/多个事务循环等待；PG 检测后中止其中一个（`40P01`） |
| 序列化失败 | Serialization Failure | SSI/SSR 冲突时报 `40001`，应用可重试 |
| 幂等 | Idempotency | 重复执行同一请求产生相同最终结果；常用唯一键 + 事务实现 |
| 乐观锁 | Optimistic Locking | 用版本号/条件更新检测并发修改，冲突时影响 0 行 |
| 悲观锁 | Pessimistic Locking | 用 `SELECT ... FOR UPDATE` 等提前锁定行 |
| 执行计划提示 | Plan Advice | PG 19 `pg_plan_advice` 扩展：约束优化器可选计划 |
| 自动清理评分 | Autovacuum Score | PG 19 `pg_stat_autovacuum_scores` 提供的清理紧迫度指标 |

## C.2 版本时间线（与本书相关）

> 下列版本特性仅作学习索引；具体语法和行为请以对应版本文档为准。生产升级前应阅读目标版本 release notes 并做兼容性测试。

| 版本 | 时间（约） | 代表性变化 |
|---|---|---|
| PostgreSQL 12 | 2019 | 分区表性能与裁剪改进；`REINDEX CONCURRENTLY`；`STORED` 生成列；CTE `MATERIALIZED` 控制；`pg_stat_progress_create_index` |
| PostgreSQL 13 | 2020 | B-tree 去重与增量排序；并行 VACUUM；`FETCH FIRST ... WITH TIES`；`pg_stat_progress_basebackup` |
| PostgreSQL 14 | 2021 | `SEARCH`/`CYCLE` 递归 CTE 语法；`multirange` 类型；`REINDEX CONCURRENTLY` 支持分区/索引；`pg_stat_progress_vacuum` 增强 |
| PostgreSQL 15 | 2022 | `MERGE` 语句；`NULLS NOT DISTINCT`；`security_invoker` 视图；`pg_stat_subscription` 改进；ICU 支持增强 |
| PostgreSQL 16 | 2023 | 逻辑复制从备库发布；`pg_stat_io`；`ANY_VALUE`；并行 FULL JOIN；COPY 改进；`pg_hba_file_rules` 等监控视图增强 |
| PostgreSQL 17 | 2024 | `JSON_TABLE`；`COPY ... ON_ERROR`；`transaction_timeout`；增量备份（`pg_basebackup --incremental`）与 WAL 摘要（`summarize_wal`）；`pg_stat_checkpointer` 等视图 |
| PostgreSQL 18 | 2025 | 虚拟生成列（默认 `VIRTUAL`）；B-tree skip scan；异步 I/O 基础设施；`RETURNING OLD/NEW`（DML）；**注意**：本书在 PG 18 上验证了虚拟生成列、skip scan 与 `RETURNING OLD/NEW`，其他条目的具体行为以官方文档为准 |
| PostgreSQL 19 | 2026（以官方发布为准） | `REPACK` / `REPACK CONCURRENTLY`；`WAIT FOR LSN`；`INSERT ... ON CONFLICT DO SELECT`；`COPY ... TO (FORMAT JSON)` 与 `COPY FROM ... SET_NULL`；窗口函数 `IGNORE NULLS`；逻辑复制序列（`FOR ALL SEQUENCES`）；`pg_stat_lock`、`pg_stat_recovery`、`pg_stat_autovacuum_scores`、`pg_stat_progress_repack`；`pg_plan_advice` / `pg_stash_advice` 扩展；`NOT IN` 反连接、聚合下推等优化器改进；`standard_conforming_strings` 强制开启、RADIUS 认证移除、`max_locks_per_transaction` 默认 128、JIT 默认关闭等不兼容变化 |

## C.3 PG 19 重点特性与本书对应章节

| 特性 | 说明 | 本书位置 |
|---|---|---|
| `REPACK` | 整理表/索引并可选更新统计；`CONCURRENTLY` 要求表有主键/identity 索引且不能用于分区表等 | 第 17、20、23 章 |
| `WAIT FOR LSN` | 等待主库刷盘或备库回放到指定 LSN，可用于一致性检查 | 第 23 章 |
| `ON CONFLICT DO SELECT` | 冲突时查询已有行，可配合 `RETURNING`、`FOR UPDATE` | 第 10、23 章 |
| `COPY ... (FORMAT JSON)` | COPY 输出 JSON 数组/对象；支持 `FORCE_ARRAY` | 第 10、23 章 |
| 窗口 `IGNORE NULLS` | `first_value`、`last_value`、`lag`、`lead`、`nth_value` 等忽略 NULL | 第 9、23 章 |
| 逻辑复制序列 | 发布序列当前值；`CREATE PUBLICATION ... FOR ALL SEQUENCES` | 第 23 章 |
| `pg_stat_lock` | 记录等待时间超过 `deadlock_timeout` 且成功获得的锁等待统计 | 第 20、23 章 |
| `pg_stat_autovacuum_scores` | 表级自动清理紧迫度分数与 `do_vacuum` / `do_analyze` | 第 20、23、24 章 |
| `pg_stat_recovery` | 备库恢复进度/暂停状态等监控信息 | 第 23 章 |
| `pg_stat_progress_repack` | `REPACK` 进度监控 | 第 17、23 章 |
| `pg_plan_advice` | 通过 `EXPLAIN (PLAN_ADVICE)` 生成计划约束，`pg_plan_advice.advice` 应用；`pg_stash_advice` 保存建议 | 第 23 章 |
| 虚拟列扩展统计 | 对虚拟生成列使用扩展统计；`pg_restore_extended_stats()` / `pg_clear_extended_stats()` | 第 13、23 章 |
| 逻辑复制自动升级 | `effective_wal_level` 自动提升到 `logical`，不再要求重启实例 | 第 23 章 |
| `COPY FROM` 系统列限制、`COPY ... SET_NULL` | 数据导入容错增强；系统列禁止在 `COPY FROM WHERE` 使用 | 第 23 章 |
| `standard_conforming_strings` 强制开启 | 反斜杠不再作为字符串转义；旧代码需检查 | 第 23 章 |
| 其他默认值变化 | `max_locks_per_transaction` 128、`log_lock_waits` on、`default_toast_compression` lz4、JIT 默认 off、`password_expiration_warning_threshold` 等 | 第 23 章 |

## C.4 阅读版本说明的方法

- **特性从哪个版本开始**：以官方文档对应语法的 “Availability” 或 release notes 为准；本书对新增特性会写“自 PG X.Y 起支持”。
- **PG 19 专属语法**：在 PG 18 或更早执行可能直接报语法错误，先确认服务器版本（`SELECT version();` 或 `SHOW server_version;`）。
- **行为变化而非语法变化**：如默认参数、优化器行为、统计视图列变化，可能不报错但结果不同；升级前阅读 release notes 的不兼容章节（“Incompatibilities” / “Changed Behavior”）。
- **实验确认**：本书对 PG 18/19 的部分行为（虚拟列、skip scan、PG 19 新语法、视图列等）做了实际测试；不同小版本或配置可能导致计划/统计差异，关键结论应以你的环境验证为准。

## C.5 常见误区速查

| 误区 | 正确理解 |
|---|---|
| `COUNT(*)` 一定走索引 | 取决于计划、统计和可见性映射；全表统计可能顺序扫描 |
| 索引越多查询越快 | 索引增加写入、VACUUM、缓存和规划成本 |
| `EXPLAIN` 的 cost 就是毫秒 | cost 是相对估算单位；实际耗时看 `EXPLAIN ANALYZE` |
| 序列连续就是没丢单 | 序列不参与事务回滚，失败/回滚也会跳号 |
| `LIMIT` 总能避免排序 | 有 `ORDER BY` 且无可用索引时仍需排序（top-N 也是排序） |
| 事务隔离级别越高越好 | 隔离越高冲突/重试越多；大多数业务 `READ COMMITTED` 足够 |
| RLS 对表所有者一定生效 | 所有者默认绕过；需 `FORCE ROW LEVEL SECURITY` |
| 普通视图不会绕过 RLS | 视图默认以所有者权限执行；需 `security_invoker` 或权限设计 |
| 逻辑备份能替代 PITR | 逻辑备份是某一时刻快照；PITR 才能恢复到任意时间点 |
| 连接池事务模式能保留会话状态 | 事务模式下连接会复用，临时表/会话变量/预处理语句可能失效 |
| `VACUUM` 会立即释放磁盘给操作系统 | 通常只标记空闲空间供复用；整表收缩需要 `VACUUM FULL`/`REPACK` 等 |
| 虚拟生成列占用存储 | 虚拟生成列查询时计算，不占存储；存储生成列才占存储 |
