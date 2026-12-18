# 第 19 章 安全、角色、权限与行级安全

数据库安全不是“加一个密码”就结束的工作。一个生产数据库至少要回答下面这些问题：

- 谁能连上数据库？连接从哪里来？是否经过加密？
- 应用使用哪个角色？这个角色能读哪些表、写哪些列、执行哪些函数？
- 多个租户共用一套表时，怎样保证 A 租户看不到 B 租户的数据？
- 视图、`SECURITY DEFINER` 函数、触发器会不会绕过权限检查？
- 发生误操作或越权访问后，审计日志能否还原“谁在什么时候做了什么”？

本章围绕 PostgreSQL 的认证、角色、对象权限、行级安全（Row-Level Security，RLS）、视图安全、`SECURITY DEFINER` 函数和审计日志展开。所有示例都在 PostgreSQL 19 上实测，示例中的“攻击”仅用于演示权限边界，请只在本地测试库运行。

> **版本提示**
>
> - 行级安全（RLS）自 PostgreSQL 9.5 起支持。
> - `MAINTAIN` 权限和预定义角色 `pg_maintain` 自 PostgreSQL 17 起支持。
> - `security_invoker` 视图选项自 PostgreSQL 15 起支持。
> - OAuth 认证（`pg_hba.conf` 中的 `oauth`）自 PostgreSQL 18 起支持，PostgreSQL 19 继续提供。
> - 密码认证方式 `scram-sha-256` 在现代 PostgreSQL 中已经是默认选择；`md5` 已被官方文档标记为弃用，新系统不要再使用。
> - 旧版本缺少某个语法时，请以对应版本的官方文档为准。

---

## 19.0 本章环境与准备

本章使用一个多租户协作工具的最小模型：

| 对象 | 作用 |
| --- | --- |
| `sec.tenants` | 租户表，每个租户一个 `tenant_id` |
| `sec.projects` | 项目表，带 `tenant_id`，后面启用 RLS |
| `sec.users` | 用户表，包含敏感列 `salary` |
| `sec.audit_log` | 审计日志表 |
| `sec_app` | 应用角色，拥有 `projects` 的增删改查权限 |
| `sec_alice`、`sec_bob` | 登录用户角色，属于 `sec_app` |
| `sec_manager`、`sec_auditor`、`sec_hr_reader`、`sec_report` | 不同职责的演示角色 |
| `sec_password_demo` | 用于观察密码校验子存储的角色 |

本章代码在 PostgreSQL 19.0、数据库 `pgbook`、模式 `sec` 中测试。测试集群的 `pg_hba.conf` 对本地连接使用了 `trust`，这**只适合本地开发环境**；生产环境必须使用密码认证、证书认证或经过审计的外部认证方式，并配合 TLS。

### 19.0.1 准备脚本

先创建干净的实验环境：

```sql
DROP SCHEMA IF EXISTS sec CASCADE;
DROP ROLE IF EXISTS sec_app, sec_alice, sec_bob, sec_manager, sec_auditor,
    sec_hr_reader, sec_report, sec_password_demo;

CREATE SCHEMA sec;

CREATE TABLE sec.tenants (
    tenant_id   integer PRIMARY KEY,
    tenant_name text NOT NULL
);

CREATE TABLE sec.projects (
    project_id integer PRIMARY KEY,
    tenant_id  integer NOT NULL REFERENCES sec.tenants (tenant_id),
    name       text NOT NULL,
    budget     numeric(12, 2) NOT NULL CHECK (budget >= 0)
);

CREATE TABLE sec.users (
    user_id  integer PRIMARY KEY,
    username text NOT NULL UNIQUE,
    role     text NOT NULL,
    salary   numeric(12, 2) NOT NULL
);

CREATE TABLE sec.audit_log (
    log_id      bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    occurred_at timestamptz NOT NULL DEFAULT now(),
    actor       text NOT NULL,
    action      text NOT NULL,
    detail      jsonb NOT NULL
);

INSERT INTO sec.tenants (tenant_id, tenant_name) VALUES
    (1, 'Acme'),
    (2, 'Globex');

INSERT INTO sec.projects (project_id, tenant_id, name, budget) VALUES
    (1, 1, 'Alpha', 10000.00),
    (2, 1, 'Beta',  20000.00),
    (3, 2, 'Gamma', 30000.00),
    (4, 2, 'Delta', 40000.00);

INSERT INTO sec.users (user_id, username, role, salary) VALUES
    (1, 'alice', 'manager', 12000.00),
    (2, 'bob',   'member',   8000.00),
    (3, 'carol', 'manager', 15000.00),
    (4, 'dave',  'member',   7000.00);

CREATE ROLE sec_app NOLOGIN;
CREATE ROLE sec_alice LOGIN;
CREATE ROLE sec_bob LOGIN;
CREATE ROLE sec_manager NOLOGIN;
CREATE ROLE sec_auditor NOLOGIN;
CREATE ROLE sec_hr_reader NOLOGIN;
CREATE ROLE sec_report NOLOGIN;
-- 仅用于演示密码校验子存储；真实环境请使用强密码或外部密钥管理
CREATE ROLE sec_password_demo LOGIN PASSWORD 'REPLACE_WITH_STRONG_PASSWORD';

GRANT sec_app TO sec_alice, sec_bob;

GRANT USAGE ON SCHEMA sec TO
    sec_app, sec_alice, sec_bob, sec_manager, sec_auditor, sec_hr_reader, sec_report;

GRANT SELECT, INSERT, UPDATE, DELETE ON sec.projects TO sec_app;
GRANT SELECT ON sec.tenants TO sec_app;
GRANT SELECT ON sec.audit_log TO sec_auditor;

-- 列级权限：只能读 user_id、username、role，不能读 salary
GRANT SELECT (user_id, username, role) ON sec.users TO sec_hr_reader;

-- 先给 sec_report 一个基础查询权限，后面演示默认权限时再对比
GRANT SELECT ON sec.tenants TO sec_report;
```

> **关于角色密码**
>
> 上面的 `REPLACE_WITH_STRONG_PASSWORD` 只是一个占位文本。生产环境不要把它原样写入脚本，更不要把密码提交到 Git。可以在交互式 `psql` 中使用 `\password role_name`，或者由密钥管理/配置管理系统在部署时注入。
>
> 本章中 `sec_alice` 和 `sec_bob` 没有设置密码，因为演示通过超级用户执行 `SET ROLE` 切换身份；真实登录用户应当设置密码或使用其他认证方式。

### 19.0.2 本章路线图

```mermaid
flowchart TD
    A[客户端连接] --> B{pg_hba.conf 认证}
    B -->|通过| C[登录角色 session_user]
    C --> D[SET ROLE / 角色成员]
    D --> E[对象权限 GRANT/REVOKE]
    E --> F{表是否启用 RLS}
    F -->|否| G[按表权限访问]
    F -->|是| H[按策略过滤行]
    H --> I[行级可见/可写]
    G --> J[审计与监控]
    I --> J
```

---

## 19.1 认证、连接与传输安全

### 19.1.1 安全层次

PostgreSQL 的安全控制不是单点，而是多层叠加：

1. **网络层**：只监听内网地址、防火墙限制来源、VPN/堡垒机。
2. **传输层**：TLS 加密客户端与服务器之间的流量，防止窃听和中间人攻击。
3. **认证层**：`pg_hba.conf` 决定谁可以连接、从哪里连接、使用什么认证方式。
4. **角色层**：登录角色、组角色、角色成员关系和角色属性。
5. **对象权限层**：数据库、模式、表、列、序列、函数、过程等对象的 `GRANT/REVOKE`。
6. **行级安全层**：同一张表内按租户/用户过滤行。
7. **应用层**：最小权限连接池、参数化查询、输入校验、密钥管理。
8. **审计与监控层**：日志、审计表、`pg_stat_activity`、告警。

任何一层缺失都可能导致“看起来有权限控制，实际上可以绕过”。例如：只给列级 `SELECT` 权限，却创建了一个默认视图让用户读到整张表；或者 `SECURITY DEFINER` 函数没有固定 `search_path`，被攻击者用同名对象劫持。

### 19.1.2 `pg_hba.conf`：连接的第一道门

`pg_hba.conf` 是 PostgreSQL 的客户端认证配置文件。每条记录描述：

```text
连接类型  数据库   用户   地址      认证方式  [认证选项]
```

常见的连接类型：

| 类型 | 含义 |
| --- | --- |
| `local` | Unix 域套接字连接 |
| `host` | TCP/IP 连接（支持 SSL 或非 SSL） |
| `hostssl` | 只接受 SSL/TLS 加密的 TCP 连接 |
| `hostnossl` | 只接受非 SSL 的 TCP 连接 |
| `hostgssenc` | 使用 GSSAPI 加密的 TCP 连接 |
| `hostnogssenc` | 不使用 GSSAPI 加密的 TCP 连接 |

关键规则：

- PostgreSQL 按文件顺序从上到下匹配，**第一条匹配的记录生效**，不会继续尝试后面的记录。
- 可以用 `include` 和 `include_dir` 拆分规则，但顺序同样重要。
- 修改后需要 reload（`SELECT pg_reload_conf();` 或 `pg_ctl reload`）。
- 如果规则有语法错误，服务器日志会报告；`pg_hba_file_rules` 视图可以在线检查规则及错误信息。
- `trust` 表示“无条件信任”，任何能建立该连接的人都可以用指定角色登录，**绝不能在生产环境使用**。
- `reject` 可以显式拒绝某些来源或用户，常用于黑名单。

先查看当前集群的配置文件和规则：

```sql
SHOW hba_file;
SHOW config_file;
```

本机测试输出示例：

```text
                  hba_file
---------------------------------------------
 /opt/homebrew/var/postgresql@19/pg_hba.conf
(1 row)

                   config_file
-------------------------------------------------
 /opt/homebrew/var/postgresql@19/postgresql.conf
(1 row)
```

再查看解析后的规则：

```sql
SELECT line_number, type, database, user_name, address, netmask, auth_method, error
FROM pg_hba_file_rules
ORDER BY line_number;
```

本机输出（仅本地开发集群）：

```text
 line_number | type  |   database    | user_name |  address  |                 netmask                 | auth_method | error
-------------+-------+---------------+-----------+-----------+-----------------------------------------+-------------+-------
         117 | local | {all}         | {all}     |           |                                         | trust       |
         119 | host  | {all}         | {all}     | 127.0.0.1 | 255.255.255.255                         | trust       |
         121 | host  | {all}         | {all}     | ::1       | ffff:ffff:ffff:ffff:ffff:ffff:ffff:ffff | trust       |
         124 | local | {replication} | {all}     |           |                                         | trust       |
         125 | host  | {replication} | {all}     | 127.0.0.1 | 255.255.255.255                         | trust       |
         126 | host  | {replication} | {all}     | ::1       | ffff:ffff:ffff:ffff:ffff:ffff:ffff:ffff | trust       |
(6 rows)
```

可以看到，本机集群的 `local`、`127.0.0.1`、`::1` 都使用 `trust`，而且 `database`、`user_name` 都是 `{all}`。这意味着只要能连上本机端口，就可以以任意角色登录。再次强调：**这只是为了本地实验方便**。

一个更接近生产环境的配置思路如下（仅示意，不要直接照抄到你的集群）：

```text
# 只允许内网应用服务器通过 TLS 连接应用数据库和角色
hostssl  appdb  app_user  10.0.0.0/24  scram-sha-256

# 只允许管理员从堡垒机连接维护库
hostssl  postgres  dba_admin  10.10.0.10/32  scram-sha-256

# 拒绝其他所有 TCP 连接
hostnossl all  all  0.0.0.0/0  reject
```

