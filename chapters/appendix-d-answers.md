# 附录 D：练习答案选编

本附录给出各章练习中较有代表性问题的参考答案与解题思路，重点讲“为什么”，而不是只给最终 SQL。不同练习的具体数据可能因章节脚本中的示例值略有差异；涉及实际输出的题目请以你在自己环境运行的结果为准，并注意 `search_path`、时区和统计信息的影响。

## D.1 第 1–5 章：基础、模型、类型与函数

**问题：为什么 `WHERE note = NULL` 查不到任何行？**

`NULL` 表示“未知”，不是空字符串。SQL 中用三值逻辑判断，`note = NULL` 的结果是 `UNKNOWN`，不会通过 `WHERE`。应使用 `note IS NULL` 或 `note IS NOT NULL`。比较两个可能为空的列时可用 `IS DISTINCT FROM`。

**问题：`varchar(200)` 和 `text` 有什么区别？**

在 PostgreSQL 中二者底层存储方式基本相同，`varchar(n)` 只是额外限制了最大字符长度。没有长度限制需求时优先用 `text`，避免无谓的隐式长度约束和迁移麻烦；需要长度上限时再使用 `varchar(n)` 或 `CHECK (char_length(col) <= n)`。

**问题：为什么 `count(*)` 和 `count(col)` 结果不同？**

`count(*)` 统计行数；`count(col)` 只统计 `col IS NOT NULL` 的行。统计“订单数”通常用 `count(*)` 或 `count(order_id)`（主键非空）；统计“有某字段值的行数”才用 `count(col)`。

**问题：`numeric` 和 `double precision` 如何选？**

金额、单价、税额、余额等要求精确十进制运算的场景必须用 `numeric`（或带精度标度的 `numeric(10,2)`）；`double precision` 适合科学计算、统计估算等允许二进制浮点误差的场景，不适合金额。不要用浮点数做 `=` 比较金额。

**问题：`now()` 和 `current_timestamp` 的区别？**

二者在单个事务内都返回事务开始的时间（`statement_timestamp()` 才是语句开始时间）；`clock_timestamp()` 返回调用瞬间的实际时间。需要记录“这条语句执行时刻”用 `clock_timestamp()`，需要同一事务内时间一致用 `now()`。

## D.2 第 6–9 章：连接、聚合、子查询与窗口

**问题：`LEFT JOIN` 后把右表条件写在 `WHERE` 中，为什么变成内连接效果？**

例如：

```sql
SELECT c.full_name, o.order_no
FROM shop.customers c
LEFT JOIN shop.orders o ON o.customer_id = c.customer_id
WHERE o.status = '已完成';
```

对于没有订单的顾客，`o.status` 是 `NULL`，`WHERE o.status = '已完成'` 为 `UNKNOWN`，这些行被过滤掉，结果与内连接相同。应把右表过滤条件放到 `ON` 子句中：

```sql
LEFT JOIN shop.orders o
  ON o.customer_id = c.customer_id AND o.status = '已完成'
```

**问题：`HAVING` 和 `WHERE` 的区别？**

`WHERE` 在分组前过滤原始行；`HAVING` 在分组后过滤组。聚合条件（如 `count(*) > 3`）只能放 `HAVING`（或外层查询子查询）；能下推到 `WHERE` 的普通列条件应尽量早过滤。

**问题：`UNION` 和 `UNION ALL` 怎么选？**

`UNION` 会去重并排序/哈希，成本更高；`UNION ALL` 直接拼接。确定两边不会重复或业务允许重复时用 `UNION ALL`；需要去重时才用 `UNION`。

**问题：相关子查询、`EXISTS`、`JOIN` 的性能如何取舍？**

三者通常会被优化器改写成相近的连接/半连接计划，具体优劣看统计信息和计划。一般原则：判断“是否存在”用 `EXISTS`（注意 `NOT EXISTS` 对 NULL 更安全）；需要右表列时用 `JOIN`；相关标量子查询必须保证最多返回一行，否则运行时报错。

**问题：`row_number()`、`rank()`、`dense_rank()` 的区别？**

并列时：`row_number()` 仍给出唯一连续序号；`rank()` 并列同名次并跳号（1,1,3）；`dense_rank()` 并列同名次但不跳号（1,1,2）。`DISTINCT ON` 适合“每组取第一行”，但必须配合对应的 `ORDER BY`。

