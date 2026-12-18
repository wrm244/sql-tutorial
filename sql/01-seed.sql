-- ============================================================
-- 《SQL 从入门到进阶：基于 PostgreSQL 19》示例数据
-- 文件：01-seed.sql
-- 前置：已执行 00-schema.sql
-- 运行：psql -d pgbook -v ON_ERROR_STOP=1 -f sql/01-seed.sql
-- ============================================================

\set ON_ERROR_STOP on
SET search_path TO shop, public;
SET TIME ZONE 'Asia/Shanghai';
BEGIN;

-- ------------------------------------------------------------
-- 门店
-- ------------------------------------------------------------
INSERT INTO shop.stores (store_id, name, region, city, opened_on, manager_name) VALUES
(1, '北京朝阳店', '华北', '北京', DATE '2019-03-18', '王建国'),
(2, '上海徐汇店', '华东', '上海', DATE '2020-06-01', '李慧'),
(3, '广州天河店', '华南', '广州', DATE '2021-04-23', '陈志强'),
(4, '成都高新店', '西南', '成都', DATE '2022-09-15', '赵敏');

-- ------------------------------------------------------------
-- 分类（树形结构）
-- ------------------------------------------------------------
INSERT INTO shop.categories (category_id, parent_id, name, slug, description) VALUES
(1,  NULL, '文学',     'literature', '小说、散文与诗歌'),
(2,  1,    '小说',     'fiction',    '长篇、中篇与短篇小说'),
(3,  1,    '散文',     'essays',     '散文与随笔'),
(4,  1,    '诗歌',     'poetry',     '现代诗与古典诗词'),
(5,  NULL, '计算机',   'computing',  '软件开发与计算机科学'),
(6,  5,    '数据库',   'databases',  '数据库理论、SQL 与内核'),
(7,  5,    '编程语言', 'languages',  '编程语言与系统开发'),
(8,  5,    '人工智能', 'ai',         '机器学习与数据科学'),
(9,  NULL, '历史',     'history',    '中国史与世界史'),
(10, 9,    '中国史',   'china-history', '中国历史'),
(11, 9,    '世界史',   'world-history', '世界历史'),
(12, NULL, '商业',     'business',   '管理与经济'),
(13, 12,   '管理',     'management', '团队与企业管理'),
(14, 12,   '经济',     'economics',  '经济学与商业分析'),
(15, NULL, '儿童',     'children',   '亲子阅读与少儿图书'),
(16, 15,   '少儿科普', 'kids-science', '面向儿童的科普读物');

-- ------------------------------------------------------------
-- 出版社
-- ------------------------------------------------------------
INSERT INTO shop.publishers (publisher_id, name, country, founded_year, website) VALUES
(1, '星河出版社', '中国', 1998, 'https://example.com/xinghe'),
(2, '青岚出版',   '中国', 2005, 'https://example.com/qinglan'),
(3, '代码工坊',   '中国', 2012, 'https://example.com/code'),
(4, '博雅书局',   '中国', 1986, 'https://example.com/boya'),
(5, '远山文化',   '中国', 2001, 'https://example.com/yuanshan'),
(6, '海图出版',   '中国', 1995, 'https://example.com/haitu'),
(7, '启明教育',   '中国', 2008, 'https://example.com/qiming'),
(8, '云端科技',   '中国', 2015, 'https://example.com/yunduan');

-- ------------------------------------------------------------
-- 作者
-- ------------------------------------------------------------
INSERT INTO shop.authors (author_id, name, country, birth_date, bio) VALUES
(1,  '陈默', '中国', DATE '1982-05-14', '数据库工程师，长期从事存储引擎与查询优化工作。'),
(2,  '林知远', '中国', DATE '1987-11-02', 'SQL 开发与数据平台架构师，关注查询语义与可维护性。'),
(3,  '周舟', '中国', DATE '1979-03-27', '操作系统与分布式系统研究者。'),
(4,  '苏晴', '中国', DATE '1990-08-09', '数据分析师，擅长把统计方法应用到业务决策。'),
(5,  '顾言', '中国', DATE '1985-01-30', '机器学习工程师，研究推荐系统与 NLP。'),
(6,  '沈亦然', '中国', DATE '1976-06-18', '历史学者，研究方向为晚清社会史。'),
(7,  '叶澜', '中国', DATE '1981-09-05', '历史地理学者，著有多种面向大众的历史读物。'),
(8,  '温如许', '中国', DATE '1992-04-12', '小说作者，作品多描写城市生活。'),
(9,  '许星河', '中国', DATE '1988-12-21', '记者、随笔作者。'),
(10, '梁一苇', '中国', DATE '1984-07-07', '产品顾问，曾任创业公司高管。'),
(11, '韩青', '中国', DATE '1978-10-16', '经济学讲师，关注平台经济与消费行为。'),
(12, '白露', '中国', DATE '1991-02-03', '儿童科普作者与插画师。'),
(13, '唐晓', '中国', DATE '1986-11-28', '后端工程师，热衷系统编程与并发模型。'),
(14, '秦川', '中国', DATE '1983-04-19', '算法工程师，从事搜索与排序系统开发。'),
(15, '江月', '中国', DATE '1993-09-14', '信息设计师，专注数据可视化与交互设计。'),
(16, '赵衡', '中国', DATE '1980-12-08', 'PostgreSQL 贡献者与内核开发者。'),
(17, '王简', '中国', DATE '1989-06-25', 'Python 开发者与数据工程师。'),
(18, '李明', '中国', DATE '1981-03-11', '统计学副教授。'),
(19, '何夕', '中国', DATE '1994-01-17', '散文与诗歌作者。'),
(20, '程远', '中国', DATE '1975-08-23', '世界史研究者与译者。');