常见认证方式：

| 方法 | 说明 | 适用场景 |
| --- | --- | --- |
| `trust` | 不做认证，直接信任 | 仅本地开发/隔离测试 |
| `reject` | 直接拒绝 | 显式封禁 |
| `scram-sha-256` | SCRAM-SHA-256 挑战响应，现代默认 | 生产密码认证 |
| `md5` | 旧式 MD5 挑战响应，已弃用 | 仅兼容旧系统，应迁移 |
| `password` | 明文密码，需配合 TLS | 不推荐单独使用 |
| `peer` | 用操作系统用户名匹配数据库用户名（仅本地） | 本机运维 |
| `ident` | 通过 ident 服务确认操作系统用户 | 受控内网，较少使用 |
| `cert` | 客户端证书认证 | 高安全要求、机器身份 |
| `ldap` / `pam` / `bsd` / `sspi` / `gss` | 外部认证 | 企业目录/单点登录 |
| `oauth` | OAuth 2.0 / OAUTHBEARER，自 PG18 起支持 | 使用 IdP 令牌的现代部署 |

> **提示**：`pg_hba.conf` 的规则顺序非常关键。如果把宽松规则写在前面，后面的严格规则永远不会生效。修改后可以用 `pg_hba_file_rules` 检查 `error` 列是否为空，并查看数据库日志确认 reload 是否成功。

### 19.1.3 密码与 SCRAM 校验子

PostgreSQL 不会以明文保存密码。它保存的是密码的“校验子”（verifier），登录时通过挑战响应验证客户端是否知道密码。

查看当前密码加密方式：

```sql
SHOW password_encryption;
```

输出：

```text
 password_encryption
---------------------
 scram-sha-256
(1 row)
```

创建一个用于观察密码存储的演示角色（本章准备脚本已经创建）：

```sql
SELECT rolname, left(rolpassword, 14) AS verifier_prefix
FROM pg_authid
WHERE rolname = 'sec_password_demo';
```

输出：

```text
      rolname      | verifier_prefix
-------------------+-----------------
 sec_password_demo | SCRAM-SHA-256$
(1 row)
```

注意：

- `pg_authid` 包含密码校验子，只有超级用户（或具有相应权限的角色）能读取；普通角色查询会被拒绝。
- `pg_roles` 视图对普通用户隐藏密码，显示为 `********`。不要尝试从 `pg_roles` 里“读取密码”，它本来就不给你看。
- SCRAM-SHA-256 的好处是：密码不通过网络明文传输，数据库端也不需要保存明文；即使数据库备份泄露，攻击者也不能直接得到明文密码。
- 密码强度仍然重要。数据库只负责校验，不会阻止你设置 `123456`。生产环境应使用强密码、定期轮换、登录失败限制（应用/代理层）和密钥管理。

验证普通角色看不到 `pg_roles` 中的密码：

```sql
SET ROLE sec_alice;
SELECT rolname, rolpassword
FROM pg_roles
WHERE rolname = 'sec_password_demo';
RESET ROLE;
```

输出：

```text
      rolname      | rolpassword
-------------------+-------------
 sec_password_demo | ********
(1 row)
```

### 19.1.4 SSL/TLS 与连接加密

查看当前会话是否使用 SSL：

```sql
SELECT ssl, version, cipher
FROM pg_stat_ssl
WHERE pid = pg_backend_pid();
```

本机测试输出（`ssl=off`）：

```text
 ssl | version | cipher
-----+---------+--------
 f   |         |
(1 row)
```

启用 TLS 通常需要在 `postgresql.conf` 中配置：

```text
ssl = on
ssl_cert_file = 'server.crt'
ssl_key_file = 'server.key'
ssl_min_protocol_version = 'TLSv1.2'
```

然后重新加载或重启。客户端连接时使用 `sslmode=require`（或更严格的 `verify-ca` / `verify-full`）强制 TLS。生产环境建议：

- 应用连接串设置 `sslmode=verify-full`，并校验服务器证书。
- 使用受信任 CA 签发的证书，不要把 `ssl=on` 当成“客户端会自动验证证书”。
- 数据库端口只暴露给应用网段，管理端口只开放给堡垒机。
- 如果使用云数据库，确认云厂商是否默认强制 TLS。

### 19.1.5 认证排错思路

认证失败时，按下面顺序检查：

1. 客户端连的是哪个地址、端口、数据库、用户名？
2. 服务器日志里有没有 `no pg_hba.conf entry for host ...`、`password authentication failed for user ...` 或证书错误？
3. `pg_hba_file_rules` 里对应规则的 `error` 是否为空？规则顺序是否被前面的规则截胡？
4. 用户角色是否存在、是否有 `LOGIN` 属性、是否被 `VALID UNTIL` 或 `CONNECTION LIMIT` 限制？
5. 密码是否正确？修改密码后客户端是否仍在使用旧连接池连接？
6. TLS 是否配置正确？客户端是否要求 `hostssl` 但实际走了非 SSL？

---

## 19.2 角色、用户与成员关系

### 19.2.1 角色不是“用户表”

PostgreSQL 把“用户”和“组”统一为**角色**（role）。角色可以有 `LOGIN` 属性（能登录），也可以没有（只作为权限集合）。常见实践：

- 应用连接使用一个**登录角色**，例如 `app_user`；
- 把具体权限授予**组角色**，例如 `app_readwrite`；
- 把组角色授予登录角色，方便统一管理和审计；
- 运维人员使用个人账号，不共享超级用户账号；
- 超级用户只用于维护，应用永远不使用超级用户。

查看角色及其属性：

```sql
SELECT rolname, rolsuper, rolcreaterole, rolcreatedb, rolcanlogin,
       rolreplication, rolbypassrls, rolconnlimit, rolvaliduntil
FROM pg_roles
WHERE rolname LIKE 'sec_%'
ORDER BY rolname;
```

查看角色成员关系：

```sql
SELECT r.rolname AS role_name,
       m.rolname AS member_name,
       am.admin_option,
       am.inherit_option,
       am.set_option
FROM pg_auth_members am
JOIN pg_roles r ON r.oid = am.roleid
JOIN pg_roles m ON m.oid = am.member
WHERE r.rolname LIKE 'sec_%' OR m.rolname LIKE 'sec_%'
ORDER BY r.rolname, m.rolname;
```

测试脚本中，`sec_app` 是组角色，`sec_alice` 和 `sec_bob` 是它的成员：

```sql
SELECT pg_has_role('sec_alice', 'sec_app', 'MEMBER') AS alice_member,
       pg_has_role('sec_bob', 'sec_app', 'USAGE') AS bob_usage,
       pg_has_role('sec_auditor', 'sec_app', 'MEMBER') AS auditor_member;
```

输出：

```text
 alice_member | bob_usage | auditor_member
--------------+-----------+----------------
 t            | t         | f
(1 row)
```

`pg_has_role(user, role, privilege)` 的第三个参数可以是：

- `'MEMBER'`：是否是成员（直接或间接）；
- `'USAGE'`：是否能使用该角色的权限（考虑 `INHERIT` 和 `SET`）；
- `'SET'`：是否能 `SET ROLE` 到该角色。

### 19.2.2 `LOGIN`、`INHERIT`、`SET ROLE`

角色属性中经常需要关注：

| 属性 | 含义 | 建议 |
| --- | --- | --- |
| `LOGIN` | 允许作为登录用户连接 | 只有需要登录的角色才给 |
| `SUPERUSER` | 绕过所有权限检查 | 极少使用，严格审计 |
| `CREATEDB` | 可以创建数据库 | 按需授予 |
| `CREATEROLE` | 可以管理角色 | 谨慎授予，权限很大 |
| `REPLICATION` | 可以建立复制连接 | 只给复制专用角色 |
| `BYPASSRLS` | 绕过行级安全 | 只有确需跨租户访问的角色才给 |
| `INHERIT` | 自动继承所加入角色的权限 | 默认开启；需要最小权限时可考虑关闭 |
| `CONNECTION LIMIT` | 最大并发连接数 | 防止某个角色耗尽连接 |
| `VALID UNTIL` | 密码有效期 | 临时账号、外包账号可用 |

在 PostgreSQL 中，成员默认具有 `INHERIT`，所以 `sec_alice` 加入 `sec_app` 后，自动拥有 `sec_app` 的权限。`SET ROLE` 允许当前会话临时切换当前角色：

```sql
SET ROLE sec_alice;
SELECT current_user, session_user, current_setting('role') AS role_setting;
RESET ROLE;
SELECT current_user, session_user, current_setting('role') AS role_setting;
```

输出：

```text
 current_user | session_user | role_setting
--------------+--------------+--------------
 sec_alice    | root         | sec_alice
(1 row)

 current_user | session_user | role_setting
--------------+--------------+--------------
 root         | root         | none
(1 row)
```

关键区别：

- `session_user` 是**最初登录**的用户，`SET ROLE` 不会改变它。
- `current_user` 是**当前生效**的角色，权限检查看它。
- 超级用户可以对任何角色执行 `SET ROLE`；普通角色只能切换到自己是其成员的角色（或通过 `SET ROLE` 权限）。
- `RESET ROLE` 回到登录时的角色。
- 在连接池中，`SET ROLE` 之后必须 `RESET ROLE`，否则后续请求可能沿用错误的身份。这也是为什么很多应用使用独立登录角色，而不是在一个连接上频繁切换角色。

### 19.2.3 预定义角色

PostgreSQL 提供了一组预定义角色，用来把常见权限打包授予普通角色，而不是直接给 `SUPERUSER`。PostgreSQL 19 中常用的有：

| 预定义角色 | 作用 | 安全注意 |
| --- | --- | --- |
| `pg_monitor` | 读取监控视图、统计信息、配置等 | 适合监控账号，不应给应用 |
| `pg_read_all_data` | 读取所有表/视图的数据 | **不会绕过 RLS**，但仍可能读到大量敏感数据 |
| `pg_write_all_data` | 写入所有表/视图 | 权限很大，慎用 |
| `pg_read_all_settings` | 读取所有配置变量 | 可能暴露连接串等敏感配置 |
| `pg_read_all_stats` | 读取所有统计信息 | 监控用途 |
| `pg_stat_scan_tables` | 执行会对统计信息加锁的函数 | 监控用途 |
| `pg_read_server_files` | 读取服务器文件系统文件 | **可导致超级用户级访问，切勿随意授予** |
| `pg_write_server_files` | 写服务器文件 | 同上 |
| `pg_execute_server_program` | 执行服务器程序 | 同上 |
| `pg_signal_backend` | 向其他后端发送信号（取消查询等） | 运维用途 |
| `pg_maintain` | 对表/物化视图执行 VACUUM、ANALYZE、REINDEX、CLUSTER 等（PG17+） | 比超级用户细粒度，但仍应限制范围 |
| `pg_checkpoint` | 触发 CHECKPOINT | 运维用途 |
| `pg_database_owner` | 当前数据库所有者 | 用于数据库级默认权限 |

> **重要**：`pg_read_all_data`、`pg_write_all_data` 都不会绕过 RLS；但 `pg_read_server_files`、`pg_write_server_files`、`pg_execute_server_program` 能操作服务器文件和程序，风险接近超级用户。不要因为“名字里没有 superuser”就随意授予。

---

## 19.3 权限系统：GRANT、REVOKE 与默认权限

### 19.3.1 权限模型

