import { defineConfig } from 'vitepress'

const REPO = 'sql-tutorial'
const OWNER = 'wrm244'
const SITE_URL = `https://${OWNER}.github.io/${REPO}/`

const chapters = [
  { text: '第 1 章 PostgreSQL 与 SQL 全景', link: '/chapters/01-overview' },
  { text: '第 2 章 关系模型与书店示例库', link: '/chapters/02-relational-model' },
  { text: '第 3 章 SELECT 基础', link: '/chapters/03-select-basics' },
  { text: '第 4 章 PostgreSQL 数据类型', link: '/chapters/04-data-types' },
  { text: '第 5 章 函数与条件表达式', link: '/chapters/05-functions' },
  { text: '第 6 章 多表查询与 JOIN', link: '/chapters/06-joins' },
  { text: '第 7 章 聚合、分组与汇总', link: '/chapters/07-aggregation' },
  { text: '第 8 章 子查询、EXISTS 与 CTE', link: '/chapters/08-subqueries-cte' },
  { text: '第 9 章 窗口函数', link: '/chapters/09-window-functions' },
  { text: '第 10 章 数据修改与 MERGE', link: '/chapters/10-dml-merge' },
  { text: '第 11 章 事务、MVCC 与并发控制', link: '/chapters/11-transactions-mvcc' },
  { text: '第 12 章 约束、视图、物化视图与触发器', link: '/chapters/12-views-triggers' },
  { text: '第 13 章 索引与执行计划', link: '/chapters/13-indexes-explain' },
  { text: '第 14 章 高级查询模式', link: '/chapters/14-advanced-queries' },
  { text: '第 15 章 JSON、JSONB 与 SQL/JSON', link: '/chapters/15-json-sqljson' },
  { text: '第 16 章 全文检索', link: '/chapters/16-full-text-search' },
  { text: '第 17 章 分区表', link: '/chapters/17-partitioning' },
  { text: '第 18 章 PL/pgSQL 编程', link: '/chapters/18-plpgsql' },
  { text: '第 19 章 安全、角色、权限与行级安全', link: '/chapters/19-security' },
  { text: '第 20 章 备份恢复、监控与性能调优', link: '/chapters/20-backup-tuning' },
  { text: '第 21 章 扩展与生态', link: '/chapters/21-extensions' },
  { text: '第 22 章 应用开发与 SQL 工程化', link: '/chapters/22-app-engineering' },
  { text: '第 23 章 PostgreSQL 19 新特性', link: '/chapters/23-pg19-features' },
  { text: '第 24 章 综合实战：书店系统设计与优化', link: '/chapters/24-capstone' }
]

const sidebar = [
  {
    text: '开始',
    items: [{ text: '学习指南', link: '/guide' }]
  },
  {
    text: '基础篇（第 1–5 章）',
    items: chapters.slice(0, 5)
  },
  {
    text: '查询进阶（第 6–9 章）',
    items: chapters.slice(5, 9)
  },
  {
    text: '修改、事务与数据库对象（第 10–12 章）',
    items: chapters.slice(9, 12)
  },
  {
    text: '性能、数据形态与检索（第 13–17 章）',
    items: chapters.slice(12, 17)
  },
  {
    text: '程序开发与生产运维（第 18–23 章）',
    items: chapters.slice(17, 23)
  },
  {
    text: '综合实战（第 24 章）',
    items: chapters.slice(23)
  },
  {
    text: '附录',
    items: [
      { text: '附录 A SQL 速查手册', link: '/chapters/appendix-a-cheatsheet' },
      { text: '附录 B 示例库结构', link: '/chapters/appendix-b-schema' },
      { text: '附录 C 术语与版本变更', link: '/chapters/appendix-c-glossary' },
      { text: '附录 D 练习答案选编', link: '/chapters/appendix-d-answers' }
    ]
  }
]

export default defineConfig({
  lang: 'zh-CN',
  title: 'SQL 从入门到进阶：基于 PostgreSQL',
  description: '面向 SQL 初学者与进阶开发者的 PostgreSQL 19 系统教程：从基础查询到事务、索引、性能调优与生产实战，24 章 + 4 附录，案例驱动、可运行。',
  base: `/${REPO}/`,
  srcExclude: ['README.md'],
  cleanUrls: true,
  lastUpdated: true,
  head: [
    ['link', { rel: 'icon', type: 'image/svg+xml', href: `/${REPO}/favicon.svg` }],
    ['meta', { name: 'theme-color', content: '#336791' }],
    ['meta', { property: 'og:type', content: 'website' }],
    ['meta', { property: 'og:title', content: 'SQL 从入门到进阶：基于 PostgreSQL' }],
    ['meta', { property: 'og:description', content: '从 SQL 基础查询到事务、索引、性能调优与生产实战：24 章 + 4 附录，基于 PostgreSQL 19 的可运行 SQL 教程。' }],
    ['meta', { property: 'og:url', content: SITE_URL }]
  ],
  markdown: {
    config(md) {
      const defaultFence = md.renderer.rules.fence
      md.renderer.rules.fence = (tokens, idx, options, env, self) => {
        const token = tokens[idx]
        const language = token.info.trim().split(/\s+/)[0]
        if (language === 'mermaid') {
          const graph = encodeURIComponent(token.content)
          return `<Mermaid graph="${graph}" id="mermaid-${idx}" />`
        }
        if (defaultFence) {
          return defaultFence(tokens, idx, options, env, self)
        }
        return self.renderToken(tokens, idx, options)
      }
    }
  },
  themeConfig: {
    nav: [
      { text: '首页', link: '/' },
      { text: '学习指南', link: '/guide', activeMatch: '^/guide' },
      { text: '教程目录', link: '/chapters/01-overview' },
      { text: '附录', link: '/chapters/appendix-a-cheatsheet' }
    ],
    sidebar,
    outline: {
      level: [2, 3],
      label: '本页目录'
    },
    search: {
      provider: 'local',
      options: {
        translations: {
          button: { buttonText: '搜索文档', buttonAriaLabel: '搜索文档' },
          modal: {
            noResultsText: '没有找到结果',
            resetButtonTitle: '清除查询',
            footer: { selectText: '选择', navigateText: '切换', closeText: '关闭' }
          }
        }
      }
    },
    socialLinks: [
      { icon: 'github', link: `https://github.com/${OWNER}/${REPO}` }
    ],
    editLink: {
      pattern: `https://github.com/${OWNER}/${REPO}/edit/main/:path`,
      text: '在 GitHub 上编辑此页'
    },
    lastUpdated: {
      text: '最后更新'
    },
    docFooter: {
      prev: '上一篇',
      next: '下一篇'
    },
    footer: {
      message: '基于 PostgreSQL 19 官方文档与可运行实验编写',
      copyright: 'Copyright © 2026 wrm244'
    }
  }
})