**问题：窗口函数为什么不能直接放在 `WHERE` 中？**

窗口计算发生在 `WHERE`/`GROUP BY`/`HAVING` 之后、`ORDER BY`/`LIMIT` 之前。要过滤窗口函数结果，需要包一层子查询或 CTE，在外层 `WHERE` 中过滤。

## D.3 第 10–12 章：DML、事务、约束与触发器

**问题：`INSERT ... ON CONFLICT DO NOTHING` 和 `DO UPDATE` 怎么选？**

只需要“不存在则插入，存在则忽略”用 `DO NOTHING`；需要用新值更新已有行，或需要 `RETURNING` 拿到冲突行的值，用 `DO UPDATE SET ...`。注意 `DO UPDATE` 的 `WHERE` 可以避免无意义更新；并发下唯一约束冲突仍可能发生，应用应准备重试。

**问题：`MERGE` 和 `INSERT ON CONFLICT` 的关系？**

`ON CONFLICT` 只处理唯一/排他约束冲突；`MERGE` 可以按任意 `ON` 条件匹配源表与目标表，执行 `UPDATE`/`DELETE`/`INSERT`，适合批量同步。`MERGE` 的并发行为需要仔细设计（可能的唯一冲突/序列化失败），并注意匹配条件应保证每个目标行最多匹配一次。

**问题：为什么事务里的 `SELECT` 看不到其他会话刚提交的数据？**

在 `REPEATABLE READ`/`SERIALIZABLE` 下事务使用事务级快照，整个事务看到同一数据视图；默认 `READ COMMITTED` 使用语句级快照，每条语句会取新快照。需要“读已提交”之外的一致性时考虑更高隔离级别，但要处理序列化失败重试。

**问题：`VACUUM`、`VACUUM FULL`、`REPACK` 的区别？**

`VACUUM` 回收死元组空间供复用，不阻塞普通读写（但有 I/O/锁影响），不把空间还给操作系统；`VACUUM FULL` 重写表并持有 `ACCESS EXCLUSIVE` 锁，能收缩磁盘但阻塞读写；PG 19 的 `REPACK` 是更可控的整理方式，普通模式也持强锁，`REPACK (CONCURRENTLY)` 要求表有主键/identity 索引且不能用于分区表/临时表等，且会占用额外磁盘与 WAL。

**问题：`NOT VALID` 约束有什么用？**

`ALTER TABLE ... ADD CONSTRAINT ... NOT VALID` 先只对后续写入生效，避免在加约束时长时间锁表扫描旧数据；之后用 `VALIDATE CONSTRAINT` 在较弱锁下验证历史行。验证通过后约束对全表生效；验证失败需修正数据后重试。注意 `NOT VALID` 的 `CHECK`/`FOREIGN KEY` 仍约束新写入。

**问题：触发器中的 `OLD`/`NEW` 什么时候可用？**

`INSERT` 触发器只有 `NEW`；`DELETE` 只有 `OLD`；`UPDATE` 两者都有。`BEFORE` 行级触发器可以修改 `NEW` 改变实际写入值；`AFTER` 行级触发器适合审计/级联逻辑；语句级触发器没有 `OLD`/`NEW`。触发器函数应固定 `search_path`，避免对象解析被会话设置影响。

## D.4 第 13–17 章：索引、高级查询、JSON、检索与分区

**问题：为什么不建议给每个列都建索引？**

每个索引都会增加写入成本、VACUUM 维护负担、磁盘/缓存占用，并可能误导优化器或增加规划时间。索引应服务于明确的查询模式、连接或约束；低选择率列（如只有 3 个取值的状态列）单独建 B-tree 索引往往不如组合索引/部分索引。

**问题：`EXPLAIN` 里的 `cost`、`actual time`、`rows` 怎么读？**

`cost=0.00..24.91` 是优化器估算的启动/总代价（相对单位，不是毫秒）；`actual time` 是 `EXPLAIN ANALYZE` 实测的单次循环耗时；`rows=166` 是估算行数，而 `actual rows=166` 是实际返回行数（注意循环次数 `loops`）。估算行数与实际差距大时，优先检查统计信息是否准确（`ANALYZE`、扩展统计）。