PostgreSQL 的权限检查大致按以下顺序：

1. 是否是超级用户？是则直接通过（RLS 也绕过，除非使用 `SET ROLE` 等改变当前身份）。
2. 是否是对象所有者？所有者默认拥有对象的全部权限（表的所有者还默认绕过 RLS）。
3. 是否在 ACL（访问控制列表）中被授予了相应权限？
4. 是否通过角色成员关系、`PUBLIC`、默认权限获得了权限？
5. 对于行级安全，还会额外应用策略表达式。

对象所有者可以 `GRANT`/`REVOKE` 权限；拥有 `GRANT OPTION` 的角色也可以把权限转授给别人。`PUBLIC` 是一个特殊伪角色，代表所有角色，默认可能拥有数据库 `CONNECT/TEMPORARY`、函数 `EXECUTE` 等权限。

### 19.3.2 常用对象权限

| 对象 | 权限 | 说明 |
| --- | --- | --- |
| 数据库 | `CONNECT`、`TEMPORARY`、`CREATE` | 连接、临时表、建模式 |
| 模式 | `USAGE`、`CREATE` | 访问对象、在模式中创建对象 |
| 表/视图/物化视图 | `SELECT`、`INSERT`、`UPDATE`、`DELETE`、`TRUNCATE`、`REFERENCES`、`TRIGGER`、`MAINTAIN` | 数据读写、外键引用、触发器、维护 |
| 列 | `SELECT`、`INSERT`、`UPDATE`、`REFERENCES` | 列级权限 |
| 序列 | `USAGE`、`SELECT`、`UPDATE` | 使用 `nextval`、读取、设置 |
| 函数/过程 | `EXECUTE` | 执行函数或过程 |
| 语言/类型/外部数据包装器等 | `USAGE` | 使用相应对象 |

`MAINTAIN`（PostgreSQL 17+）允许对表或物化视图执行 `VACUUM`、`ANALYZE`、`REINDEX`、`CLUSTER`、`REFRESH MATERIALIZED VIEW`、`LOCK TABLE` 等维护操作，而不必给超级用户或表所有者权限。

### 19.3.3 授予与撤销

基本语法：

```text
GRANT privilege [, ...] ON object TO role [, ...] [WITH GRANT OPTION];
REVOKE [GRANT OPTION FOR] privilege [, ...] ON object FROM role [, ...] [CASCADE | RESTRICT];
```

先查看模式 `sec` 的权限：

```sql
SELECT has_schema_privilege('sec_alice', 'sec', 'USAGE') AS alice_schema_usage,
       has_schema_privilege('sec_alice', 'sec', 'CREATE') AS alice_schema_create;

SELECT has_table_privilege('sec_app', 'sec.projects', 'SELECT') AS app_select,
       has_table_privilege('sec_app', 'sec.projects', 'INSERT') AS app_insert,
       has_table_privilege('sec_app', 'sec.projects', 'TRUNCATE') AS app_truncate,
       has_table_privilege('sec_hr_reader', 'sec.users', 'SELECT') AS hr_table_select,
       has_column_privilege('sec_hr_reader', 'sec.users', 'username', 'SELECT') AS hr_username_select,
       has_column_privilege('sec_hr_reader', 'sec.users', 'salary', 'SELECT') AS hr_salary_select;
```

输出：

```text
 alice_schema_usage | alice_schema_create
--------------------+---------------------
 t                  | f
(1 row)

 app_select | app_insert | app_truncate | hr_table_select | hr_username_select | hr_salary_select
------------+------------+--------------+-----------------+--------------------+------------------
 t          | t          | f            | f               | t                  | f
(1 row)
```

`has_*_privilege` 系列函数非常有用：

- `has_table_privilege(user, table, privilege)`
- `has_column_privilege(user, table, column, privilege)`
- `has_schema_privilege(user, schema, privilege)`
- `has_function_privilege(user, function, privilege)`
- `has_database_privilege(user, database, privilege)`
- `has_sequence_privilege(user, sequence, privilege)`
- `pg_has_role(user, role, privilege)`

它们会考虑角色成员关系、`PUBLIC` 权限和 `GRANT OPTION`，比只查 ACL 更接近真实权限检查。

### 19.3.4 ACL 目录与 `aclitem`

PostgreSQL 把对象的 ACL 存在系统目录中，例如：

- `pg_class.relacl`：表、视图、索引等；
- `pg_attribute.attacl`：列权限；
- `pg_namespace.nspacl`：模式权限；
- `pg_proc.proacl`：函数/过程权限；
- `pg_database.datacl`：数据库权限。

查看 `sec.projects` 和 `sec.users` 的 ACL：

```sql
SELECT c.relname, c.relacl, c.relrowsecurity, c.relforcerowsecurity
FROM pg_class c
JOIN pg_namespace n ON n.oid = c.relnamespace
WHERE n.nspname = 'sec' AND c.relname IN ('projects', 'users')
ORDER BY c.relname;
```

输出：
```text
 relname  |                  relacl                   | relrowsecurity | relforcerowsecurity
----------+-------------------------------------------+----------------+---------------------
 projects | {root=arwdDxtm/root,sec_app=arwd/root}    | f              | f
 users    |                                           | f              | f
(2 rows)
```

`aclitem` 的格式是 `grantee=privileges/grantor`：

- 空 grantee 表示 `PUBLIC`，例如 `=r/postgres`。
- `r` = SELECT，`a` = INSERT，`w` = UPDATE，`d` = DELETE，`D` = TRUNCATE，`x` = REFERENCES，`t` = TRIGGER，`C` = CREATE，`c` = CONNECT，`T` = TEMPORARY，`X` = EXECUTE，`U` = USAGE，`s` = SET，`A` = ALTER SYSTEM，`m` = MAINTAIN。
- 权限字符后面的 `*` 表示该授权带有 `GRANT OPTION`。
- 斜杠后面是授权者（grantor）。
- `root=arwdDxtm/root` 表示 root 拥有全部表权限（包括 MAINTAIN）；`sec_app=arwd/root` 表示 root 授予了 sec_app 的 SELECT/INSERT/UPDATE/DELETE。


列级权限不会出现在 `relacl` 中，而是保存在 `pg_attribute.attacl`。例如：

```sql
SELECT attname, attacl
FROM pg_attribute
WHERE attrelid = 'sec.users'::regclass
  AND attnum > 0
  AND NOT attisdropped
ORDER BY attnum;
```

输出：

```text
 attname  |         attacl         
----------+------------------------
 user_id  | {sec_hr_reader=r/root}
 username | {sec_hr_reader=r/root}
 role     | {sec_hr_reader=r/root}
 salary   | 
(4 rows)
```
也可以用 `information_schema` 查看表级授权：

```sql
SELECT table_name, privilege_type, grantee
FROM information_schema.role_table_grants
WHERE table_schema = 'sec' AND table_name = 'projects'
ORDER BY grantee, privilege_type;
```

输出：

```text
 table_name | privilege_type | grantee
------------+----------------+---------
 projects   | DELETE         | root
 projects   | INSERT         | root
 projects   | REFERENCES     | root
 projects   | SELECT         | root
 projects   | TRIGGER        | root
 projects   | TRUNCATE       | root
 projects   | UPDATE         | root
 projects   | DELETE         | sec_app
 projects   | INSERT         | sec_app
 projects   | SELECT         | sec_app
 projects   | UPDATE         | sec_app
(11 rows)
```

### 19.3.5 列级权限

列级权限适合“同一张表里有些列敏感”的场景。准备脚本中只给 `sec_hr_reader` 授予了 `sec.users` 的 `user_id`、`username`、`role` 三列的 `SELECT`，没有授予表级 `SELECT`，也没有授予 `salary` 列。

```sql
SELECT has_table_privilege('sec_hr_reader', 'sec.users', 'SELECT') AS table_select,
       has_column_privilege('sec_hr_reader', 'sec.users', 'username', 'SELECT') AS username_select,
       has_column_privilege('sec_hr_reader', 'sec.users', 'salary', 'SELECT') AS salary_select;
```

输出：

```text
 table_select | username_select | salary_select
--------------+-----------------+---------------
 f            | t               | f
(1 row)
```

查看列级授权：

```sql
SELECT grantee, table_name, column_name, privilege_type
FROM information_schema.column_privileges
WHERE table_schema = 'sec' AND table_name = 'users' AND grantee = 'sec_hr_reader'
ORDER BY column_name, privilege_type;
```

输出：

```text
    grantee    | table_name | column_name | privilege_type
---------------+------------+-------------+----------------
 sec_hr_reader | users      | role        | SELECT
 sec_hr_reader | users      | user_id     | SELECT
 sec_hr_reader | users      | username    | SELECT
(3 rows)
```

切换到 `sec_hr_reader` 验证：

```sql
SET ROLE sec_hr_reader;
SELECT user_id, username, role FROM sec.users ORDER BY user_id;
SELECT * FROM sec.users;
SELECT salary FROM sec.users;
RESET ROLE;
```

输出：

```text
 user_id | username |  role
---------+----------+---------
       1 | alice    | manager
       2 | bob      | member
       3 | carol    | manager
       4 | dave     | member
(4 rows)

ERROR:  permission denied for table users
ERROR:  permission denied for table users
```

注意：列级 `SELECT` 不允许 `SELECT *`，因为 `*` 会展开所有列，其中包含没有权限的 `salary`。如果应用只需要部分列，应显式列出列名，而不是依赖 `SELECT *`。

> **列级权限的限制**
>
> - `SELECT *` 需要所有列的 `SELECT` 权限；缺少任意一列都会被拒绝。
> - 列级 `UPDATE`、`INSERT`、`REFERENCES` 有更细的规则，例如 `UPDATE` 某列通常还需要该列的 `SELECT` 权限（用于 `WHERE`/`RETURNING`），具体以官方文档的 `GRANT` 说明为准。
> - 列级权限不能替代 RLS。如果用户能查到行，只是看不到某一列，仍然可能通过其他列推断敏感信息。
> - 视图、函数、`COPY` 等路径可能绕过列级权限的直觉，需要逐一检查。

### 19.3.6 `WITH GRANT OPTION` 与级联撤销

拥有 `GRANT OPTION` 的角色可以把权限转授给其他角色。下面让 `sec_manager` 可以把 `sec.tenants` 的 `SELECT` 转授出去：

```sql
GRANT SELECT ON sec.tenants TO sec_manager WITH GRANT OPTION;
SET ROLE sec_manager;
GRANT SELECT ON sec.tenants TO sec_auditor;
RESET ROLE;
SELECT has_table_privilege('sec_auditor', 'sec.tenants', 'SELECT') AS auditor_before_revoke;
REVOKE SELECT ON sec.tenants FROM sec_manager CASCADE;
SELECT has_table_privilege('sec_auditor', 'sec.tenants', 'SELECT') AS auditor_after_revoke;
```

输出：

```text
 auditor_before_revoke
-----------------------
 t
(1 row)

REVOKE
 auditor_after_revoke
----------------------
 f
(1 row)
```

`REVOKE ... CASCADE` 会撤销依赖该授权而获得的权限；`RESTRICT`（默认）在存在依赖时会报错。生产环境撤销权限前，先查清谁通过 `GRANT OPTION` 转授过，避免误伤其他服务账号。

### 19.3.7 默认权限（`ALTER DEFAULT PRIVILEGES`）

`ALTER DEFAULT PRIVILEGES` 用于设置“以后创建的对象”的默认权限，不会追溯修改已经存在的对象。它按**创建者角色**和**目标模式**生效：