-- ------------------------------------------------------------
-- 图书
-- price_with_tax 与 stock_value 为生成列，不在此处写入。
-- ------------------------------------------------------------
INSERT INTO shop.books
(book_id, isbn, title, subtitle, category_id, publisher_id, price, cost, stock,
 published_on, pages, language, format, tags, metadata, description, rating, is_active)
VALUES
(1, '9787000000001', 'SQL 进阶之路', '从查询思维到执行计划', 6, 3, 89.00, 52.00, 120, DATE '2024-03-15', 420, 'zh', '平装',
 ARRAY['SQL','查询优化','PostgreSQL'],
 '{"edition":2,"binding":"平装","keywords":["SQL","optimizer"],"has_ebook":true,"award":"年度技术图书","print_run":8000}',
 '围绕真实业务查询讲解 SQL 写法、执行计划与优化方法。', 4.7, true),
(2, '9787000000002', 'PostgreSQL 内核笔记', '存储、事务与并发控制', 6, 8, 128.00, 76.00, 45, DATE '2025-09-01', 560, 'zh', '精装',
 ARRAY['PostgreSQL','内核','MVCC','事务'],
 '{"edition":1,"binding":"精装","keywords":["PostgreSQL","MVCC"],"has_ebook":true,"award":null,"print_run":6000}',
 '从页面布局、MVCC、锁与 WAL 出发解释 PostgreSQL 的内部行为。', 4.8, true),
(3, '9787000000003', '数据库设计实战', '从需求到范式', 6, 4, 79.00, 44.00, 80, DATE '2023-11-20', 360, 'zh', '平装',
 ARRAY['数据库','设计','范式'],
 '{"edition":3,"binding":"平装","keywords":["database","design"],"has_ebook":false,"award":null,"print_run":5000}',
 '用一个订单系统贯穿概念模型、逻辑模型与物理设计。', 4.5, true),
(4, '9787000000004', '从零构建推荐系统', '原理、工程与评估', 8, 8, 109.00, 62.00, 60, DATE '2025-01-10', 480, 'zh', '平装',
 ARRAY['推荐系统','机器学习','AI'],
 '{"edition":1,"binding":"平装","keywords":["recommender","machine learning"],"has_ebook":true,"award":null,"print_run":4500}',
 '介绍协同过滤、向量召回与排序模型的工程实现。', 4.6, true),
(5, '9787000000005', '机器学习方法与实践', '基于 Python 的实现', 8, 8, 118.00, 70.00, 35, DATE '2024-08-18', 520, 'zh', '平装',
 ARRAY['机器学习','Python','AI'],
 '{"edition":2,"binding":"平装","keywords":["machine learning","Python"],"has_ebook":true,"award":null,"print_run":7000}',
 '覆盖监督学习、模型评估与特征工程的实践教材。', 4.4, true),
(6, '9787000000006', 'Python 数据分析手册', 'pandas 与可视化', 7, 3, 92.00, 55.00, 150, DATE '2024-05-06', 410, 'zh', '平装',
 ARRAY['Python','数据分析','pandas'],
 '{"edition":1,"binding":"平装","keywords":["Python","pandas","data analysis"],"has_ebook":true,"award":null,"print_run":9000}',
 '从数据清洗到报表输出，讲解 pandas 的常用工作流。', 4.6, true),
(7, '9787000000007', 'Go 语言并发编程', 'goroutine 与 channel 实战', 7, 3, 86.00, 50.00, 95, DATE '2024-10-12', 380, 'zh', '平装',
 ARRAY['Go','并发','编程'],
 '{"edition":1,"binding":"平装","keywords":["Go","concurrency"],"has_ebook":true,"award":null,"print_run":6500}',
 '从调度模型到工程模式，系统梳理 Go 并发编程。', 4.5, true),
(8, '9787000000008', 'Rust 系统编程', '内存安全与性能', 7, 8, 115.00, 68.00, 50, DATE '2025-04-22', 460, 'zh', '平装',
 ARRAY['Rust','系统编程','内存'],
 '{"edition":1,"binding":"平装","keywords":["Rust","systems programming"],"has_ebook":true,"award":null,"print_run":5000}',
 '通过所有权与生命周期理解 Rust 的系统编程方式。', 4.7, true),
(9, '9787000000009', '算法思维', '从问题到程序', 7, 7, 69.00, 39.00, 200, DATE '2022-06-30', 330, 'zh', '平装',
 ARRAY['算法','数据结构'],
 '{"edition":1,"binding":"平装","keywords":["algorithm","data structure"],"has_ebook":true,"award":null,"print_run":12000}',
 '用问题驱动的案例介绍常见算法与复杂度分析。', 4.3, true),
(10, '9787000000010', '深入理解操作系统', '进程、内存与文件系统', 7, 3, 139.00, 84.00, 28, DATE '2023-09-05', 620, 'zh', '精装',
 ARRAY['操作系统','Linux','内核'],
 '{"edition":2,"binding":"精装","keywords":["operating system","Linux"],"has_ebook":true,"award":"技术图书奖","print_run":10000}',
 '从进程调度、虚拟内存和文件系统理解操作系统核心机制。', 4.8, true),
(11, '9787000000011', '中国近代史十二讲', '晚清到民国', 10, 4, 68.00, 38.00, 110, DATE '2023-02-14', 340, 'zh', '平装',
 ARRAY['历史','中国史'],
 '{"edition":1,"binding":"平装","keywords":["history","China"],"has_ebook":true,"award":null,"print_run":7000}',
 '以十二个主题梳理中国近代史的关键转折。', 4.4, true),