**问题：为什么查询有索引却仍然 Seq Scan？**

常见原因：表很小/需要读取比例很高；条件选择性差；统计信息过期；索引类型不匹配（如对列做函数/类型转换后无法用普通索引，需要表达式索引）；`ORDER BY`/`LIMIT` 的代价比较；或者优化器估算错误。先看 `EXPLAIN (ANALYZE, BUFFERS)` 和 `pg_stats`，再用 `enable_seqscan=off` 仅作诊断，不要长期依赖。

**问题：什么是覆盖索引/Index Only Scan？**

查询所需列都包含在索引中（通过索引列或 `INCLUDE` 列），且可见性映射允许时，优化器可以只扫描索引不回表（`Heap Fetches: 0` 或很少）。`INCLUDE` 列不参与索引排序但会随索引存储，增加索引大小与写成本；不要无脑把所有列塞进 `INCLUDE`。

**问题：GIN 和 GiST 在模糊搜索/全文检索中怎么选？**

GIN 适合 `pg_trgm` 的 `LIKE`/`%` 搜索和全文检索 `@@`，倒排结构查询快但写入/更新成本较高；GiST 支持 KNN 排序（`<->` 距离）和全文检索，写入成本通常更低但搜索可能较慢，且 `pg_trgm` GiST 需要 `siglen`。需要“相似度排序取前 N”时 GiST KNN 更方便；只需要过滤匹配时 GIN 通常更合适。

**问题：JSONB 的 GIN 索引为什么有时不生效？**

GIN 的 `jsonb_ops` 支持 `?`、`?|`、`?&`、`@>` 等运算符；`jsonb_path_ops` 更小但只支持部分运算符（主要是 `@>`）。如果查询使用 `->>` 提取某个键的值，或对表达式做类型转换，可能无法直接使用 JSONB GIN 索引；可考虑表达式索引（如 `CREATE INDEX ON t ((metadata->>'language'))`）或生成列。

**问题：全文检索为什么用 `simple` 配置中文效果不好？**

`simple` 只做简单分词/转小写，不识别中文词语边界；`english` 等配置也不适合中文。生产中文全文检索通常需要 `zhparser`/`pg_jieba` 等分词扩展，或在应用侧预先分词后用 `simple` 配置存储 `tsvector`。本书示例使用英文/标题词或应用侧分词说明限制；不要假设默认配置能正确切分中文。

**问题：分区表为什么查询仍然扫描了所有分区？**

分区裁剪要求 `WHERE` 中包含分区键和可推断的常量条件（或运行时常量），并且不能对分区键使用不可裁剪的函数/表达式。检查 `EXPLAIN` 中是否只出现目标分区；注意 `OR`、参数化查询、`PREPARE` 下的裁剪时机、时区/类型隐式转换可能影响裁剪。分区表父表不存数据，`pg_total_relation_size` 返回 0 是正常的，应遍历 `pg_partition_tree()` 查看各分区大小。

## D.5 第 18–20 章：PL/pgSQL、安全与运维

**问题：PL/pgSQL 中 `SELECT INTO` 没找到行会怎样？**

普通 `SELECT INTO` 没找到行时会把变量置为 `NULL`，不报错；`SELECT INTO STRICT` 会抛出 `NO_DATA_FOUND`（找到多行则 `TOO_MANY_ROWS`）。需要区分“没数据”和“出错”时用 `STRICT` 并捕获异常，或先用 `EXISTS`/`count` 判断。

**问题：异常块里的 `EXCEPTION` 会回滚哪些工作？**

`BEGIN ... EXCEPTION` 形成一个子事务；异常发生时，该块内到此为止的修改会被回滚到进入异常块前的保存点，然后执行 `EXCEPTION` 分支。捕获异常后外层事务仍可继续，但异常块内之前的修改不会保留。不要用异常处理代替正常业务判断，也不要在异常块里做大量插入后指望保留部分结果。

**问题：`SECURITY DEFINER` 函数有哪些安全风险？**