```sql
ALTER DEFAULT PRIVILEGES IN SCHEMA sec
    GRANT SELECT ON TABLES TO sec_report;

CREATE TABLE sec.default_priv_demo (id integer);

SELECT has_table_privilege('sec_report', 'sec.default_priv_demo', 'SELECT') AS report_can_select_default;

DROP TABLE sec.default_priv_demo;

ALTER DEFAULT PRIVILEGES IN SCHEMA sec
    REVOKE SELECT ON TABLES FROM sec_report;
```

输出：

```text
ALTER DEFAULT PRIVILEGES
CREATE TABLE
 report_can_select_default
---------------------------
 t
(1 row)

DROP TABLE
ALTER DEFAULT PRIVILEGES
```

注意：

- 上面的语句影响的是**当前执行者（root）在 `sec` 模式中以后创建的表**。如果另一个角色创建表，需要那个角色自己执行，或者由超级用户用 `ALTER DEFAULT PRIVILEGES FOR ROLE ...` 指定。
- 默认权限只影响未来对象，已经创建的表需要显式 `GRANT`。
- 可以用 `\ddp` 在 `psql` 中查看默认权限设置。
- 撤销全局默认权限（例如 `ALTER DEFAULT PRIVILEGES REVOKE EXECUTE ON FUNCTIONS FROM PUBLIC`）只能由超级用户执行，且会影响所有模式；按模式撤销只能针对该模式下新增的默认权限。

### 19.3.8 所有权、`DROP OWNED BY` 与清理权限

对象所有者默认拥有全部权限，也可以把所有权转给其他角色：

```sql
ALTER TABLE sec.projects OWNER TO sec_app;
ALTER TABLE sec.projects OWNER TO root;
-- 修改所有者会重建 ACL，之前的显式授权可能被清除，需要重新确认
GRANT SELECT, INSERT, UPDATE, DELETE ON sec.projects TO sec_app;
```

删除角色前，必须先处理该角色拥有的对象和它获得的权限，否则 `DROP ROLE` 会报错。常用做法：

```sql
BEGIN;
DROP OWNED BY sec_report;
DROP ROLE sec_report;
ROLLBACK;
```

`DROP OWNED BY` 会删除该角色拥有的对象，并撤销该角色在其他对象上的权限。注意：它会**删除对象**，执行前务必确认角色没有拥有重要对象。更稳妥的做法是先 `REASSIGN OWNED BY old_role TO new_role` 转移所有权，再撤销权限并删除角色。

---

## 19.4 行级安全（RLS）：让同一张表按租户隔离

### 19.4.1 为什么需要 RLS

假设有一个 SaaS 协作工具，`projects` 表同时存放多个租户的项目。应用查询时写：

```sql
SELECT * FROM sec.projects WHERE tenant_id = 1;
```

这依赖应用**永远记得**加 `WHERE tenant_id = ...`。一旦某个接口漏写条件、某个报表 SQL 直接查全表、或者某个新同事写了 `SELECT *`，就会发生跨租户数据泄漏。

行级安全（Row-Level Security，RLS）把“哪些行对当前角色可见/可写”下沉到数据库：

- 即使应用忘了加 `WHERE`，数据库也会按策略过滤；
- 即使有人直接连接数据库执行查询，也受同一套策略约束；
- 策略可以按角色、按命令（SELECT/INSERT/UPDATE/DELETE）分别定义；
- 可以与列权限、视图、`SECURITY DEFINER` 函数组合使用。

但 RLS 不是“开了就安全”：

- 表所有者默认**绕过** RLS；
- 超级用户和拥有 `BYPASSRLS` 属性的角色**始终绕过**；
- 没有策略时，启用 RLS 的表默认拒绝所有行；
- `TRUNCATE`、`REFERENCES` 不受 RLS 约束；
- `COPY FROM` 不支持对启用了 RLS 的表直接导入；
- 视图默认按**视图所有者**的权限执行，可能绕过基表 RLS；
- 策略写错、忘记设置租户变量、或者 `SECURITY DEFINER` 函数越权，都会让 RLS 形同虚设。

### 19.4.2 启用 RLS 与租户策略

先启用 RLS：

```sql
ALTER TABLE sec.projects ENABLE ROW LEVEL SECURITY;
```

然后创建一个对 `sec_app` 生效的策略。我们用自定义 GUC `app.tenant_id` 保存当前请求的租户 ID：

```sql
CREATE POLICY sec_projects_tenant ON sec.projects
    FOR ALL TO sec_app
    USING (tenant_id = NULLIF(current_setting('app.tenant_id', true), '')::int)
    WITH CHECK (tenant_id = NULLIF(current_setting('app.tenant_id', true), '')::int);
```

这里几个关键点：

- `FOR ALL`：适用于 SELECT、INSERT、UPDATE、DELETE；
- `TO sec_app`：只对 `sec_app` 角色（以及继承它的成员）生效；
- `USING`：控制已有行对 SELECT/UPDATE/DELETE 是否可见；
- `WITH CHECK`：控制 INSERT 的新行、UPDATE 后的新行是否允许写入；
- `current_setting('app.tenant_id', true)`：第二个参数 `true` 表示变量未设置时返回 `NULL`，而不是报错；
- `NULLIF(..., '')`：把空字符串也转成 `NULL`，避免 `''::int` 报错；
- `::int`：把文本 GUC 转成整数，和 `tenant_id` 类型匹配。

查看策略和表的 RLS 状态：

```sql
SELECT policyname, permissive, roles, cmd, qual, with_check
FROM pg_policies
WHERE schemaname = 'sec' AND tablename = 'projects';

SELECT relname, relrowsecurity, relforcerowsecurity
FROM pg_class
WHERE oid = 'sec.projects'::regclass;
```

输出：

```text
     policyname      | permissive |   roles   | cmd |                                          qual                                           |                                       with_check
---------------------+------------+-----------+-----+-----------------------------------------------------------------------------------------+-----------------------------------------------------------------------------------------
 sec_projects_tenant | PERMISSIVE | {sec_app} | ALL | (tenant_id = (NULLIF(current_setting('app.tenant_id'::text, true), ''::text))::integer) | (tenant_id = (NULLIF(current_setting('app.tenant_id'::text, true), ''::text))::integer)
(1 row)

 relname  | relrowsecurity | relforcerowsecurity
----------+----------------+---------------------
 projects | t              | f
(1 row)
```

### 19.4.3 验证租户隔离

以租户 1 的用户 `sec_alice` 身份查询：

```sql
SET ROLE sec_alice;
SET app.tenant_id = '1';

SELECT project_id, tenant_id, name, budget
FROM sec.projects
ORDER BY project_id;
```

输出：

```text
 project_id | tenant_id | name  |  budget
------------+-----------+-------+----------
          1 |         1 | Alpha | 10000.00
          2 |         1 | Beta  | 20000.00
(2 rows)
```

尝试插入一个属于租户 2 的项目：

```sql
INSERT INTO sec.projects (project_id, tenant_id, name, budget)
VALUES (5, 2, 'Hack', 1);
```

输出：

```text
ERROR:  new row violates row-level security policy for table "projects"
```

再插入属于租户 1 的项目，并测试更新：

```sql
INSERT INTO sec.projects (project_id, tenant_id, name, budget)
VALUES (5, 1, 'Epsilon', 15000);

UPDATE sec.projects SET name = 'Epsilon Updated' WHERE project_id = 5;

UPDATE sec.projects SET name = 'Hijack' WHERE project_id = 3;

SELECT project_id, tenant_id, name, budget
FROM sec.projects
ORDER BY project_id;
```

输出：

```text
INSERT 0 1
UPDATE 1
UPDATE 0
 project_id | tenant_id |      name       |  budget
------------+-----------+-----------------+----------
          1 |         1 | Alpha           | 10000.00
          2 |         1 | Beta            | 20000.00
          5 |         1 | Epsilon Updated | 15000.00
(3 rows)
```

注意 `UPDATE ... WHERE project_id = 3` 的结果是 `UPDATE 0`：项目 3 属于租户 2，在租户 1 的 `USING` 策略下不可见，所以更新不到。RLS 不只是“查询过滤”，它也会阻止通过 `UPDATE`/`DELETE` 触达不可见的行。

切换到租户 2：

```sql
SET app.tenant_id = '2';

SELECT project_id, tenant_id, name, budget
FROM sec.projects
ORDER BY project_id;
```

输出：

```text
 project_id | tenant_id | name  |  budget
------------+-----------+-------+----------
          3 |         2 | Gamma | 30000.00
          4 |         2 | Delta | 40000.00
(2 rows)
```

如果没有设置 `app.tenant_id`：

```sql
RESET app.tenant_id;
SELECT count(*) AS visible_rows FROM sec.projects;
```

输出：

```text
 visible_rows
--------------
            0
(1 row)
```

这是 RLS 的一个重要安全性质：**默认拒绝**。如果应用忘记设置租户变量，查询返回 0 行，而不是把所有租户的数据都暴露出来。

最后切回超级用户（表所有者）查看：

```sql
RESET ROLE;
SELECT count(*) AS owner_rows FROM sec.projects;
```

输出：

```text
 owner_rows
------------
          5
(1 row)
```

表所有者 `root` 是超级用户，绕过 RLS，所以能看到 5 行（包括刚才插入的 id=5）。

### 19.4.4 PERMISSIVE 与 RESTRICTIVE 策略

多个 PERMISSIVE 策略之间用 `OR` 合并：只要满足任意一个就放行。RESTRICTIVE 策略用 `AND` 合并：必须同时满足所有 RESTRICTIVE 策略。一个常见的坑是：**只有 RESTRICTIVE 策略而没有 PERMISSIVE 策略时，仍然无法访问任何行**，因为默认没有放行策略。

下面添加一个限制性策略：预算超过 15000 的项目对 `sec_app` 不可见：

```sql
CREATE POLICY sec_projects_budget_cap ON sec.projects
    AS RESTRICTIVE FOR SELECT TO sec_app
    USING (budget <= 15000);

SET ROLE sec_alice;
SET app.tenant_id = '1';
SELECT project_id, name, budget FROM sec.projects ORDER BY project_id;

SET app.tenant_id = '2';
SELECT count(*) AS tenant2_visible FROM sec.projects;

RESET app.tenant_id;
RESET ROLE;
DROP POLICY sec_projects_budget_cap ON sec.projects;
```

输出：

```text
CREATE POLICY
SET
SET
 project_id |      name       |  budget
------------+-----------------+----------
          1 | Alpha           | 10000.00
          5 | Epsilon Updated | 15000.00
(2 rows)

SET
 tenant2_visible
-----------------
               0
(1 row)

RESET
RESET
DROP POLICY
```

租户 1 的 `Beta`（20000）被 RESTRICTIVE 策略过滤，只剩 `Alpha` 和 `Epsilon Updated`；租户 2 的 `Gamma`、`Delta` 都超过 15000，所以可见 0 行。

### 19.4.5 表所有者与 `FORCE ROW LEVEL SECURITY`

默认情况下，表所有者不受 RLS 限制。为了验证这一点，先把 `projects` 的所有者临时改成 `sec_app`：

```sql
ALTER TABLE sec.projects OWNER TO sec_app;

SET ROLE sec_app;
SET app.tenant_id = '1';
SELECT count(*) AS owner_without_force FROM sec.projects;
RESET app.tenant_id;
RESET ROLE;
```

输出：

```text
ALTER TABLE
SET
SET
 owner_without_force
---------------------
                   5
(1 row)

RESET
RESET
```