(12, '9787000000012', '长江与黄河', '两条大河的中国史', 10, 6, 98.00, 57.00, 65, DATE '2024-12-01', 450, 'zh', '精装',
 ARRAY['历史','地理','中国史'],
 '{"edition":1,"binding":"精装","keywords":["history","geography"],"has_ebook":true,"award":null,"print_run":6000}',
 '从河流与地理条件切入，讲述中国历史的空间脉络。', 4.6, true),
(13, '9787000000013', '世界文明简史', '从美索不达米亚到现代', 11, 6, 88.00, 51.00, 72, DATE '2023-07-19', 430, 'zh', '平装',
 ARRAY['历史','世界史'],
 '{"edition":2,"binding":"平装","keywords":["world history","civilization"],"has_ebook":true,"award":null,"print_run":8000}',
 '以文明交流为主线概述世界历史的长期变化。', 4.5, true),
(14, '9787000000014', '海洋与帝国', '大航海时代的世界', 11, 4, 76.00, 43.00, 40, DATE '2025-06-08', 390, 'zh', '平装',
 ARRAY['历史','世界史','海洋'],
 '{"edition":1,"binding":"平装","keywords":["history","ocean"],"has_ebook":false,"award":null,"print_run":4000}',
 '讲述大航海时代贸易、殖民与帝国竞争的历史。', 4.2, true),
(15, '9787000000015', '创新者的日常', '把想法变成产品', 13, 2, 59.00, 32.00, 130, DATE '2024-01-25', 280, 'zh', '平装',
 ARRAY['管理','创新','产品'],
 '{"edition":1,"binding":"平装","keywords":["innovation","product"],"has_ebook":true,"award":null,"print_run":9000}',
 '记录产品团队从想法验证到持续交付的日常工作方法。', 4.1, true),
(16, '9787000000016', '小团队管理手册', '目标、反馈与协作', 13, 2, 56.00, 30.00, 90, DATE '2023-05-16', 260, 'zh', '平装',
 ARRAY['管理','团队'],
 '{"edition":2,"binding":"平装","keywords":["management","team"],"has_ebook":true,"award":null,"print_run":7500}',
 '面向新任管理者，讨论目标设定、反馈与冲突处理。', 4.3, true),
(17, '9787000000017', '微观经济学入门', '看懂日常选择', 14, 4, 65.00, 36.00, 85, DATE '2022-10-11', 310, 'zh', '平装',
 ARRAY['经济','微观经济学'],
 '{"edition":1,"binding":"平装","keywords":["economics","microeconomics"],"has_ebook":true,"award":null,"print_run":6500}',
 '用日常案例解释供给、需求、弹性与市场结构。', 4.4, true),
(18, '9787000000018', '数字时代的消费', '平台、注意力与选择', 14, 6, 72.00, 40.00, 55, DATE '2025-03-03', 320, 'zh', '平装',
 ARRAY['经济','消费','平台'],
 '{"edition":1,"binding":"平装","keywords":["platform economy","consumption"],"has_ebook":true,"award":null,"print_run":5000}',
 '分析平台经济如何改变消费者决策与市场结构。', 4.0, true),
(19, '9787000000019', '小狐狸的四季', '给孩子的自然观察绘本', 15, 7, 45.00, 25.00, 210, DATE '2024-04-01', 64, 'zh', '精装',
 ARRAY['儿童','绘本','自然'],
 '{"edition":1,"binding":"精装","keywords":["children","nature"],"has_ebook":false,"award":"童书推荐榜","print_run":15000}',
 '跟随小狐狸观察四季变化，认识身边的植物与动物。', 4.9, true),
(20, '9787000000020', '星星为什么会发光', '宇宙启蒙课', 16, 7, 39.00, 21.00, 180, DATE '2024-09-10', 96, 'zh', '平装',
 ARRAY['儿童','科普','宇宙'],
 '{"edition":1,"binding":"平装","keywords":["children","science","space"],"has_ebook":true,"award":null,"print_run":11000}',
 '用孩子能理解的语言解释恒星、行星与宇宙。', 4.7, true),
(21, '9787000000021', '恐龙博物馆', '远古地球的居民', 16, 7, 49.00, 27.00, 140, DATE '2023-12-12', 112, 'zh', '精装',
 ARRAY['儿童','科普','恐龙'],
 '{"edition":1,"binding":"精装","keywords":["children","dinosaur"],"has_ebook":false,"award":null,"print_run":9000}',
 '介绍常见恐龙的分类、生活年代与化石发现。', 4.8, true),
(22, '9787000000022', '活着的光', '都市短篇小说集', 2, 5, 52.00, 28.00, 75, DATE '2023-03-08', 310, 'zh', '平装',
 ARRAY['文学','小说','短篇'],
 '{"edition":1,"binding":"平装","keywords":["fiction","short story"],"has_ebook":true,"award":null,"print_run":6000}',
 '收录十篇描写城市普通人生活的短篇小说。', 4.5, true),
(23, '9787000000023', '南方慢车', '一列火车上的十二段人生', 2, 5, 58.00, 31.00, 68, DATE '2024-07-12', 348, 'zh', '平装',
 ARRAY['文学','小说'],
 '{"edition":1,"binding":"平装","keywords":["fiction","novel"],"has_ebook":true,"award":null,"print_run":5500}',
 '以一趟慢车为线索，讲述十二位乘客的故事。', 4.4, true),
(24, '9787000000024', '月落长安', '历史小说', 2, 1, 69.00, 38.00, 58, DATE '2025-02-20', 402, 'zh', '平装',
 ARRAY['文学','小说','历史'],
 '{"edition":1,"binding":"平装","keywords":["fiction","historical novel"],"has_ebook":true,"award":null,"print_run":7000}',
 '以唐代长安为背景，讲述一座城市与几个家庭的变迁。', 4.6, true),
