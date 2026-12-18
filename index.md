---
layout: home
title: PostgreSQL 19 SQL 系统教程
description: 面向开发者与准 DBA 的 PostgreSQL 19 系统教程：从查询思维到生产实战，24 章 + 4 附录，案例驱动、可运行。
hero:
  name: PostgreSQL 19
  text: SQL 系统教程
  tagline: 从查询思维到生产实战 · 24 章 + 4 附录 · 基于 PostgreSQL 19 官方文档与可运行实验
  image:
    src: /favicon.svg
    alt: PostgreSQL 19 SQL 教程
  actions:
    - theme: brand
      text: 开始阅读
      link: /chapters/01-overview
    - theme: alt
      text: 学习指南
      link: /guide
    - theme: alt
      text: GitHub 仓库
      link: https://github.com/wrm244/postgresql-19-tutorial
features:
  - title: 24 章系统教程
    details: 从 SELECT、JOIN、窗口函数到事务、索引、分区、PL/pgSQL、安全、备份恢复与综合实战，按知识依赖递进。
  - title: PostgreSQL 19 新特性
    details: REPACK、WAIT FOR LSN、ON CONFLICT DO SELECT、COPY JSON、窗口 IGNORE NULLS、逻辑复制序列等均有专题章节与实测。
  - title: 1300+ 可运行 SQL
    details: 每章带独立示例脚本与清理步骤，围绕书店示例库 shop 展开；关键结果与执行计划均来自 PostgreSQL 19 实测。
  - title: 62 张 Mermaid 图
    details: 架构图、ER 图、事务时序、执行流程与索引结构直接嵌入正文，使用 Mermaid 渲染并适配深浅色主题。
  - title: 生产视角
    details: 不止教语法：包含 MVCC/VACUUM、锁与死锁、RLS、PITR、统计视图、连接池、参数化、pgvector 与 pg_stat_statements。
  - title: 准确与可验证
    details: 以 PostgreSQL 19 官方文档为准，旧版本特性标注“自 PG X.Y 起支持”，不适合正文展开的边缘语法注明以官方文档为准。
---

## 内容结构

<div class="tutorial-grid">
  <a class="tutorial-card" href="/postgresql-19-tutorial/chapters/01-overview">
    <strong>开始 · 第 1–5 章</strong>
    <span>PostgreSQL 全景、示例库、SELECT、数据类型与函数，建立可复用的 SQL 基础。</span>
  </a>
  <a class="tutorial-card" href="/postgresql-19-tutorial/chapters/06-joins">
    <strong>查询进阶 · 第 6–9 章</strong>
    <span>多表 JOIN、聚合汇总、子查询与 CTE、窗口函数，解决真实分析查询。</span>
  </a>
  <a class="tutorial-card" href="/postgresql-19-tutorial/chapters/10-dml-merge">
    <strong>修改与事务 · 第 10–12 章</strong>
    <span>MERGE、ON CONFLICT、MVCC、锁、VACUUM、约束、视图、物化视图与触发器。</span>
  </a>
  <a class="tutorial-card" href="/postgresql-19-tutorial/chapters/13-indexes-explain">
    <strong>性能与形态 · 第 13–17 章</strong>
    <span>索引与 EXPLAIN、高级查询模式、JSON/SQL/JSON、全文检索与分区表。</span>
  </a>
  <a class="tutorial-card" href="/postgresql-19-tutorial/chapters/18-plpgsql">
    <strong>程序与生产 · 第 18–23 章</strong>
    <span>PL/pgSQL、安全与 RLS、备份监控调优、扩展、SQL 工程化与 PG 19 新特性。</span>
  </a>
  <a class="tutorial-card" href="/postgresql-19-tutorial/chapters/24-capstone">
    <strong>综合实战 · 第 24 章</strong>
    <span>从需求、数据模型、索引、分区、权限到监控与故障排查，完成书店系统设计与优化。</span>
  </a>
</div>

## 适合谁读

- 已经会写一点 SQL，想系统掌握 PostgreSQL 的开发者；
- 准备承担数据库设计、性能调优与日常运维职责的准 DBA；
- 需要把 SQL 工程化、事务边界、连接池、权限与可观测性落到生产的后端工程师。

不需要事先了解数据库原理；只要你能读懂简单的编程语言结构，就能按章节顺序阅读并动手实验。

## 配套资源

- [学习指南：环境准备、学习路线与运行方式](/guide)
- [示例库 SQL：`00-schema.sql`](https://github.com/wrm244/postgresql-19-tutorial/blob/main/sql/00-schema.sql)
- [示例库数据：`01-seed.sql`](https://github.com/wrm244/postgresql-19-tutorial/blob/main/sql/01-seed.sql)
- [GitHub 仓库与问题反馈](https://github.com/wrm244/postgresql-19-tutorial)