虽然 `sec_app` 不是超级用户，但它是表所有者，仍然绕过 RLS，看到全部 5 行。现在启用 `FORCE ROW LEVEL SECURITY`：

```sql
ALTER TABLE sec.projects FORCE ROW LEVEL SECURITY;

SELECT relrowsecurity, relforcerowsecurity
FROM pg_class
WHERE oid = 'sec.projects'::regclass;

SET ROLE sec_app;
SET app.tenant_id = '1';
SELECT count(*) AS owner_with_force FROM sec.projects;
RESET app.tenant_id;
RESET ROLE;

ALTER TABLE sec.projects NO FORCE ROW LEVEL SECURITY;
ALTER TABLE sec.projects OWNER TO root;
GRANT SELECT, INSERT, UPDATE, DELETE ON sec.projects TO sec_app;
```

输出：

```text
ALTER TABLE
 relrowsecurity | relforcerowsecurity
----------------+---------------------
 t              | t
(1 row)

SET
SET
 owner_with_force
------------------
                3
(1 row)

RESET
RESET
ALTER TABLE
ALTER TABLE
GRANT
```

启用 `FORCE` 后，即使 `sec_app` 是表所有者，也只能看到租户 1 的 3 行（Alpha、Beta、Epsilon Updated）。随后我们关闭 `FORCE`，把所有者恢复为 `root`，并重新授予 `sec_app` 对 `sec.projects` 的读写权限（修改所有者会重建 ACL，原授权可能被清除）。

> **生产建议**
>
> - 如果应用角色就是表所有者，RLS 默认会被绕过；要么让应用使用非所有者角色，要么启用 `FORCE ROW LEVEL SECURITY`。
> - 不要让应用角色拥有 `SUPERUSER` 或 `BYPASSRLS`。
> - `FORCE` 不能限制超级用户和 `BYPASSRLS` 角色；真正的跨租户访问应由独立的、受审计的管理角色完成。

### 19.4.6 RLS 的边界与注意事项

| 场景 | RLS 是否生效 | 说明 |
| --- | --- | --- |
| `SELECT` / `INSERT` / `UPDATE` / `DELETE` | 是 | 按策略和命令类型检查 |
| `TRUNCATE` | 否 | 只受 `TRUNCATE` 权限控制，可一次清空所有行 |
| `REFERENCES` 外键检查 | 否 | 引用完整性检查绕过 RLS |
| `COPY table TO` | 是（SELECT 策略） | 只导出可见行 |
| `COPY table FROM` | 不支持 | 对启用了 RLS 的表直接 `COPY FROM` 会失败，应改用 `INSERT` |
| `RETURNING` | 是 | 需要相应 SELECT 策略，否则可能看不到返回行 |
| `ON CONFLICT DO SELECT/UPDATE` | 是 | 需要 SELECT 策略来定位冲突行，具体以官方文档为准 |
| `MERGE` | 是 | 需要相应 SELECT/INSERT/UPDATE/DELETE 策略 |
| `row_security = off` | 会报错 | 非绕过角色若策略会过滤行，关闭 row_security 可能导致错误 |
| 超级用户 / `BYPASSRLS` | 否 | 始终绕过 RLS |
| 表所有者 | 默认绕过 | 需要 `FORCE ROW LEVEL SECURITY` 才受限 |

实践建议：

- 在租户列上建立索引，例如 `CREATE INDEX ON sec.projects (tenant_id);`；策略里的 `current_setting` 是稳定函数，不会阻止索引使用，但条件必须能匹配索引。
- 避免在策略中调用易变函数或执行子查询；它们会增加每行计算成本，并可能带来安全漏洞。
- 不要把 `app.tenant_id` 当作“认证信息”的唯一来源：它应由受信任的连接池/应用中间件在事务开始时设置，并且不能被终端用户任意指定。
- 连接池中务必在事务结束后 `RESET app.tenant_id` 或使用 `SET LOCAL`，避免变量泄漏到下一个请求。
- 对租户表的所有访问路径（视图、函数、触发器、报表账号）做统一审查。

---

## 19.5 列级权限与视图安全

### 19.5.1 列级权限的适用场景

列级权限适合以下情况：

- 同一张表里有敏感列（工资、身份证号、手机号），大部分用户只需要非敏感列；
- 只读报表账号需要读取部分列，但不能读取敏感列；
- 临时外包/审计账号需要最小化可见列。

但列级权限有局限：

- 它只控制列，不控制行；用户仍可能看到所有行的非敏感列；
- `SELECT *` 会因为缺少某列权限而失败；
- 应用可能通过其他列推断敏感信息；
- 视图、函数、`COPY`、`SECURITY DEFINER` 可能绕过或改变列权限的效果；
- 复杂的列级授权难以维护，通常更适合“敏感列拆表”或“视图 + 最小权限角色”。

### 19.5.2 视图默认以所有者权限执行

PostgreSQL 的普通视图在查询时，会以**视图所有者**的权限访问基表（类似 `SECURITY DEFINER` 的效果）。这带来一个常见风险：如果视图所有者是超级用户或表所有者，而视图没有开启 `security_invoker`，那么被授予视图 `SELECT` 权限的用户可能看到基表 RLS 之外的数据。

创建三个视图对比：

```sql
CREATE VIEW sec.v_projects_default AS
    SELECT project_id, tenant_id, name FROM sec.projects;

CREATE VIEW sec.v_projects_invoker WITH (security_invoker = true) AS
    SELECT project_id, tenant_id, name FROM sec.projects;

CREATE VIEW sec.v_projects_safe WITH (security_invoker = true, security_barrier = true) AS
    SELECT project_id, tenant_id, name FROM sec.projects;

GRANT SELECT ON sec.v_projects_default, sec.v_projects_invoker, sec.v_projects_safe TO sec_app;
```

查看视图选项：

```sql
SELECT c.relname, c.reloptions
FROM pg_class c
JOIN pg_namespace n ON n.oid = c.relnamespace
WHERE n.nspname = 'sec' AND c.relname LIKE 'v_projects_%'
ORDER BY c.relname;
```

输出：

```text
      relname       |                  reloptions
--------------------+-----------------------------------------------
 v_projects_default |
 v_projects_invoker | {security_invoker=true}
 v_projects_safe    | {security_invoker=true,security_barrier=true}
(3 rows)
```

作为租户 1 的 `sec_alice` 查询：

```sql
SET ROLE sec_alice;
SET app.tenant_id = '1';

SELECT count(*) AS default_view_rows FROM sec.v_projects_default;
SELECT count(*) AS invoker_view_rows FROM sec.v_projects_invoker;
SELECT project_id, tenant_id, name FROM sec.v_projects_safe ORDER BY project_id;

RESET app.tenant_id;
RESET ROLE;
```

输出：

```text
SET
SET
 default_view_rows
-------------------
                 5
(1 row)

 invoker_view_rows
-------------------
                 3
(1 row)

 project_id | tenant_id |      name
------------+-----------+-----------------
          1 |         1 | Alpha
          2 |         1 | Beta
          5 |         1 | Epsilon Updated
(3 rows)

RESET
RESET
```

解释：

- `v_projects_default` 没有 `security_invoker`，按视图所有者 `root` 的权限执行；`root` 是超级用户，绕过 RLS，所以返回 5 行，**发生了跨租户泄漏**。
- `v_projects_invoker` 开启 `security_invoker = true`，按调用者 `sec_alice` 的权限执行，RLS 生效，只返回租户 1 的 3 行。
- `v_projects_safe` 同时开启 `security_barrier`，用于防止某些通过视图下推执行的侧信道攻击；它仍然按调用者权限执行，所以同样返回 3 行。

> **版本提示**：`security_invoker` 视图选项自 PostgreSQL 15 起支持。更早的版本需要其他设计（例如为视图使用最小权限所有者、避免在视图中暴露基表），升级前请核对官方文档。

### 19.5.3 视图安全建议

1. **优先使用 `security_invoker = true`**：让视图查询按调用者权限执行，避免视图所有者意外绕过 RLS。
2. **视图所有者使用最小权限角色**：如果必须使用默认所有者语义，不要让视图所有者为超级用户。
3. **`security_barrier` 不是权限控制**：它主要防止优化器把不安全的条件下推到视图内部，不能替代 `security_invoker` 和 RLS。
4. **列级权限 + 视图**：如果视图只选择非敏感列，并授予用户视图 `SELECT`，用户不需要基表权限；但要确认视图定义没有暴露敏感列，且视图没有 `SELECT *` 之类的隐患。
5. **定期审查视图定义**：`pg_get_viewdef` 和 `pg_views` 可以帮助审计。
6. **避免在视图中使用 `SECURITY DEFINER` 函数**：函数自身的权限和 `search_path` 需要单独审查。
7. **撤销 PUBLIC 的默认权限**：新函数默认可能对 PUBLIC 可执行；确认不需要时执行 `REVOKE EXECUTE ON FUNCTION ... FROM PUBLIC`。

---

## 19.6 `SECURITY DEFINER` 函数与 `search_path`

### 19.6.1 `SECURITY INVOKER` 与 `SECURITY DEFINER`

PostgreSQL 函数默认是 `SECURITY INVOKER`：函数体内的 SQL 以**调用者**权限执行。`SECURITY DEFINER` 则让函数以**函数所有者**权限执行。它常用于：

- 让用户只能通过受控函数访问某些表，而不直接授予表权限；
- 在函数内部执行审计、维护或跨表操作；
- 实现细粒度的业务规则，避免把底层表暴露给应用。

风险也很直接：如果 `SECURITY DEFINER` 函数以超级用户/高权限角色执行，而函数体没有严格限定访问对象，调用者就可能借它越权。

经典攻击是 `search_path` 劫持：函数里写了未限定模式的对象名，例如 `SELECT * FROM projects`；攻击者在自己的 schema 中创建一个同名表或函数，并让 `search_path` 优先搜索自己的 schema，函数执行时就会访问攻击者的对象，或者调用攻击者的函数。

### 19.6.2 不安全的 `SECURITY DEFINER` 函数示例

先创建一个“坏”函数：它属于超级用户 `root`，且函数体里用 `sec.projects` 全限定名查询，但**没有限制函数执行权限**，也没有固定 `search_path`。为了演示越权，这个函数直接按传入的 `tenant_id` 返回预算总额：

```sql
CREATE FUNCTION sec.get_tenant_budget_unsafe(p_tenant int) RETURNS numeric
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = pg_catalog, public AS $$
    SELECT COALESCE(sum(budget), 0)
    FROM sec.projects
    WHERE tenant_id = p_tenant
$$;

REVOKE ALL ON FUNCTION sec.get_tenant_budget_unsafe(int) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION sec.get_tenant_budget_unsafe(int) TO sec_app;
```

再创建一个“好”函数：它显式按 `app.tenant_id` 过滤，不信任调用者传入的租户参数：

```sql
CREATE FUNCTION sec.my_tenant_project_count() RETURNS bigint
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = pg_catalog, public AS $$
    SELECT count(*)
    FROM sec.projects
    WHERE tenant_id = NULLIF(current_setting('app.tenant_id', true), '')::int
$$;

REVOKE ALL ON FUNCTION sec.my_tenant_project_count() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION sec.my_tenant_project_count() TO sec_app;
```

查看函数的 `SECURITY DEFINER` 标记和固定 `search_path`：

```sql
SELECT proname, prosecdef, provolatile, proconfig
FROM pg_proc
WHERE pronamespace = 'sec'::regnamespace
ORDER BY proname;
```

输出：