(25, '9787000000025', '山茶花开的午后', '散文集', 3, 5, 46.00, 24.00, 82, DATE '2023-04-17', 256, 'zh', '平装',
 ARRAY['文学','散文'],
 '{"edition":1,"binding":"平装","keywords":["essay"],"has_ebook":true,"award":null,"print_run":4500}',
 '收录作者关于故乡、旅行与日常生活的散文。', 4.3, true),
(26, '9787000000026', '写给时间的信', '旅行随笔', 3, 5, 49.00, 26.00, 64, DATE '2024-11-05', 272, 'zh', '平装',
 ARRAY['文学','散文','旅行'],
 '{"edition":1,"binding":"平装","keywords":["essay","travel"],"has_ebook":true,"award":null,"print_run":5000}',
 '在旅行途中写下的观察与回忆。', 4.2, true),
(27, '9787000000027', '春夜短诗', '四十四首', 4, 1, 42.00, 22.00, 48, DATE '2022-12-01', 128, 'zh', '精装',
 ARRAY['文学','诗歌'],
 '{"edition":1,"binding":"精装","keywords":["poetry"],"has_ebook":false,"award":null,"print_run":3000}',
 '一部关于季节、城市与告别的短诗集。', 4.1, true),
(28, '9787000000028', '海边的十四行', '诗与远方', 4, 5, 45.00, 23.00, 37, DATE '2025-07-15', 144, 'zh', '精装',
 ARRAY['文学','诗歌'],
 '{"edition":1,"binding":"精装","keywords":["poetry","sea"],"has_ebook":false,"award":null,"print_run":2500}',
 '以海边生活为背景的十四行诗选集。', 4.0, false),
(29, '9787000000029', '数据可视化入门', '图表中的信息设计', 8, 7, 74.00, 42.00, 100, DATE '2024-06-19', 300, 'zh', '平装',
 ARRAY['数据','可视化','设计'],
 '{"edition":1,"binding":"平装","keywords":["data visualization","design"],"has_ebook":true,"award":null,"print_run":6500}',
 '从视觉编码到图表选择，讲解如何准确表达数据。', 4.5, true),
(30, '9787000000030', '云原生架构', '容器、服务与可观测性', 7, 8, 102.00, 59.00, 42, DATE '2025-05-11', 410, 'zh', '平装',
 ARRAY['云原生','Kubernetes','架构'],
 '{"edition":1,"binding":"平装","keywords":["cloud native","Kubernetes"],"has_ebook":true,"award":null,"print_run":4800}',
 '介绍容器编排、服务治理与可观测性的工程实践。', 4.6, true),
(31, '9787000000031', '统计学入门', '从数据到结论', 14, 4, 78.00, 45.00, 70, DATE '2023-08-22', 372, 'zh', '平装',
 ARRAY['统计','数据分析'],
 '{"edition":2,"binding":"平装","keywords":["statistics","data"],"has_ebook":true,"award":null,"print_run":6200}',
 '用案例讲解描述统计、推断统计与常见误区。', 4.4, true),
(32, '9787000000032', '亲子阅读指南', '陪孩子读好一本书', 15, 2, 55.00, 29.00, 125, DATE '2024-02-02', 240, 'zh', '平装',
 ARRAY['儿童','亲子','阅读'],
 '{"edition":1,"binding":"平装","keywords":["parenting","reading"],"has_ebook":true,"award":null,"print_run":8500}',
 '按年龄段介绍亲子共读的方法与选书建议。', 4.3, true);

-- ------------------------------------------------------------
-- 图书与作者
-- ------------------------------------------------------------
INSERT INTO shop.book_authors (book_id, author_id, role) VALUES
(1, 2, '作者'), (1, 1, '主编'),
(2, 16, '作者'), (2, 1, '主编'),
(3, 1, '作者'),
(4, 5, '作者'),
(5, 5, '作者'), (5, 18, '审校'),
(6, 17, '作者'), (6, 4, '审校'),
(7, 13, '作者'),
(8, 13, '作者'),
(9, 14, '作者'),
(10, 3, '作者'),
(11, 6, '作者'),
(12, 7, '作者'),
(13, 20, '作者'),
(14, 20, '作者'),
(15, 10, '作者'),
(16, 10, '作者'),
(17, 11, '作者'),
(18, 11, '作者'),
(19, 12, '绘者'), (19, 19, '作者'),
(20, 12, '作者'),
(21, 12, '作者'),
(22, 8, '作者'),
(23, 9, '作者'),
(24, 8, '作者'),
(25, 19, '作者'),
(26, 9, '作者'),
(27, 19, '作者'),
(28, 8, '作者'),
(29, 15, '作者'),
(30, 13, '作者'),
(31, 18, '作者'),
(32, 12, '作者'), (32, 10, '主编');

-- ------------------------------------------------------------
-- 顾客
-- ------------------------------------------------------------
INSERT INTO shop.customers
(customer_id, email, full_name, phone, city, province, store_id, tier, birthday,
 registered_at, is_active, preferences, tags)
VALUES
(1,  'chenyu@example.com',     '陈雨',   '13800001001', '北京', '北京', 1, '金卡', DATE '1990-04-12', TIMESTAMPTZ '2024-02-11 10:20:00+08', true,
 '{"newsletter":true,"preferred_category":"数据库","interests":["SQL","PostgreSQL"]}', ARRAY['技术','高频']),
(2,  'liuyang@example.com',    '刘洋',   '13800001002', '北京', '北京', 1, '银卡', DATE '1987-09-23', TIMESTAMPTZ '2024-05-03 14:05:00+08', true,
 '{"newsletter":false,"preferred_category":"历史","interests":["中国史"]}', ARRAY['历史']),