函数以所有者权限执行，可能绕过调用者的表权限/RLS。风险包括：未固定 `search_path` 被恶意对象劫持、给 `PUBLIC` 开放执行权限、函数内动态 SQL 拼接注入。应固定 `SET search_path = pg_catalog, ...`、只授予必要角色 `EXECUTE`、对输入做校验、优先考虑 `SECURITY INVOKER` 或视图/策略方案。

**问题：RLS 为什么对表所有者不生效？**

表所有者默认绕过 RLS（超级用户和 `BYPASSRLS` 角色也绕过）。需要所有者受策略约束时执行 `ALTER TABLE ... FORCE ROW LEVEL SECURITY;`。启用 FORCE 后，后台任务/运维脚本若没有设置策略所需的会话变量，可能看不到数据或写入失败，要提前设计 `current_setting(..., true)` 与 `nullif` 处理空值。

**问题：逻辑备份、物理备份、PITR 的区别？**

`pg_dump`/`pg_dumpall` 是逻辑备份：导出 SQL/归档，可跨版本/跨库恢复单库或对象，但恢复的是导出时刻的快照，不能精确到任意时间点；`pg_basebackup` 是物理基础备份：复制整个数据目录，配合 WAL 归档可做 PITR 恢复到指定时间/LSN；流复制则用于高可用/只读副本。生产应组合：定期基础备份 + 连续 WAL 归档 + 恢复演练，而不是只做 `pg_dump`。

**问题：`pg_dump` 的 `--no-owner` / `--no-privileges` 有什么用？**

恢复到没有相同角色/权限的目标库时，避免 `ALTER ... OWNER TO` 或 `GRANT` 因角色不存在而失败；适合迁移到新环境后重新授权。生产恢复要评估权限/所有者是否需要保留，不能盲目使用。

**问题：`pg_stat_statements` 的 `calls`、`total_exec_time`、`mean_exec_time` 是什么？**

按规范化查询文本聚合的调用次数、总执行耗时（毫秒）和平均执行耗时；`shared_blks_hit/read`、`temp_blks_read/written` 可帮助判断缓存与落盘情况。注意统计需启用 `shared_preload_libraries='pg_stat_statements'` 并重启；集群级收集但每个数据库通过扩展视图查看本库数据，`pg_stat_statements_reset()` 会清空统计，分析前先确认统计重置时间。

## D.6 第 21–24 章：扩展、工程化、PG 19 与综合实战

**问题：`postgres_fdw` 的查询下推如何验证？**

用 `EXPLAIN (VERBOSE)` 查看 `Remote SQL`：过滤、排序、`LIMIT`、两两远程表连接是否出现在远程 SQL 中；与本地表连接或跨服务器连接可能只下推过滤/列裁剪，剩余部分在本地完成。可以调整 `use_remote_estimate`、检查 `fdw_startup_cost`/`fdw_tuple_cost` 和远程统计信息（`ANALYZE`、PG 19 `import_stats`）来影响计划；不要把“所有查询都会整体下推”当作假设。

**问题：pgvector 的 HNSW 与 IVFFlat 如何选？**

HNSW 查询延迟通常更稳定、召回高，但构建慢、内存/索引体积大；IVFFlat 构建快、索引小，但需要合理设置 `lists`/`probes` 并依赖数据分布，召回波动较大。近似索引都可能漏掉真实最近邻；需要精确结果时使用顺序扫描（不建 ANN 索引），需要混合过滤时注意部分索引/分区与查询过滤条件。`hnsw.ef_search`、`ivfflat.probes` 等 GUC 只在扩展库加载后可用，设置前先确认会话已加载 `vector`。

**问题：应用层为什么必须使用参数化查询？**

字符串拼接 SQL 会导致注入、计划缓存失效和类型问题；参数化查询（`$1`、`$2`）由数据库解析值，避免注入并允许预处理/计划复用。预处理语句还受 `plan_cache_mode`（auto/force_generic_plan/force_custom_plan）影响：generic plan 省规划时间但可能估算差，custom plan 用具体参数值更准但每次规划；用 `EXPLAIN` 和实际数据验证，不要盲目强制。

**问题：连接池事务模式下为什么不能依赖会话变量/临时表？**