```text
         proname          | prosecdef | provolatile |             proconfig
--------------------------+-----------+-------------+-----------------------------------
 get_tenant_budget_unsafe | t         | s           | {"search_path=pg_catalog, public"}
 my_tenant_project_count  | t         | s           | {"search_path=pg_catalog, public"}
(2 rows)
```

作为租户 1 的 `sec_alice` 调用：

```sql
SET ROLE sec_alice;
SET app.tenant_id = '1';

SELECT sec.my_tenant_project_count() AS my_projects;
SELECT sec.get_tenant_budget_unsafe(2) AS tenant2_budget_leaked;

RESET app.tenant_id;
SELECT sec.my_tenant_project_count() AS no_tenant_projects;
RESET ROLE;
```

输出：

```text
SET
SET
 my_projects
-------------
           3
(1 row)

 tenant2_budget_leaked
-----------------------
              70000.00
(1 row)

RESET
 no_tenant_projects
--------------------
                  0
(1 row)

RESET
```

解释：

- `get_tenant_budget_unsafe(2)` 以函数所有者 `root`（超级用户）权限执行，绕过 RLS，返回租户 2 的预算总和 `70000.00`；租户 1 的用户借这个函数越权读到了租户 2 的数据。
- `my_tenant_project_count()` 虽然也是 `SECURITY DEFINER`，但函数体显式使用 `current_setting('app.tenant_id')` 过滤，所以租户 1 只得到 3；没有设置租户变量时得到 0。
- 两个函数都执行了 `REVOKE ALL ... FROM PUBLIC`，只授权给 `sec_app`，避免任意数据库角色都能调用。
- 在真实系统中，`SECURITY DEFINER` 函数的所有者也应当是**最小权限角色**，不要用超级用户；如果必须绕过 RLS，应明确记录原因并审计。

> **更安全的写法**
>
> 1. 函数体中的表、函数、操作符尽量使用**模式限定名**（如 `sec.projects`）。
> 2. 使用 `SET search_path = pg_catalog, public`（或更严格的值），不要依赖调用者的 `search_path`。
> 3. 撤销 `PUBLIC` 的执行权限，只授予需要的角色。
> 4. 不要把用户可控的参数直接拼进 SQL；使用参数绑定。
> 5. 函数所有者使用最小权限角色；确需高权限时，把函数放在受限 schema 中并审计。
> 6. 在数据库层面限制普通用户在 `public` 模式创建对象（`REVOKE CREATE ON SCHEMA public FROM PUBLIC;`），减少对象劫持面。

### 19.6.3 审计触发器：用 `SECURITY DEFINER` 记录变更

审计触发器是一个典型的 `SECURITY DEFINER` 场景：应用角色只有业务表的增删改查权限，没有审计表的写入权限；触发器函数以所有者权限把变更写入 `sec.audit_log`。

```sql
CREATE FUNCTION sec.audit_projects_fn() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, public AS $$
DECLARE
    v_actor text;
BEGIN
    v_actor := COALESCE(NULLIF(current_setting('role', true), 'none'), session_user);

    INSERT INTO sec.audit_log (actor, action, detail)
    VALUES (
        v_actor,
        TG_OP,
        jsonb_build_object(
            'project_id', COALESCE(NEW.project_id, OLD.project_id),
            'tenant_id', COALESCE(NEW.tenant_id, OLD.tenant_id),
            'old_name', OLD.name,
            'new_name', NEW.name
        )
    );

    RETURN COALESCE(NEW, OLD);
END;
$$;

CREATE TRIGGER trg_projects_audit
AFTER INSERT OR UPDATE OR DELETE ON sec.projects
FOR EACH ROW EXECUTE FUNCTION sec.audit_projects_fn();
```

作为租户 1 的 `sec_alice` 对一个项目做插入、更新、删除：

```sql
SET ROLE sec_alice;
SET app.tenant_id = '1';

INSERT INTO sec.projects (project_id, tenant_id, name, budget)
VALUES (6, 1, 'Zeta', 12000);

UPDATE sec.projects SET name = 'Zeta Updated' WHERE project_id = 6;

DELETE FROM sec.projects WHERE project_id = 6;

RESET app.tenant_id;
RESET ROLE;

SELECT log_id, actor, action, detail->>'project_id' AS project_id,
       detail->>'old_name' AS old_name, detail->>'new_name' AS new_name
FROM sec.audit_log
ORDER BY log_id;
```

输出：

```text
SET
SET
INSERT 0 1
UPDATE 1
DELETE 1
RESET
RESET
 log_id |   actor   | action | project_id |   old_name   |   new_name
--------+-----------+--------+------------+--------------+--------------
      1 | sec_alice | INSERT | 6          |              | Zeta
      2 | sec_alice | UPDATE | 6          | Zeta         | Zeta Updated
      3 | sec_alice | DELETE | 6          | Zeta Updated |
(3 rows)
```

细节说明：

- `current_setting('role', true)` 在 `SET ROLE sec_alice` 后返回 `sec_alice`；如果没有 `SET ROLE`，返回 `none`，此时回退到 `session_user`。在真实登录场景中，`session_user` 就是登录用户名。
- `TG_OP` 是触发器操作类型（`INSERT`/`UPDATE`/`DELETE`）；`OLD` 在 INSERT 中为 NULL，`NEW` 在 DELETE 中为 NULL，所以用 `COALESCE` 取值。
- `audit_log` 的 `detail` 使用 `jsonb`，便于查询和扩展字段。
- 触发器函数是 `SECURITY DEFINER`，`sec_app` 不需要 `INSERT` 权限到 `audit_log`，降低业务角色篡改审计表的可能性；但仍要防止业务角色直接更新/删除审计表（不授予相应权限）。
- 审计表本身应设置严格的权限：只允许审计/监控角色 `SELECT`，禁止普通应用 `UPDATE`/`DELETE`；对高安全要求场景，考虑独立审计 schema、只追加表、WAL/流复制归档或外部审计系统。

### 19.6.4 `SECURITY DEFINER` 检查清单

- [ ] 函数是否真的需要 `SECURITY DEFINER`？能改成 `SECURITY INVOKER` 吗？
- [ ] 函数所有者是否是最小权限角色，而不是超级用户？
- [ ] 是否设置了固定 `search_path`（例如 `pg_catalog, public`）？
- [ ] 函数体内是否对关键对象使用模式限定名？
- [ ] 是否 `REVOKE ALL ... FROM PUBLIC` 并只 `GRANT EXECUTE` 给需要的角色？
- [ ] 函数是否使用参数绑定，避免动态 SQL 注入？
- [ ] 函数是否显式检查租户/用户身份，而不是信任调用者传入的任意 ID？
- [ ] 是否有审计日志或调用监控？

---

## 19.7 审计、日志与监控

### 19.7.1 审计日志表设计

一个最小可用的审计表通常包含：

| 字段 | 作用 |
| --- | --- |
| `log_id` | 自增主键 |
| `occurred_at` | 发生时间（`timestamptz`） |
| `actor` | 谁执行的操作 |
| `action` | 操作类型（INSERT/UPDATE/DELETE/LOGIN 等） |
| `detail` | JSONB 详情，便于扩展 |
| 可选：`request_id`、`tenant_id`、`ip`、`user_agent` | 关联请求和租户 |

本章的 `sec.audit_log` 已包含前五个字段，触发器示例见 19.6.3。

审计设计要点：

- **谁**：`session_user`、`current_user`、`current_setting('role')`、应用传入的 `request_id`；
- **什么时候**：`clock_timestamp()` 或 `now()`；注意事务中的 `now()` 是事务开始时间；
- **做了什么**：操作类型、表名、旧值/新值、主键；
- **结果**：成功/失败（失败可以在应用层或审计触发器外记录）；
- **防篡改**：应用角色没有审计表的 UPDATE/DELETE 权限；审计表放在独立 schema；必要时使用只追加权限、触发器阻止修改、或外部日志系统；
- **性能**：高写入量表不要每个字段都做审计；只记录关键业务表或敏感列；批量导入可能产生大量审计行，考虑异步或分区；
- **合规**：确定保留期限、脱敏策略、访问审计日志的权限和审计日志本身的备份。

### 19.7.2 日志配置

查看当前日志相关参数：

```sql
SHOW log_statement;
SHOW log_connections;
SHOW log_disconnections;
SHOW log_line_prefix;
SHOW log_min_duration_statement;
```

本机测试输出：

```text
 log_statement
---------------
 none
(1 row)

 log_connections
-----------------
 
(1 row)

 log_disconnections
--------------------
 off
(1 row)

 log_line_prefix
-----------------
 %m [%p]
(1 row)

 log_min_duration_statement
---------------------------
 -1
(1 row)
```

> **版本提示**：本机 PostgreSQL 19 的 `log_connections` 默认显示为空字符串（表示不记录连接事件）；该参数在不同版本或配置下可能不同，并且只能在服务器配置文件中设置（连接建立后不能通过 `SET` 修改），具体取值以官方文档为准。

常用参数：

| 参数 | 作用 | 建议 |
| --- | --- | --- |
| `log_connections` | 记录连接建立 | 生产建议开启，便于审计和排错 |
| `log_disconnections` | 记录连接断开及会话时长 | 可与 `log_connections` 配合 |
| `log_statement` | `none` / `ddl` / `mod` / `all` | 生产一般 `ddl` 或按需；`all` 日志量很大，且可能记录敏感参数 |
| `log_min_duration_statement` | 记录超过阈值的慢查询 | 例如 `500ms`，用于性能排查 |
| `log_line_prefix` | 日志行前缀 | 至少包含时间、进程号、用户、数据库、客户端地址，便于关联 |
| `log_lock_waits` | 记录锁等待超时 | 排查锁问题 |
| `log_checkpoints` | 记录检查点 | 运维分析 |
| `log_temp_files` | 记录临时文件 | 发现大排序/哈希溢出 |
| `log_error_verbosity` | 错误详细程度 | 按需调整 |

修改配置的方式：

```sql
-- 仅当前会话（测试用）
SET log_statement = 'ddl';

-- 持久化到 postgresql.auto.conf（需要超级用户/ALTER SYSTEM 权限）
ALTER SYSTEM SET log_statement = 'ddl';
SELECT pg_reload_conf();

-- 演示后恢复，避免影响后续实验和集群配置
ALTER SYSTEM RESET log_statement;
SELECT pg_reload_conf();
```

> **安全提醒**
>
> - `log_statement = 'all'` 可能把密码、令牌、个人数据写进日志；不要长期开启。
> - 日志文件要限制访问权限，并纳入日志轮转和保留策略。
> - 不要把日志写到所有用户可读的位置；PostgreSQL 日志目录权限由操作系统和 `logging_collector` 管理。
> - 如果使用 `pgaudit` 等扩展，需单独安装和配置，并评估性能开销。

### 19.7.3 监控当前连接与权限相关视图

查看当前会话的 SSL 状态、连接用户和客户端地址：

```sql
SELECT a.pid, a.usename, a.application_name, a.client_addr, a.state, s.ssl
FROM pg_stat_activity a
JOIN pg_stat_ssl s ON s.pid = a.pid
WHERE a.pid = pg_backend_pid();
```

`pg_stat_activity` 可以看到连接来源、当前查询、等待事件等，但普通角色只能看到有限信息；监控角色可以使用 `pg_monitor`。查看 `pg_hba_file_rules` 中的错误：

```sql
SELECT line_number, type, database, user_name, address, auth_method, error
FROM pg_hba_file_rules
WHERE error IS NOT NULL;
```