(3,  'wangmin@example.com',    '王敏',   '13800001003', '天津', '天津', 1, '普通', DATE '1995-12-01', TIMESTAMPTZ '2025-01-19 09:40:00+08', true,
 '{"newsletter":true,"preferred_category":"文学","interests":["小说","散文"]}', ARRAY['文学']),
(4,  'zhaolei@example.com',    '赵磊',   '13800001004', '上海', '上海', 2, '金卡', DATE '1984-06-30', TIMESTAMPTZ '2024-03-22 16:12:00+08', true,
 '{"newsletter":true,"preferred_category":"人工智能","interests":["机器学习","Python"]}', ARRAY['技术','高频']),
(5,  'sunyan@example.com',     '孙妍',   '13800001005', '上海', '上海', 2, '银卡', DATE '1992-02-17', TIMESTAMPTZ '2024-08-08 11:00:00+08', true,
 '{"newsletter":false,"preferred_category":"管理","interests":["产品","团队"]}', ARRAY['商业']),
(6,  'zhouqiang@example.com',  '周强',   '13800001006', '杭州', '浙江', 2, '普通', DATE '1998-11-05', TIMESTAMPTZ '2025-03-14 20:30:00+08', true,
 '{"newsletter":true,"preferred_category":"编程语言","interests":["Go","Rust"]}', ARRAY['技术']),
(7,  'wuting@example.com',     '吴婷',   NULL,           '南京', '江苏', 2, '普通', NULL, TIMESTAMPTZ '2025-06-01 08:15:00+08', true,
 '{"newsletter":false,"preferred_category":"儿童","interests":["亲子阅读"]}', ARRAY['亲子']),
(8,  'zhengkai@example.com',   '郑凯',   '13800001008', '广州', '广东', 3, '金卡', DATE '1986-07-19', TIMESTAMPTZ '2024-01-09 12:00:00+08', true,
 '{"newsletter":true,"preferred_category":"经济","interests":["消费","平台"]}', ARRAY['商业','高频']),
(9,  'linxia@example.com',     '林霞',   '13800001009', '深圳', '广东', 3, '银卡', DATE '1991-10-08', TIMESTAMPTZ '2024-09-17 18:25:00+08', true,
 '{"newsletter":true,"preferred_category":"文学","interests":["小说","诗歌"]}', ARRAY['文学']),
(10, 'huangbo@example.com',    '黄波',   '13800001010', '厦门', '福建', 3, '普通', DATE '2000-01-21', TIMESTAMPTZ '2025-07-23 15:45:00+08', true,
 '{"newsletter":false,"preferred_category":"计算机","interests":["算法","Python"]}', ARRAY['技术']),
(11, 'xujing@example.com',     '徐静',   '13800001011', '武汉', '湖北', 3, '普通', DATE '1993-05-16', TIMESTAMPTZ '2025-09-09 10:10:00+08', true,
 '{"newsletter":true,"preferred_category":"历史","interests":["世界史"]}', ARRAY['历史']),
(12, 'heping@example.com',     '何平',   '13800001012', '成都', '四川', 4, '金卡', DATE '1983-03-09', TIMESTAMPTZ '2024-04-18 13:35:00+08', true,
 '{"newsletter":true,"preferred_category":"数据库","interests":["SQL","数据库设计"]}', ARRAY['技术','高频']),
(13, 'gaoyuan@example.com',    '高远',   '13800001013', '重庆', '重庆', 4, '银卡', DATE '1989-08-14', TIMESTAMPTZ '2024-10-21 19:00:00+08', true,
 '{"newsletter":false,"preferred_category":"人工智能","interests":["数据可视化"]}', ARRAY['技术']),
(14, 'luoxin@example.com',     '罗欣',   '13800001014', '昆明', '云南', 4, '普通', DATE '1996-12-27', TIMESTAMPTZ '2025-02-27 09:30:00+08', true,
 '{"newsletter":true,"preferred_category":"儿童","interests":["科普","绘本"]}', ARRAY['亲子']),
(15, 'pengfei@example.com',    '彭飞',   '13800001015', '贵阳', '贵州', 4, '普通', DATE '1994-04-03', TIMESTAMPTZ '2025-05-12 17:50:00+08', true,
 '{"newsletter":false,"preferred_category":"文学","interests":["散文"]}', ARRAY['文学']),
(16, 'songjia@example.com',    '宋佳',   '13800001016', '北京', '北京', 1, '普通', DATE '1999-07-24', TIMESTAMPTZ '2025-08-30 21:10:00+08', true,
 '{"newsletter":true,"preferred_category":"商业","interests":["管理","经济"]}', ARRAY['商业']),
(17, 'yanghao@example.com',    '杨浩',   '13800001017', '上海', '上海', 2, '普通', DATE '1997-01-12', TIMESTAMPTZ '2025-10-05 07:55:00+08', true,
 '{"newsletter":true,"preferred_category":"计算机","interests":["云原生","Go"]}', ARRAY['技术']),
(18, 'daiyu@example.com',      '戴宇',   '13800001018', '广州', '广东', 3, '普通', DATE '1990-11-19', TIMESTAMPTZ '2025-11-11 11:11:00+08', true,
 '{"newsletter":false,"preferred_category":"历史","interests":["中国史"]}', ARRAY['历史']),
(19, 'xiehe@example.com',      '谢禾',   '13800001019', '成都', '四川', 4, '普通', DATE '1988-05-26', TIMESTAMPTZ '2025-12-01 08:00:00+08', true,
 '{"newsletter":true,"preferred_category":"文学","interests":["诗歌"]}', ARRAY['文学']),