事务模式连接池只在事务期间把连接分配给客户端，事务结束连接可能被其他客户端复用。`SET`（非 `SET LOCAL`）的会话变量、临时表、`PREPARE` 语句、advisory session lock、`LISTEN` 等会话状态会泄漏或失效。应使用事务级设置（`SET LOCAL`、`set_config(..., true)`）、每次事务重新建立状态，或选用会话模式连接池/应用侧连接。

**问题：PG 19 的 `REPACK` 与 `VACUUM FULL` 有什么区别？**

`REPACK` 是 PG 19 新增的整理工具，普通模式类似更可控的 `VACUUM FULL`（重写表/索引并可选 `ANALYZE`），耗时和锁行为与 `VACUUM FULL` 类似；`REPACK (CONCURRENTLY)` 在不长时间阻塞读写的方式下整理，但要求表有主键/identity 索引、不能用于分区表/临时表/无 identity 索引表等，且会占用额外 WAL/磁盘并需要逻辑解码槽支持。它不是“零成本在线重建”，上线前要评估锁、磁盘、复制槽和失败恢复。

**问题：PG 19 的 `WAIT FOR LSN` 能做什么？**

在顶层语句中等待指定 LSN 达到主库刷盘（`PRIMARY_FLUSH`）或备库回放（`REPLICA_REPLAY`）等模式，可用于写后读一致性、切换/复制验证；不能在函数/事务限制场景中随意使用，等待可能超时（`TIMEOUT`）或备库不在恢复时报 `NO_THROW`。它是等待原语，不替代业务幂等和一致性设计。

**问题：PG 19 的 `ON CONFLICT DO SELECT` 有什么用途？**

在唯一/排他冲突时返回已存在行，而不是报错或更新，可配合 `RETURNING`（以及 `FOR UPDATE`/`FOR SHARE` 锁定已有行）实现“插入不存在则查询已有”的原子操作；注意 `DO SELECT` 不修改数据，冲突行的可见性/锁语义要按文档测试。若需要更新冲突行，仍应使用 `DO UPDATE` 或 `MERGE`。

**问题：第 24 章综合实战中，为什么顾客 5 的查询返回 10 行而不是 5 行？**

因为数据生成时顾客 5 的已付费订单数量和时间分布取决于具体 seed/实验数据；`LIMIT 10` 是上限，不会补行，实际返回多少行由符合条件的行数决定。分析执行计划时应以 `actual rows` 和 `Rows Removed by Filter` 为准，样例输出只是某次运行结果；不要为了让样例“看起来整齐”而修改查询逻辑。

**问题：为什么 `pg_stat_user_indexes.idx_scan = 0` 不能马上删索引？**

统计视图可能尚未刷新（会话刚执行查询、统计收集延迟、实例重启/重置）；索引可能服务于尚未上线的查询、唯一/外键/排他约束，或是低概率但关键的业务路径；只读副本/其他数据库也可能使用。应结合 `pg_stat_statements`、日志、约束依赖和业务访问模式评估，并准备可回滚的重建方案。

**问题：综合实战中为什么重复下单返回 `created = false` 时库存仍只扣一次？**

`create_order` 先按 `order_no`/幂等键尝试插入订单；冲突时不继续扣库存，而是返回已有订单并标记 `created = false`；插入与库存扣减在同一事务中，库存不足抛异常时整个语句回滚。若发现库存重复扣减，应检查唯一约束是否存在、冲突判断与库存扣减的先后顺序、异常是否被吞掉以及事务边界是否被拆开。

## D.7 自测清单

- 能解释一条 SQL 的逻辑执行顺序，并区分 `WHERE`、`HAVING`、窗口函数、`LIMIT` 的先后。
- 能用 `EXPLAIN (ANALYZE, BUFFERS)` 读出行数估算偏差、扫描方式、缓冲区访问和排序落盘。
- 能说出 `VACUUM`、`ANALYZE`、`REPACK`、`REINDEX` 的区别与锁影响。
- 能设计带唯一约束 + 事务的幂等写入，并处理死锁/序列化失败重试。
- 能为 RLS 设计策略、会话变量和最小权限角色，并知道 `FORCE ROW LEVEL SECURITY` 的副作用。
- 能画出备份策略：基础备份 + WAL 归档 + PITR 恢复演练 + 逻辑备份的适用边界。
- 能说出 PG 19 至少 5 项新特性及其适用场景和限制。