如果结果为空，说明当前解析到的规则没有语法错误（不代表规则策略本身合理）。定期检查：

- 是否有不该出现的 `trust` 规则；
- 是否有 `0.0.0.0/0` 的宽泛放行；
- 是否有过期的临时账号、未使用的角色、过大的权限；
- 超级用户和 `BYPASSRLS` 角色是否被滥用；
- 审计日志是否持续写入、是否有人尝试修改。

### 19.7.4 常见安全反模式

| 反模式 | 风险 | 改进 |
| --- | --- | --- |
| 生产环境使用 `trust` | 任何人可冒充任意用户 | 使用 `scram-sha-256`/证书，限制来源 |
| 应用使用超级用户连接 | 任何 SQL 注入/漏洞都可能控制整个库 | 应用使用最小权限角色 |
| 把所有权限授予 `PUBLIC` | 所有角色都获得权限 | 撤销 `PUBLIC` 不需要的权限 |
| 依赖 `SELECT *` + 列权限 | 添加新列后权限变化、查询失败 | 显式列名，视图隔离 |
| 视图所有者是超级用户且无 `security_invoker` | 绕过基表 RLS/列权限 | 使用 `security_invoker=true` 或最小权限所有者 |
| `SECURITY DEFINER` 函数不设 `search_path` | 对象劫持 | 固定 `search_path`、模式限定名、撤销 PUBLIC |
| 只靠应用层 `WHERE tenant_id` | 漏条件就跨租户泄漏 | RLS + 强制测试 |
| RLS 表所有者就是应用角色 | 默认绕过 RLS | 非所有者角色或 `FORCE ROW LEVEL SECURITY` |
| 密码写入脚本/日志 | 凭据泄漏 | 密钥管理、`\password`、日志脱敏 |
| 审计表可被应用修改 | 攻击者抹除痕迹 | 最小权限、独立 schema、外部日志 |


---

## 19.8 加密、备份与安全运维

### 19.8.1 传输加密与存储加密

数据库安全中的“加密”至少分两层：

| 层次 | 保护对象 | PostgreSQL 相关手段 |
| --- | --- | --- |
| 传输加密 | 客户端到服务器之间的网络流量 | `ssl = on`、`hostssl`、客户端 `sslmode=verify-full` |
| 存储加密 | 数据文件、WAL、备份文件 | 操作系统/云盘加密、备份加密、应用层字段加密 |
| 密码存储 | 数据库角色密码 | SCRAM-SHA-256 校验子，禁止明文保存 |
| 敏感字段 | 身份证号、手机号、支付信息 | 应用层加密、`pgcrypto`、脱敏视图/列权限 |

传输加密不能替代存储加密，存储加密也不能替代访问控制。生产环境常见的组合是：

- 云盘/文件系统级加密（LUKS、云厂商 KMS 加密卷）；
- PostgreSQL 开启 TLS，客户端使用 `sslmode=verify-full`；
- 备份文件加密并限制访问；
- 高敏感字段在应用层加密后再写入数据库，或使用 `pgcrypto` 等扩展；
- 数据库角色密码使用 SCRAM-SHA-256，应用凭据放在密钥管理系统中。

### 19.8.2 凭据管理

不要把数据库密码写进：

- Git 仓库、Dockerfile、Helm values、前端代码；
- 日志、错误消息、审计 detail；
- 明文配置文件且权限过宽的文件。

推荐做法：

- 使用密钥管理服务（Vault、AWS Secrets Manager、Kubernetes Secret 等）或受控的配置管理系统；
- 不同环境使用不同账号和密码；
- 为每个应用/服务使用独立角色，便于审计和吊销；
- 定期轮换密码；人员离职或凭据泄露时立即轮换；
- 使用 `psql` 的 `\password` 命令设置密码，避免密码进入 shell history；
- 客户端连接串中的密码使用环境变量或 `.pgpass`（权限 `0600`），不要把密码放在命令行参数里（可能出现在进程列表和 shell history）。

在 PostgreSQL 内部修改密码：

```sql
-- 交互式 psql 中推荐：
-- \password sec_password_demo

-- 也可以在受控脚本中执行（密码应由密钥管理系统注入）：
ALTER ROLE sec_password_demo PASSWORD 'REPLACE_WITH_NEW_STRONG_PASSWORD';
```

### 19.8.3 备份与恢复安全

备份文件通常包含整个数据库的数据，必须像数据库本身一样保护：

- 备份文件加密（传输加密和静态加密）；
- 限制备份目录和对象存储的访问权限；
- 备份账号只拥有备份所需的最小权限；
- 定期做恢复演练，确认备份可用且恢复后的权限/RLS 仍然正确；
- 不要把 `pg_dump` 输出直接发到公共聊天群或未加密的网盘；
- 注意 `pg_dump` 默认可能包含角色密码校验子（取决于选项），敏感环境应评估是否排除或脱敏；
- 逻辑备份中的 `SECURITY DEFINER` 函数、RLS 策略、ACL 需要一并审查，恢复后确认没有被意外放宽。

### 19.8.4 最小权限运维

运维账号也需要最小权限：

- 日常监控使用 `pg_monitor`，不要用超级用户；
- 维护操作使用 `pg_maintain`（PG17+）或专用维护角色，按需授予；
- 数据库管理员使用个人账号，操作留痕，不共享 `postgres` 超级用户；
- 保留“破窗”超级用户账号，但离线保存凭据、严格审计；
- 限制 `COPY ... FROM PROGRAM`、`COPY ... TO PROGRAM`、`pg_read_server_files`、`pg_write_server_files`、`pg_execute_server_program` 等能力；
- 定期检查 `pg_hba.conf`、角色属性、扩展、函数权限和 RLS 状态；
- 及时安装安全更新，关注 PostgreSQL 官方安全公告。

### 19.8.5 安全检查查询

下面这组查询适合放进定期巡检脚本。

列出超级用户、`CREATEROLE`、`BYPASSRLS` 等高风险角色：

```sql
SELECT rolname, rolsuper, rolcreaterole, rolcreatedb, rolreplication, rolbypassrls
FROM pg_roles
WHERE rolsuper OR rolcreaterole OR rolbypassrls
ORDER BY rolname;
```

列出启用了 RLS 的表和没有启用 RLS 的业务表：

```sql
SELECT n.nspname, c.relname, c.relrowsecurity, c.relforcerowsecurity
FROM pg_class c
JOIN pg_namespace n ON n.oid = c.relnamespace
WHERE c.relkind = 'r'
  AND n.nspname NOT IN ('pg_catalog', 'information_schema')
ORDER BY n.nspname, c.relname;
```

列出没有固定 `search_path` 的 `SECURITY DEFINER` 函数：

```sql
SELECT n.nspname, p.proname, p.proconfig
FROM pg_proc p
JOIN pg_namespace n ON n.oid = p.pronamespace
WHERE p.prosecdef
  AND NOT EXISTS (
      SELECT 1
      FROM unnest(COALESCE(p.proconfig, '{}'::text[])) AS cfg
      WHERE cfg LIKE 'search_path=%'
  )
ORDER BY n.nspname, p.proname;
```

检查 `pg_hba_file_rules` 中是否存在 `trust` 或宽泛的 `0.0.0.0/0`：

```sql
SELECT line_number, type, database, user_name, address, auth_method
FROM pg_hba_file_rules
WHERE error IS NULL
  AND (auth_method = 'trust' OR address = '0.0.0.0/0' OR address = '::/0')
ORDER BY line_number;
```

检查没有 `security_invoker` 的视图（需要结合视图所有者和基表 RLS 判断风险）：

```sql
SELECT n.nspname, c.relname, c.reloptions
FROM pg_class c
JOIN pg_namespace n ON n.oid = c.relnamespace
WHERE c.relkind = 'v'
  AND n.nspname NOT IN ('pg_catalog', 'information_schema')
ORDER BY n.nspname, c.relname;
```

这些查询不是“自动修复器”，而是帮助你发现需要人工复核的配置。真正的安全审计还需要结合业务、网络、备份、密钥管理和应用代码一起看。

---

## 19.9 综合实战：多租户安全加固验收

下面把本章用到的控制组合成一个可执行的验收场景。假设产品要上线一个多租户项目管理系统，验收目标：

1. 每个租户只能看到自己的项目和租户信息；
2. 应用角色 `sec_app` 只能通过 RLS 访问数据，不能绕过；
3. 敏感列 `salary` 不对 HR 只读角色开放；
4. 视图不会因为所有者权限而泄漏跨租户数据；
5. `SECURITY DEFINER` 函数有固定 `search_path`，且不暴露跨租户查询；
6. 关键表的变更写入审计日志；
7. 默认权限和 `GRANT OPTION` 不留下意外授权。

### 19.9.1 为租户表也启用 RLS

前面只对 `sec.projects` 启用了 RLS。`sec.tenants` 也可能包含敏感信息（客户名称、合同主体等），同样应该保护：

```sql
ALTER TABLE sec.tenants ENABLE ROW LEVEL SECURITY;

CREATE POLICY sec_tenants_tenant ON sec.tenants
    FOR ALL TO sec_app
    USING (tenant_id = NULLIF(current_setting('app.tenant_id', true), '')::int)
    WITH CHECK (tenant_id = NULLIF(current_setting('app.tenant_id', true), '')::int);
```

验证租户只能看到自己的租户记录：

```sql
SET ROLE sec_alice;
SET app.tenant_id = '1';
SELECT tenant_id, tenant_name FROM sec.tenants ORDER BY tenant_id;

SET app.tenant_id = '2';
SELECT tenant_id, tenant_name FROM sec.tenants ORDER BY tenant_id;

RESET app.tenant_id;
SELECT count(*) AS no_tenant_tenants FROM sec.tenants;
RESET ROLE;
```

输出：

```text
ALTER TABLE
CREATE POLICY
SET
SET
 tenant_id | tenant_name
-----------+-------------
         1 | Acme
(1 row)

SET
 tenant_id | tenant_name
-----------+-------------
         2 | Globex
(1 row)

RESET
 no_tenant_tenants
-------------------
                 0
(1 row)

RESET
```

### 19.9.2 验收查询

检查各表的 RLS 状态：

```sql
SELECT c.relname, c.relrowsecurity, c.relforcerowsecurity
FROM pg_class c
JOIN pg_namespace n ON n.oid = c.relnamespace
WHERE n.nspname = 'sec' AND c.relkind = 'r'
ORDER BY c.relname;
```

输出：

```text
  relname  | relrowsecurity | relforcerowsecurity
-----------+----------------+---------------------
 audit_log | f              | f
 projects  | t              | f
 tenants   | t              | f
 users     | f              | f
(4 rows)
```

检查 `SECURITY DEFINER` 函数的配置：

```sql
SELECT proname, prosecdef, proconfig
FROM pg_proc
WHERE pronamespace = 'sec'::regnamespace
ORDER BY proname;
```

输出：

```text
         proname          | prosecdef |             proconfig
--------------------------+-----------+-----------------------------------
 audit_projects_fn        | t         | {"search_path=pg_catalog, public"}
 get_tenant_budget_unsafe | t         | {"search_path=pg_catalog, public"}
 my_tenant_project_count  | t         | {"search_path=pg_catalog, public"}
(3 rows)
```

检查认证规则中 `trust` 的数量（本机开发集群有 6 条；生产环境应结合网络隔离评估，通常不应存在面向不可信来源的 `trust`）：

```sql
SELECT count(*) AS trust_rules
FROM pg_hba_file_rules
WHERE auth_method = 'trust' AND error IS NULL;
```