(20, 'tangke@example.com',     '唐可',   '13800001020', '深圳', '广东', 3, '普通', DATE '1995-09-07', TIMESTAMPTZ '2026-01-08 10:00:00+08', true,
 '{"newsletter":false,"preferred_category":"人工智能","interests":["AI","Python"]}', ARRAY['技术']),
(21, 'wangzi@example.com',     '王子涵', '13800001021', '北京', '北京', 1, '普通', DATE '2001-02-15', TIMESTAMPTZ '2026-02-02 12:30:00+08', true,
 '{"newsletter":true,"preferred_category":"文学","interests":["小说"]}', ARRAY['文学']),
(22, 'liuyue@example.com',     '刘悦',   '13800001022', '上海', '上海', 2, '普通', DATE '1993-06-18', TIMESTAMPTZ '2026-03-06 16:40:00+08', true,
 '{"newsletter":false,"preferred_category":"儿童","interests":["绘本"]}', ARRAY['亲子']),
(23, 'gaofeng@example.com',    '高峰',   '13800001023', '成都', '四川', 4, '普通', DATE '1979-10-10', TIMESTAMPTZ '2026-04-04 09:20:00+08', false,
 '{"newsletter":false,"preferred_category":"历史","interests":[]}', ARRAY['流失']),
(24, 'testuser@example.com',   '测试用户', NULL, '北京', '北京', 1, '普通', NULL, TIMESTAMPTZ '2026-05-01 00:00:00+08', false,
 '{}', ARRAY['测试']);

-- ------------------------------------------------------------
-- 员工（自引用组织树）
-- ------------------------------------------------------------
INSERT INTO shop.employees (employee_id, name, role, manager_id, store_id, hired_on, salary, email) VALUES
(1,  '周明远', '总经理',       NULL, NULL, DATE '2018-01-05', 38000.00, 'zhoumy@bookstore.example'),
(2,  '王建国', '华北区域经理', 1,    1,    DATE '2019-03-01', 22000.00, 'wangjg@bookstore.example'),
(3,  '李慧',   '华东区域经理', 1,    2,    DATE '2020-05-10', 22000.00, 'lihui@bookstore.example'),
(4,  '陈志强', '华南区域经理', 1,    3,    DATE '2021-04-01', 21500.00, 'chenzq@bookstore.example'),
(5,  '赵敏',   '西南区域经理', 1,    4,    DATE '2022-08-20', 21000.00, 'zhaomin@bookstore.example'),
(6,  '刘洋',   '店长',         2,    1,    DATE '2019-06-15', 13000.00, 'liuyang@bookstore.example'),
(7,  '孙婷',   '店长',         3,    2,    DATE '2020-09-01', 13000.00, 'sunting@bookstore.example'),
(8,  '吴磊',   '店长',         4,    3,    DATE '2021-07-01', 12500.00, 'wulei@bookstore.example'),
(9,  '郑欣',   '店长',         5,    4,    DATE '2022-10-08', 12500.00, 'zhengxin@bookstore.example'),
(10, '张伟',   '店员',         6,    1,    DATE '2021-03-12', 6500.00,  'zhangwei@bookstore.example'),
(11, '李娜',   '店员',         7,    2,    DATE '2022-01-17', 6600.00,  'lina@bookstore.example'),
(12, '王芳',   '店员',         8,    3,    DATE '2022-06-20', 6400.00,  'wangfang@bookstore.example'),
(13, '陈晨',   '店员',         9,    4,    DATE '2023-02-13', 6400.00,  'chenchen@bookstore.example'),
(14, '林可',   '数据分析师',   1,    NULL, DATE '2023-05-08', 18000.00, 'linke@bookstore.example');

-- ------------------------------------------------------------
-- 订单头（80 单，2025-01 至 2026-10）
-- total_amount 在明细写入后统一计算。
-- ------------------------------------------------------------
INSERT INTO shop.orders
(order_no, customer_id, store_id, status, ordered_at, paid_at, shipped_at,
 completed_at, cancelled_at, channel, shipping_fee, discount_amount, total_amount, shipping_address)
SELECT
    'SO' || to_char(ordered_at, 'YYYYMMDD') || lpad(i::text, 4, '0'),
    c.customer_id,
    c.store_id,
    CASE i % 12
        WHEN 0 THEN '已完成'
        WHEN 1 THEN '已完成'
        WHEN 2 THEN '已发货'
        WHEN 3 THEN '已付款'
        WHEN 4 THEN '待付款'
        WHEN 5 THEN '已取消'
        WHEN 6 THEN '已退款'
        WHEN 7 THEN '已完成'
        WHEN 8 THEN '已完成'
        WHEN 9 THEN '已付款'
        WHEN 10 THEN '已发货'
        ELSE '已完成'
    END,
    ordered_at,
    CASE
        WHEN i % 12 IN (4, 5) THEN NULL
        ELSE ordered_at + INTERVAL '1 hour'
    END,
    CASE
        WHEN i % 12 IN (2, 6, 10, 11, 0, 1, 7, 8) THEN ordered_at + INTERVAL '1 day'
        ELSE NULL
    END,
    CASE
        WHEN i % 12 IN (0, 1, 6, 7, 8, 11) THEN ordered_at + INTERVAL '4 days'
        ELSE NULL
    END,
    CASE
        WHEN i % 12 IN (5, 6) THEN ordered_at + INTERVAL '2 days'
        ELSE NULL
    END,
    (ARRAY['网页','App','小程序','门店'])[1 + (i % 4)],
    CASE WHEN i % 4 = 0 THEN 8.00 ELSE 0.00 END,
    CASE WHEN i % 9 = 0 THEN 10.00 WHEN i % 11 = 0 THEN 5.00 ELSE 0.00 END,
    0,
    jsonb_build_object(
        'province', c.province,
        'city', c.city,
        'detail', '示例路 ' || (i % 90 + 1)::text || ' 号'
    )
FROM generate_series(1, 80) AS g(i)
JOIN shop.customers c ON c.customer_id = ((i * 7) % 24) + 1
CROSS JOIN LATERAL (
    SELECT TIMESTAMPTZ '2025-01-05 10:00:00+08'
         + ((g.i - 1) * INTERVAL '9 days')
         + ((g.i % 7) * INTERVAL '37 minutes') AS ordered_at
) AS t;

-- ------------------------------------------------------------
-- 订单明细
-- ------------------------------------------------------------
INSERT INTO shop.order_items (order_id, book_id, quantity, unit_price, discount)
SELECT
    o.order_id,
    b.book_id,
    1 + ((g.i + j) % 2),
    b.price,
    CASE WHEN g.i % 5 = 0 AND j = 1 THEN 5.00 ELSE 0.00 END
FROM generate_series(1, 80) AS g(i)
JOIN shop.orders o ON o.order_no = 'SO' || to_char(
    TIMESTAMPTZ '2025-01-05 10:00:00+08'
    + ((g.i - 1) * INTERVAL '9 days')
    + ((g.i % 7) * INTERVAL '37 minutes'), 'YYYYMMDD') || lpad(g.i::text, 4, '0')
CROSS JOIN LATERAL generate_series(1, 1 + (g.i % 3)) AS j
JOIN shop.books b ON b.book_id = ((g.i * 3 + (j - 1) * 7) % 32) + 1;

-- 计算订单实付金额：明细合计 + 运费 - 订单优惠
UPDATE shop.orders o
SET total_amount = t.subtotal + o.shipping_fee - o.discount_amount
FROM (
    SELECT order_id, sum(quantity * unit_price - discount) AS subtotal
    FROM shop.order_items
    GROUP BY order_id
) AS t
WHERE t.order_id = o.order_id;

-- ------------------------------------------------------------
-- 支付记录
-- ------------------------------------------------------------
INSERT INTO shop.payments (order_id, paid_at, amount, method, status, transaction_ref)
SELECT
    o.order_id,
    o.paid_at,
    o.total_amount,
    (ARRAY['微信支付','支付宝','银行卡','礼品卡'])[1 + (o.order_id % 4)],
    CASE WHEN o.status = '已退款' THEN '已退款' ELSE '成功' END,
    'PAY-' || lpad(o.order_id::text, 6, '0')
FROM shop.orders o
WHERE o.paid_at IS NOT NULL;

-- ------------------------------------------------------------
-- 评论：从已完成订单中挑选一部分，避免同一顾客重复评论同一本书
-- ------------------------------------------------------------
INSERT INTO shop.reviews (book_id, customer_id, rating, title, content, created_at, helpful_votes)
SELECT DISTINCT ON (oi.book_id, o.customer_id)
    oi.book_id,
    o.customer_id,
    (3 + (o.order_id % 3))::smallint,
    CASE o.order_id % 3
        WHEN 0 THEN '内容扎实，值得反复翻看'
        WHEN 1 THEN '适合入门，也适合查漏补缺'
        ELSE '有一些亮点，个别章节偏浅'
    END,
    CASE o.order_id % 3
        WHEN 0 THEN '从下单到读完用了两周，案例贴近实际工作。'
        WHEN 1 THEN '结构清楚，例子能直接运行。'
        ELSE '整体不错，希望后续版本补充更多案例。'
    END,
    o.completed_at + INTERVAL '5 days',
    (o.order_id % 17)::integer
FROM shop.orders o
JOIN shop.order_items oi ON oi.order_id = o.order_id
WHERE o.status = '已完成'
  AND o.order_id % 3 <> 0
ORDER BY oi.book_id, o.customer_id, o.order_id;

-- 补充几条来自其他顾客的评论，丰富评分分布
INSERT INTO shop.reviews (book_id, customer_id, rating, title, content, created_at, helpful_votes)
VALUES
(1, 12, 5, 'SQL 进阶必读', '执行计划部分讲得很透。', TIMESTAMPTZ '2026-02-10 10:00:00+08', 12),
(2, 1, 5, '内核入门好书', 'MVCC 与锁的章节值得多读几遍。', TIMESTAMPTZ '2026-03-18 14:30:00+08', 9),
(8, 4, 4, '节奏偏快但内容好', '需要一点系统编程基础。', TIMESTAMPTZ '2026-04-02 09:15:00+08', 4),
(19, 14, 5, '孩子很喜欢', '插画和文字都很克制。', TIMESTAMPTZ '2026-05-20 20:00:00+08', 6),
(24, 9, 4, '故事有画面感', '长安的细节写得不错。', TIMESTAMPTZ '2026-06-11 11:45:00+08', 3)
ON CONFLICT (book_id, customer_id) DO NOTHING;

-- ------------------------------------------------------------
-- 期初库存流水
-- ------------------------------------------------------------
INSERT INTO shop.inventory_movements (book_id, change_qty, reason, created_at, created_by)
SELECT book_id, stock, '期初库存', TIMESTAMPTZ '2024-01-01 09:00:00+08', 'system'
FROM shop.books;