输出：

```text
 trust_rules
-------------
           6
(1 row)
```

检查审计日志：

```sql
SELECT count(*) AS audit_rows, max(log_id) AS latest_log_id
FROM sec.audit_log;

SELECT log_id, actor, action, detail->>'project_id' AS project_id
FROM sec.audit_log
ORDER BY log_id;
```

输出：

```text
 audit_rows | latest_log_id
------------+---------------
          3 |             3
(1 row)

 log_id |   actor   | action | project_id
--------+-----------+--------+------------
      1 | sec_alice | INSERT | 6
      2 | sec_alice | UPDATE | 6
      3 | sec_alice | DELETE | 6
(3 rows)
```

### 19.9.3 验收清单

| 检查项 | 验收标准 | 本章对应做法 |
| --- | --- | --- |
| 认证 | 生产不使用 `trust`；来源受限；密码使用 SCRAM 或更强方式 | `pg_hba_file_rules`、`scram-sha-256` |
| 传输 | 客户端强制 TLS 并校验证书 | `ssl=on`、`sslmode=verify-full` |
| 应用角色 | 非超级用户、无 `BYPASSRLS`、只授予必要权限 | `sec_app` |
| 对象权限 | 表/列/函数权限最小化；撤销 PUBLIC 不需要的执行权限 | `GRANT`/`REVOKE`、`has_*_privilege` |
| 默认权限 | 新对象不会自动暴露给无关角色 | `ALTER DEFAULT PRIVILEGES` |
| RLS | 租户表启用策略；应用角色不是表所有者或启用 `FORCE` | `ENABLE/FORCE ROW LEVEL SECURITY` |
| 视图 | 默认视图不会绕过 RLS；优先 `security_invoker` | `security_invoker=true` |
| 函数 | `SECURITY DEFINER` 固定 `search_path`、撤销 PUBLIC、显式校验身份 | `SET search_path`、`REVOKE` |
| 审计 | 关键变更可追溯；应用不能篡改审计表 | 审计触发器、最小权限 |
| 备份 | 加密、限权、可恢复演练 | 备份加密和恢复流程 |
| 运维 | 监控/维护使用专用角色；定期巡检 | `pg_monitor`、`pg_maintain`、巡检 SQL |

---

## 19.10 生产安全检查表

上线前建议逐项确认：

- [ ] 已关闭生产环境中的 `trust` 认证；`pg_hba.conf` 规则按最小范围配置，并有顺序审查。
- [ ] 所有 TCP 连接强制 TLS（`hostssl`），客户端使用 `sslmode=verify-full`。
- [ ] 应用连接使用独立的最小权限角色，不是超级用户，没有 `BYPASSRLS`。
- [ ] 人员账号不共享；离职/外包账号及时禁用；密码/证书有轮换流程。
- [ ] 敏感表启用 RLS；应用角色不是表所有者，或已启用 `FORCE ROW LEVEL SECURITY`。
- [ ] 租户变量（如 `app.tenant_id`）由受信任中间件设置，连接池请求结束后重置。
- [ ] 列级权限没有被 `SELECT *`、默认视图或 `SECURITY DEFINER` 函数绕过。
- [ ] 对外视图启用 `security_invoker`，视图所有者不是超级用户。
- [ ] 所有 `SECURITY DEFINER` 函数固定 `search_path`、模式限定对象、撤销 PUBLIC 执行权限。
- [ ] 审计日志覆盖关键表，应用角色不能修改/删除审计记录；日志有保留和备份策略。
- [ ] `log_statement` 不长期使用 `all`；日志不包含明文密码/令牌；日志文件权限受控。
- [ ] 数据库和扩展及时打补丁；`pg_read_server_files`、`pg_write_server_files`、`pg_execute_server_program` 等高风险权限严格限制。
- [ ] 备份加密、限权，并定期做恢复演练。
- [ ] 定期运行 19.8.5 的巡检查询，复核超级用户、`BYPASSRLS`、RLS 状态、`SECURITY DEFINER` 函数和异常授权。

---

## 19.11 小结

本章的核心不是记住某个语法，而是建立“分层防御”的思路：

1. **先管住连接**：`pg_hba.conf`、TLS、密码/证书/OAuth、最小网络暴露。
2. **再管住身份**：登录角色、组角色、最小权限、避免共享超级用户。
3. **再管住对象权限**：表/列/函数权限、默认权限、`GRANT OPTION`、`REVOKE CASCADE`。
4. **再管住行**：RLS 的 `USING`/`WITH CHECK`、PERMISSIVE/RESTRICTIVE、`FORCE`、默认拒绝。
5. **再管住执行路径**：视图 `security_invoker`、`SECURITY DEFINER` 的 `search_path` 和 PUBLIC 执行权限。
6. **最后能追溯**：审计触发器、日志、监控和定期巡检。

几个最容易踩的坑：

- 开了 RLS，但应用角色是表所有者，结果默认绕过；
- 视图没有 `security_invoker`，被授予视图权限的用户读到了基表全部数据；
- `SECURITY DEFINER` 函数没固定 `search_path`，被攻击者用同名对象劫持；
- 只给列级权限，却用 `SELECT *` 或默认视图暴露了整表；
- 把 `pg_read_server_files` 等预定义角色当作“只读”随意授予；
- 审计日志表对应用可写，攻击者可以抹除痕迹。

---

## 19.12 练习

### 练习 1：修复泄漏的视图

`sec.v_projects_default` 在租户 1 的 `sec_alice` 查询时返回了 5 行，而租户 1 只有 3 个项目。请解释原因并写出修复 SQL。

**答案**：该视图没有开启 `security_invoker`，默认按视图所有者 `root`（超级用户）的权限执行，绕过了基表 `sec.projects` 的 RLS。修复方式：

```sql
ALTER VIEW sec.v_projects_default SET (security_invoker = true);

SELECT c.relname, c.reloptions
FROM pg_class c
JOIN pg_namespace n ON n.oid = c.relnamespace
WHERE n.nspname = 'sec' AND c.relname = 'v_projects_default';
```

执行后视图选项变为 `{security_invoker=true}`；此后 `sec_alice` 查询只返回租户 1 可见的行。更彻底的做法是删除该视图或重建为 `security_invoker=true`，并检查所有对外视图。

### 练习 2：列出能读取 `sec.projects` 的角色

写一个查询，列出 `sec_%` 角色中拥有 `sec.projects` 表级 `SELECT` 权限的角色（考虑角色成员继承）。

**答案**：

```sql
SELECT rolname
FROM pg_roles
WHERE rolname LIKE 'sec_%'
  AND has_table_privilege(oid, 'sec.projects', 'SELECT')
ORDER BY rolname;
```

在干净准备脚本上，预期返回 `sec_alice`、`sec_app`、`sec_bob`：`sec_alice` 和 `sec_bob` 通过成员关系继承 `sec_app` 的权限。

### 练习 3：找出没有固定 `search_path` 的 `SECURITY DEFINER` 函数

写一个查询，列出当前数据库中所有 `SECURITY DEFINER` 但没有配置 `search_path` 的函数。

**答案**：

```sql
SELECT n.nspname, p.proname, p.proconfig
FROM pg_proc p
JOIN pg_namespace n ON n.oid = p.pronamespace
WHERE p.prosecdef
  AND NOT EXISTS (
      SELECT 1
      FROM unnest(COALESCE(p.proconfig, '{}'::text[])) AS cfg
      WHERE cfg LIKE 'search_path=%'
  )
ORDER BY n.nspname, p.proname;
```

在完成本章示例后，`sec` 模式中的三个 `SECURITY DEFINER` 函数都配置了 `search_path`，所以查询不会返回它们。生产巡检时应关注任何返回结果。

### 练习 4：为什么 `COPY FROM` 不能直接导入启用 RLS 的表？

**答案**：PostgreSQL 的 `COPY FROM` 不支持对启用了行级安全的表直接导入。官方文档建议改用等价的 `INSERT` 语句，以便逐行应用 RLS 策略。运维上要注意：不要为了使用 `COPY FROM` 而临时关闭 RLS，或把数据导入到不受保护的表再搬运；应使用 `INSERT`、`INSERT ... SELECT` 或受控的 ETL 角色，并审计导入过程。

### 练习 5：审计日志防篡改

`sec.audit_log` 目前只授予了 `sec_auditor` 的 `SELECT` 权限，`sec_app` 没有直接写入权限，写入由 `SECURITY DEFINER` 触发器完成。请再列出三条防止审计日志被篡改的措施。

**答案**（开放题）：

1. 不授予应用角色对审计表的 `UPDATE`、`DELETE`、`TRUNCATE` 权限；审计表放在独立 schema，应用角色只有 `USAGE` 而无写权限。
2. 为审计表增加只允许 `INSERT` 的权限模型，或使用触发器阻止 `UPDATE`/`DELETE`；更严格时把审计事件同步到外部日志系统/WORM 存储。
3. 审计日志定期归档、备份并限制超级用户之外的访问；对审计表变更设置监控告警。
4. 对高权限操作（DDL、角色变更、`GRANT`/`REVOKE`）额外启用日志或 `pgaudit`，并保护日志文件权限。

### 练习 6：检查本地 `pg_hba.conf` 中的 `trust` 规则

写一个查询，统计当前 `pg_hba_file_rules` 中 `auth_method = 'trust'` 且没有解析错误的规则数量。

**答案**：

```sql
SELECT count(*) AS trust_rules
FROM pg_hba_file_rules
WHERE auth_method = 'trust' AND error IS NULL;
```

本章本地测试集群返回 6，因为本地开发环境为了演示方便使用了 `trust`。生产环境应结合网络边界审查，通常不应存在面向不可信来源的 `trust` 规则。

---

## 19.13 清理

实验结束后，删除本章创建的模式、对象和角色：

```sql
DROP SCHEMA IF EXISTS sec CASCADE;
DROP OWNED BY sec_app, sec_alice, sec_bob, sec_manager, sec_auditor,
    sec_hr_reader, sec_report, sec_password_demo;
DROP ROLE sec_app, sec_alice, sec_bob, sec_manager, sec_auditor,
    sec_hr_reader, sec_report, sec_password_demo;

SELECT count(*) AS remaining_sec_roles FROM pg_roles WHERE rolname LIKE 'sec_%';
SELECT count(*) AS remaining_sec_schema FROM pg_namespace WHERE nspname = 'sec';
```

本机执行输出示例：

```text
NOTICE:  drop cascades to 10 other objects
DETAIL:  drop cascades to table sec.tenants
drop cascades to table sec.projects
drop cascades to table sec.users
drop cascades to table sec.audit_log
drop cascades to view sec.v_projects_default
drop cascades to view sec.v_projects_invoker
drop cascades to view sec.v_projects_safe
drop cascades to function sec.get_tenant_budget_unsafe(integer)
drop cascades to function sec.my_tenant_project_count()
drop cascades to function sec.audit_projects_fn()
DROP SCHEMA
DROP OWNED
DROP ROLE
 remaining_sec_roles
---------------------
                   0
(1 row)

 remaining_sec_schema
----------------------
                    0
(1 row)
```

> 清理顺序说明：先删除模式，模式内的表、视图、函数、策略会一并删除；再用 `DROP OWNED BY` 撤销这些角色在其他对象上的权限；最后 `DROP ROLE`。如果角色拥有模式外的对象，应先 `REASSIGN OWNED BY` 或确认对象可以删除。生产环境执行 `DROP SCHEMA ... CASCADE` 前必须确认没有其他模式依赖这些对象。