-- ------------------------------------------------------------
-- 促销活动（tstzrange，左闭右开）
-- ------------------------------------------------------------
INSERT INTO shop.promotions (promotion_id, name, store_id, discount_rate, min_amount, valid_period, is_active) VALUES
(1, '年末读书节',       NULL, 0.15, 120.00, tstzrange(TIMESTAMPTZ '2026-12-01 00:00:00+08', TIMESTAMPTZ '2027-01-05 00:00:00+08', '[)'), true),
(2, '上海店周末特惠',   2,    0.10,  80.00, tstzrange(TIMESTAMPTZ '2026-12-10 00:00:00+08', TIMESTAMPTZ '2026-12-31 00:00:00+08', '[)'), true),
(3, '成都店周年庆',     4,    0.20, 150.00, tstzrange(TIMESTAMPTZ '2026-11-01 00:00:00+08', TIMESTAMPTZ '2026-11-30 00:00:00+08', '[)'), false),
(4, '北京店会员日',     1,    0.12, 100.00, tstzrange(TIMESTAMPTZ '2026-12-18 00:00:00+08', TIMESTAMPTZ '2026-12-20 00:00:00+08', '[)'), true),
(5, '华南寒假阅读季',   3,    0.08,  50.00, tstzrange(TIMESTAMPTZ '2027-01-10 00:00:00+08', TIMESTAMPTZ '2027-02-20 00:00:00+08', '[)'), true),
(6, '夏季清仓',         NULL, 0.30, 200.00, tstzrange(TIMESTAMPTZ '2026-06-01 00:00:00+08', TIMESTAMPTZ '2026-06-30 00:00:00+08', '[)'), false);

-- ------------------------------------------------------------
-- 礼品卡
-- ------------------------------------------------------------
INSERT INTO shop.gift_cards (card_no, customer_id, balance, status, created_at) VALUES
('GC-1001', 1,  500.00, 'active', TIMESTAMPTZ '2025-12-25 10:00:00+08'),
('GC-1002', 4,  200.00, 'active', TIMESTAMPTZ '2026-01-10 11:00:00+08'),
('GC-1003', 8,    0.00, 'used',   TIMESTAMPTZ '2026-02-14 12:00:00+08'),
('GC-1004', 12, 300.00, 'active', TIMESTAMPTZ '2026-03-01 09:00:00+08'),
('GC-1005', 2,  100.00, 'frozen', TIMESTAMPTZ '2026-04-01 15:00:00+08'),
('GC-1006', NULL, 800.00, 'active', TIMESTAMPTZ '2026-05-20 16:00:00+08'),
('GC-1007', 9,  150.00, 'active', TIMESTAMPTZ '2026-06-18 18:00:00+08'),
('GC-1008', 14, 250.00, 'active', TIMESTAMPTZ '2026-07-07 08:00:00+08');

-- ------------------------------------------------------------
-- 订单事件（JSONB 载荷）
-- ------------------------------------------------------------
INSERT INTO shop.order_events (order_id, event_type, payload, occurred_at)
SELECT order_id, 'ORDER_CREATED',
       jsonb_build_object('channel', channel, 'amount', total_amount, 'status', status),
       ordered_at
FROM shop.orders;

INSERT INTO shop.order_events (order_id, event_type, payload, occurred_at)
SELECT order_id, 'PAYMENT_SUCCEEDED',
       jsonb_build_object('amount', total_amount, 'currency', currency),
       paid_at
FROM shop.orders
WHERE paid_at IS NOT NULL;

INSERT INTO shop.order_events (order_id, event_type, payload, occurred_at)
SELECT order_id, 'SHIPMENT_CREATED',
       jsonb_build_object('store_id', store_id, 'carrier', '示例快递'),
       shipped_at
FROM shop.orders
WHERE shipped_at IS NOT NULL;

INSERT INTO shop.order_events (order_id, event_type, payload, occurred_at)
SELECT order_id, 'ORDER_COMPLETED',
       jsonb_build_object('completed', true),
       completed_at
FROM shop.orders
WHERE completed_at IS NOT NULL;

INSERT INTO shop.order_events (order_id, event_type, payload, occurred_at)
SELECT order_id, 'ORDER_CANCELLED',
       jsonb_build_object('reason', '顾客取消'),
       cancelled_at
FROM shop.orders
WHERE status = '已取消' AND cancelled_at IS NOT NULL;

INSERT INTO shop.order_events (order_id, event_type, payload, occurred_at)
SELECT order_id, 'ORDER_REFUNDED',
       jsonb_build_object('reason', '售后退款', 'refund_amount', total_amount),
       cancelled_at
FROM shop.orders
WHERE status = '已退款' AND cancelled_at IS NOT NULL;

-- ------------------------------------------------------------
-- 重置显式插入过的 identity 序列
-- ------------------------------------------------------------
SELECT setval(pg_get_serial_sequence('shop.stores', 'store_id'), (SELECT max(store_id) FROM shop.stores));
SELECT setval(pg_get_serial_sequence('shop.categories', 'category_id'), (SELECT max(category_id) FROM shop.categories));
SELECT setval(pg_get_serial_sequence('shop.publishers', 'publisher_id'), (SELECT max(publisher_id) FROM shop.publishers));
SELECT setval(pg_get_serial_sequence('shop.authors', 'author_id'), (SELECT max(author_id) FROM shop.authors));
SELECT setval(pg_get_serial_sequence('shop.books', 'book_id'), (SELECT max(book_id) FROM shop.books));
SELECT setval(pg_get_serial_sequence('shop.customers', 'customer_id'), (SELECT max(customer_id) FROM shop.customers));
SELECT setval(pg_get_serial_sequence('shop.employees', 'employee_id'), (SELECT max(employee_id) FROM shop.employees));
SELECT setval(pg_get_serial_sequence('shop.promotions', 'promotion_id'), (SELECT max(promotion_id) FROM shop.promotions));

COMMIT;
ANALYZE;
