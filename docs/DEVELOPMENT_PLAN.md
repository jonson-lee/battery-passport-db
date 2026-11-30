# DBMS 交付计划（PostgreSQL 实施）

**更新**：2026-11-26　**版本**：v2.0（范围收窄）　**周期**：2026-11-26 → 2026-12-04

**目标**：交付一个**可重建、可验证、可演示**的 PostgreSQL 数据库系统。

**本阶段不做**：课程报告、幻灯片、pre、Web 应用、贡献表。它们全部移到 §11「暂缓阶段」，等 DBMS 冻结后再启动。

> 单一事实源：本文件 + GitHub Issues（里程碑 `v1.0 DBMS 可交付`）。
> 实名对照与个人日历在本地 `../output/开发分工与排期_内部版_2026-11-26.md`；仓库内只用角色代号。

---

## 0 一页速览

| 项目 | 内容 |
|---|---|
| 交付物 | `sql/postgres/` + `scripts/pg_*.py` + `docs/POSTGRES_RUNBOOK.md`，一条命令重建 27 表全库 |
| 关键路径 | 环境与模式（11/27）→ 建表与导入（11/30 G1）→ 约束与校验（12/03 G2）→ 交付包（12/04 G3） |
| 人力 | 3 人：P1 DB/集成、P2 DDL/数据、P3 验证/演示 |
| 总预算 | **12.0 人日**，3 人分摊 5.0 / 4.0 / 3.0，10 天摊下来很宽裕 |
| 最大风险 | 44 个 SQLite 触发器迁移；**11/30 未跑通即切 SQLite 交付** |
| 完成线 | **12/04** 全库重建 + 40 项校验 + 6 条查询 + 运行手册 |
| 暂缓 | 报告、PPT、pre、Web 应用、贡献表（§11，最早 12/05 启动） |

---

## 1 “可交付”的定义（DoD）

DBMS 交付物必须同时满足以下六条，缺一条都不算完成：

| # | 标准 | 验证方式 |
|---|---|---|
| 1 | **一条命令重建**：干净数据库 → 27 表 + 14 视图 + 约束/索引 + 数据 | `bash scripts/pg_rebuild.sh` 退出码 0 |
| 2 | **对象齐全**：27 表、14 视图、索引、角色、必要的触发器 | `\dt` / `\dv` / `\di` 清单与 SQLite 版对齐 |
| 3 | **数据一致**：逐表行数与 `data/final/IBA6151_Integrated.sqlite` 相同 | `scripts/pg_validate.py` 行数段全绿 |
| 4 | **完整性可证**：40 项 P0 校验 + 至少 5 个反例被数据库拒绝 | 校验脚本全绿；负例测试全部报错 |
| 5 | **可演示**：6 条业务查询返回预期结果；1 个并发/事务演示 | `queries/q01–q06` + `demo_concurrency.py` |
| 6 | **可交接**：运行手册写清安装、重建、校验、已知问题 | `docs/POSTGRES_RUNBOOK.md` 按步骤可复现 |

> 交付物不包含任何前端页面。演示用 `psql` 和脚本输出，足够证明数据库行为。

---

## 2 技术基线（冻结）

| 层 | 选型 | 说明 |
|---|---|---|
| 数据库 | PostgreSQL 17（Postgres.app） | 本地单实例；不做分布式 |
| 驱动 | Python 3.11 + `psycopg[binary]` 3.x | 只用于导入/校验/演示脚本，不用 ORM |
| SQL | 手写 `.sql`，按序号执行 | 模式、约束、视图、索引、查询全部外置 |
| 客户端 | DataGrip 或 DBeaver CE | 看结构、跑查询、截 EXPLAIN |
| 版本 | Git + GitHub | `main` 可重建；全部走 PR |
| 环境 | `DATABASE_URL` + `.env` | 凭据不入库 |

**明确不做**：ORM、Web 框架、前端构建、Docker、云数据库、ML。理由：本阶段只交付数据库。

---

## 3 仓库结构（本阶段相关部分）

```
battery-passport-db/
├── docs/
│   ├── DEVELOPMENT_PLAN.md     # 本文件：DBMS 交付范围
│   ├── RELATIONAL_MODEL.md     # 27 表关系模型：键、函数依赖、范式与约束
│   └── POSTGRES_RUNBOOK.md     # 安装、重建、校验、排错
├── sql/
│   ├── section4_*.sql          # 现有 SQLite 版，只读参考
│   └── postgres/
│       ├── 00_schema.sql       # psql 入口，按依赖建表、约束、视图、索引
│       ├── 01_upstream.sql     # 第①–③板块 16 表
│       ├── 02_module4.sql      # 第④板块 7 表
│       ├── 02_module5.sql      # 第⑤板块 4 表，在模块④之后执行
│       ├── 03_constraints.sql  # 跨模块外键与组目标 CHECK
│       ├── 04_assessment_integrity.sql  # 最佳匹配与评估引用
│       ├── 04_pack_integrity.sql        # 放行证据桥与维护子类型
│       ├── 04_lease_events.sql          # 交接/归还事实与只追加
│       ├── 04_contract_terms.sql        # 合同冻结、关单与预约
│       ├── 04_occupied_pack.sql         # 出租期间资产保护
│       ├── 05_views.sql        # 14 视图
│       ├── 06_indexes.sql      # 业务索引
│       ├── 07_roles.sql        # 3 个角色
│       ├── 08_upgrade_from_20261129.sql  # 旧库事务升级
│       ├── 09_upgrade_from_r2.sql
│       ├── 90_negative_tests.sql
│       ├── 91_pack_integrity_tests.sql
│       ├── 93_as_of_tests.sql
│       └── queries/q01–q06.sql
├── scripts/
│   ├── pg_import.py            # SQLite final → PG（COPY）
│   ├── pg_verify_integrity.py  # 六类完整性回归和双连接租约验收
│   ├── pg_verify_views.py      # 与 SQLite 逐个核对 14 个视图
│   ├── pg_verify_queries.py    # 对照 q01–q06 的默认演示结果
│   ├── pg_validate.py          # 40 项 P0 校验
│   ├── pg_rebuild.sh           # 空库 → 建模式 → 导入 → 完整性验收
│   └── demo_concurrency.py     # 两会话抢同一租约
└── data/final/                 # 27 表参考库（只读事实源）
```

**命名**：SQL 两位序号；查询 `q01_资产追溯.sql`；分支 `feat/pg-schema`、`data/pg-import`、`db/constraints`。
**数据规则**：`data/raw/`、`data/part3_handover/`、`*.zip` 不入库；数据库日志文件不入库。

PostgreSQL 使用 `public` 中的小写标识符，沿用 SQLite 的拼写。例如 `DiagnosticTest` 在 PostgreSQL 目录中登记为 `diagnostictest`。`00_schema.sql` 启用 `btree_gist`，依次创建各模块的表、添加跨模块外键并创建视图。执行角色需要有权在目标库创建该扩展。

---

## 4 开发流程（每个任务的六步）

```
认领 Issue → 建分支 → 本地自测 → 提 PR → 24h 内评审 → squash 合并 + 关 Issue
```

1. **认领**：Issue 下评论 `take`，加 `doing` 标签。一人同时只做一件事（WIP=1）。
2. **分支**：从最新 `main` 切出，生命周期 ≤ 2 天。
3. **自测**：DB 类任务必须在**空库**上从 `00_schema.sql` 重跑；数据类贴行数对比；查询类贴执行结果。
4. **PR**：标题 `[任务ID] 摘要`，正文用模板；单 PR ≤ 400 行（纯生成 SQL 除外）。
5. **评审**：24 小时内给结论，只看三件事：空库能否复现、是否破坏冻结接口、是否留下证据。
6. **合并**：squash merge，删分支，关 Issue。

**提交信息**：`<type>(<scope>): <摘要>`，type = feat/fix/docs/data/chore/test，scope = db/data/ops。

**每日节奏**：21:30 群里三行站会（昨天/今天/阻塞）；11/29、12/03 各一次 30 分钟同步会。

**冻结**：11/27 模式、12/01 查询与视图名、12/04 代码。冲突处理：一个文件一个 owner。

---

## 5 里程碑与门禁

| 门禁 | 日期 | 必须为真 | 未通过 |
|---|---|---|---|
| **G0 环境与模式** | 11/27 22:00 | PG 可连接；`00_schema.sql` 覆盖 27 表并在空库建表 | 次日 12:00 前仍不通过则缩小 MVP |
| **G1 建库与数据** | 11/30 22:00 | 27 表全部导入，逐表行数与 SQLite 一致 | **启动 SQLite 交付预案**（§8.1） |
| **G2 完整性与查询** | 12/03 22:00 | 约束/视图/索引完成；40 项校验全绿；6 条查询返回预期结果 | 砍非核心规则，只保 P0 |
| **G3 交付包** | 12/04 18:00 | 干净库一键重建成功；负例测试全部报错；运行手册可照做 | 冻结当前版本，缺陷写入“已知问题” |

**12/05 之后**：DBMS 已冻结，才允许启动 §11 的报告/PPT/应用；未冻结则继续修。

---

## 6 WBS 与排期

人日按 4–5 小时专注工作计。**总预算 12.0 人日，没有隐藏任务。**

| ID | 任务 | 产出 | 依赖 | 人日 | 主责 | 截止 |
|---|---|---|---|---:|---|---|
| M0-01 | 仓库整理、计划、Issue 看板 | 本文件 + Issue | — | 0.5 | P1 | 11/26 |
| M0-02 | PG 17 环境与连接规范 | 本地实例、`iba6151` 库、`.env.example` | — | 0.25 | P2 | 11/27 |
| M0-03 | 模式冻结 | `00_schema.sql`（27 表） | M0-01 | 1.0 | P1 | 11/27 |
| DB-01 | 上游 16 表 DDL | `01_upstream.sql` | M0-03 | 2.0 | P2 | 11/29 |
| DB-02 | 模块④ 7 表 DDL | `02_module4.sql` | M0-03 | 1.0 | P1 | 11/29 |
| DB-03 | 44 触发器分诊与重构 | `03_constraints.sql` + `04_*.sql` + 分诊表 | DB-01, DB-02 | 2.5 | P1 2.0 / P3 0.5 | 12/02 |
| DB-04 | 14 视图 + 6 条查询 | `05_views.sql` + `queries/q01–q06` | DB-01, DB-02 | 0.75 | P3 | 12/02 |
| DB-05 | 索引与角色 | `06_indexes.sql`、`07_roles.sql` | DB-04 | 0.5 | P2 | 12/03 |
| DB-06 | 并发/事务演示 | `demo_concurrency.py` + 输出记录 | DB-03 | 0.5 | P3 | 12/03 |
| DATA-01 | 27 表数据导入 | `scripts/pg_import.py` | M0-02 | 1.0 | P2 | 11/30 |
| DATA-02 | 40 项 P0 校验 | `scripts/pg_validate.py` | DATA-01 | 0.75 | P3 | 12/03 |
| DATA-03 | 一键重建 | `scripts/pg_rebuild.sh` | DATA-02 | 0.25 | P2 | 12/04 |
| TEST-01 | 负例与冒烟测试 | `90_negative_tests.sql` + 预期失败清单 | DB-03 | 0.5 | P3 | 12/04 |
| DEL-01 | 运行手册与交付包 | `docs/POSTGRES_RUNBOOK.md` + 交付清单 | 全部 | 0.5 | P1 | 12/04 |
| **合计** | | | | **12.0** | | |

**负载**：P1 5.0 / P2 4.0 / P3 3.0 人日。3 人 × 10 天 ≈ 0.4 可用率，**有约 30% 缓冲**，用于触发器超时和数据不一致。

**GitHub Issue 对照**：#16 M0-01、#17 M0-02、#18 M0-03、#19 DB-01、#20 DB-02、#21 DB-03、#22 DB-04、#23 DB-05、#24 DB-06、#25 DATA-01、#26 DATA-02、#27 DATA-03、#28 TEST-01、#29 DEL-01。暂缓：#8 应用、#10 报告、#11 幻灯片、#12 贡献表。

---

## 7 三人分工

### 7.1 原则

1. 按交付物分，不按板块分；三个角色包只通过 SQL 文件和脚本接口衔接。
2. 12/03 前三个人都压建库与完整性，不做任何 UI。
3. 一人一任务（WIP=1），任务 ≤ 1.5 天。
4. 接口冻结（11/27 模式、12/01 查询名、12/04 代码）。
5. 报告素材不写，但**证据要留**：EXPLAIN、行数、反例报错、并发截图，存 `output/evidence/`。

### 7.2 角色包

| 角色 | 定位 | 主责交付 | 需要的能力 | 人日 |
|---|---|---|---|---:|
| **P1** | DB 负责人 / 集成 | 模式冻结、模块④ DDL、约束与触发器、G0–G3 门禁、运行手册 | schema 设计、PL/pgSQL、评审、能拍板 | 5.0 |
| **P2** | DDL 与数据 | PG 环境、上游 16 表、索引/角色、导入、一键重建 | SQL、Python、数据核对 | 4.0 |
| **P3** | 验证与演示 | 视图与 6 条查询、40 项校验、负例测试、并发演示 | SQL、Python、严谨 | 3.0 |

> 人名由组长分配；P1 必须能对 schema 当场拍板。三个人都要能跑 `pg_rebuild.sh`，不能只有一个人会。

### 7.3 RACI

| 交付物 | R | A | C | I |
|---|---|---|---|---|
| PG 模式与 DDL | P1、P2 | P1 | — | 全员 |
| 约束与触发器 | P1、P3 | P1 | P2 | 全员 |
| 数据导入与校验 | P2、P3 | P1 | — | 全员 |
| 视图与查询 | P3、P2 | P1 | — | 全员 |
| 索引、角色、EXPLAIN | P2 | P1 | P3 | 全员 |
| 并发演示 | P3 | P1 | P2 | 全员 |
| 运行手册与交付包 | P1 | P1 | P2、P3 | 全员 |

### 7.4 逐日排期

| 日期 | P1 | P2 | P3 |
|---|---|---|---|
| 11/26 四 | M0-01 完成 | 读计划、领 M0-02 | 读计划、领 DB-03 分诊 |
| 11/27 五 | M0-03 模式冻结 | M0-02 环境 | 44 触发器分诊表 |
| 11/28 六 | DB-02 七表 DDL | DB-01 上游 DDL | 分诊表完成、测试清单 |
| 11/29 日 | DDL 联调、G1 预检 | DB-01 完成、导入试跑 | 查询草稿（q01–q03） |
| 11/30 一 | **G1** + DB-03 开工 | 全量导入 + 行数核对 | 行数独立复核 |
| 12/01 二 | DB-03 约束第一批 | `05_views.sql` | DATA-02 校验移植 |
| 12/02 三 | DB-03 约束冻结 | 索引与角色 | q01–q06 定稿 |
| 12/03 四 | **G2** + 修复 | 重建脚本 | 40 项全绿 + 并发演示 |
| 12/04 五 | **G3** 运行手册 + 交付包 | 干净库最终重建 | 负例与冒烟测试 |
| 12/05 起 | 缓冲 / 视情况启动报告 | 缓冲 | 缓冲 |

---

## 8 范围与止损

### 8.1 G1 未通过时的 SQLite 交付预案

1. 停止 PG 迁移，冻结 `data/final/IBA6151_Integrated.sqlite` 为**正式交付库**。
2. P1 改 README 的 “Implementation DBMS” 表述；P3 把并发演示改为“触发器一致性”说明。
3. P2、P3 转 SQLite 版校验、查询与运行手册；PG 工作降级为附录。
4. 11/30 22:30 前由 P1 在群内宣布，写入 `DECISIONS.md`。

**决策原则：宁可交一个完整可运行的 SQLite 库，也不交一个半成品 PostgreSQL。**

### 8.2 为 3 人砍掉的（相对原 5 人全量计划）

| 项 | 原计划 | 本阶段 | 去向 |
|---|---|---|---|
| Web 应用 5 页 | 5 页 + 查询页 | **不做** | 暂缓 §11 |
| 演示查询 | 8 条 | **6 条**（q07/q08 加分） | 暂缓或加分 |
| 校验套件 | 72 项 | **40 项 P0** | 后续补 |
| 权限 | 角色 + RLS | **3 个角色，不做 RLS** | 后续补 |
| 触发器 | 44 个尽量迁移 | **只保 P0**，其余写“未完成” | 报告里如实写 |
| 报告/PPT/pre | 2 周 | **不做** | 暂缓 §11 |
| 贡献表 | 12/11 | **不做** | 暂缓 §11 |

---

## 9 风险登记

| ID | 风险 | 概率 | 影响 | 缓解 | 触发条件 | 负责人 |
|---|---|---|---|---|---|---|
| R1 | 44 个触发器迁移超时 | 高 | 高 | 先分诊，声明式优先；只保 P0 | 12/02 未完成 70% | P1 |
| R2 | 数据导入行数/键值不一致 | 中 | 高 | 先核对 4 张共享表键值；导入前 dry-run | 任一表行数不符 | P2 |
| R3 | 队友不熟 Git/PR | 中 | 中 | 11/27 晚 30 分钟培训；只改自己文件 | 首次 PR 冲突 | P1 |
| R4 | 展示日期冲突 | 高 | 低 | 本阶段不排展示；只按 12/04 冻结 | 教师通知 | P1 |
| R5 | 报告/PPT 提前插队 | 中 | 高 | 12/04 前不排任何文档任务；有人提就记到 §11 | 12/04 前写报告 | P1 |
| R6 | 个人贡献证据不足 | 中 | 中 | Issue + PR + 证据目录；12/04 后补章节 | 12/04 仍无记录 | P1 |

---

## 10 质量与验收

### 10.1 对象清单

| 类型 | 期望 | 检查 |
|---|---|---|
| 表 | 27 | `select count(*) from information_schema.tables where table_schema='public' and table_type='BASE TABLE'` |
| 视图 | 14 | `information_schema.views` |
| 触发器 | 分诊后保留的数量 | `information_schema.triggers` |
| 索引 | 60，构成见运行手册 | `pg_indexes` |
| 角色 | 3，可在专用库单独启用 | `\du` |

### 10.2 40 项 P0 校验（分组）

| 组 | 项数 | 例子 |
|---|---:|---|
| 行数与主键 | 8 | 27 表逐表行数；无空主键 |
| 外键完整性 | 6 | 组包成员必须存在；租约必须引用组 |
| 唯一性 | 6 | 同组同位置不重叠；评估唯一性 |
| 业务规则 | 12 | 未评估不能组包；释放必须有同组检查证据 |
| 数据类型/时间 | 4 | 时间可解析；电压范围合理 |
| 视图一致性 | 4 | 当前组成视图与基表一致 |

### 10.3 六条演示查询

| 编号 | 查询 | 验证点 |
|---|---|---|
| q01 | 单元全链路追溯 | 多表 JOIN 返回非空 |
| q02 | 某用途下资格库存 | 三种状态计数正确 |
| q03 | 电池组当前组成 + 检查证据 | 时间区间与当前态正确 |
| q04 | 活跃租约与 30 天内到期 | 日期运算与部分索引 |
| q05 | 维护历史与下次到期 | 子类型与事件表 |
| q06 | 单元生命周期时间线 | 窗口函数 |

### 10.4 负例测试（至少 5 条）

已实现的六类完整性验收见 [`pg_verify_integrity.py`](../scripts/pg_verify_integrity.py)，运行方法见附录 B。

1. 同组同位置插入重叠成员 → `EXCLUDE` 拒绝
2. 引用不存在的单元组包 → 外键拒绝
3. 未评估单元进入组包 → CHECK/触发器拒绝
4. 释放引用不同组的检查证据 → 触发器拒绝
5. 重复主键 → 唯一约束拒绝

---

## 11 暂缓阶段（12/05 之后，不在本计划内）

| 项 | 内容 | 预计 | 前置条件 |
|---|---|---|---|
| 报告（#10） | 五章 12–15 页，复用 System Overview | 2.0 人日 | DBMS G3 通过 |
| 幻灯片 / pre（#11） | ≤ 10 页 + 彩排 | 1.5 人日 | 报告初稿 |
| Web 应用（#8） | FastAPI 3 页 + 查询页 | 2.0 人日 | DBMS 冻结 |
| 贡献表 | 12/11 提交 | 0.5 人日 | 报告与展示完成 |

> 现在只记录、不排期。12/04 G3 通过后再单独开计划，避免挤占关键路径（R5）。

---

## 12 PR 模板

```markdown
## 关联
Closes #<issue>

## 改了什么
-

## 怎么验证
- [ ] 空库 `psql -v ON_ERROR_STOP=1 -f sql/postgres/00_schema.sql` 通过
- [ ] `python scripts/pg_validate.py` 全绿
- [ ] 行数 / EXPLAIN / 反例截图已附

## 风险
-
```

---

## 附录 A SQLite → PostgreSQL 转换决策

| SQLite 写法 | PostgreSQL | 决策 |
|---|---|---|
| `TEXT` 存 ISO8601（`+08:00`） | `timestamptz` | 导入 `::timestamptz`；统一 UTC 存储 |
| `TEXT` 业务主键（`BATT_001`、`SIM-PACK-0001`） | `text` | **不改 uuid 类型**，避免 27 表外键连锁改动 |
| `GLOB 'SIM-PACK-[0-9][0-9][0-9][0-9]'` | `~ '^SIM-PACK-[0-9]{4}$'` | 正则 |
| `julianday(x) IS NOT NULL` | 删除 | `timestamptz` 已保证 |
| `length(trim(x)) > 0` | `btrim(x) <> ''` | 或 `x ~ '\S'` |
| `RAISE(ABORT, ...)` 触发器 | `CHECK` / `EXCLUDE` / `PL/pgSQL` | 先声明式，后过程式 |
| `REAL` 电压/容量 | `numeric(10,4)` | 测量点用 `double precision` |
| `INTEGER` 0/1 | `boolean` | 语义化 |
| `PRAGMA foreign_keys = ON` | 删除 | PG 始终开启 |
| `datetime('now')` | `now()` | 统一时区 |

`lifecycle_event.occurred_at` 和 `lifecycle_event.recorded_at` 的历史值中有一部分未带偏移。按源库租赁规则，这些值以 `Asia/Shanghai` 解释。导入时显式补 `+08:00`，或在导入事务中设置该时区。`battery_unit_source.verified_at` 在源库只记录日期，对应 `date`。

**触发器分诊纪律**：每条先回答“能不能用约束表达”。能，改约束并写反例；不能，才写 `PL/pgSQL` 并在文件头注明理由。

## 附录 B 环境命令

```bash
brew install --cask postgres-app
createdb iba6151
psql -d iba6151 -c "select version();"

psql -v ON_ERROR_STOP=1 --single-transaction -d iba6151 -f sql/postgres/00_schema.sql
```

### G1 全量导入

在仓库根目录运行以下命令，使用一个新建的测试库。把 `your_postgres_role` 替换成本地数据库账号，并用同一角色建表和导入。导入需要表所有者权限来重置标识序列。

```bash
python3.11 -m venv .venv
source .venv/bin/activate
python3.11 -m pip install -r requirements.txt

unset DATABASE_URL
export PGHOST=127.0.0.1 PGPORT=5432 PGDATABASE=iba6151_g1 PGUSER=your_postgres_role
createdb "$PGDATABASE"
psql -v ON_ERROR_STOP=1 --single-transaction -f sql/postgres/00_schema.sql
python3.11 scripts/pg_import.py --dry-run
python3.11 scripts/pg_import.py
```

导入目标必须已建好 27 张表且每张表为空。脚本默认只读打开 `data/final/IBA6151_Integrated.sqlite`，也可通过 `--source PATH` 指定同结构的源库。连接参数按 `--database-url`、`DATABASE_URL`、PostgreSQL 的 `PG*` 环境变量依次取值。采用 `PG*` 时需显式设置 `PGDATABASE`。

脚本锁定目标表后，按 PostgreSQL 中立即校验的外键排列导入顺序。电池组和租赁明细先于引用它们的生命周期事件导入。评估的资格键由 PostgreSQL 生成，放行证据的电池组和组成时点由触发器从放行记录填充。

脚本在同一事务内导入数据、校验延迟约束和逐表行数，并重置标识序列。合同和明细可在同一事务中写入，确认合同的有效明细与预约冲突在事务结束前校验。`--dry-run` 完成检查后回滚，正式导入成功后提交。

### PostgreSQL 完整性验收

在上一步已导入整合快照的隔离测试库运行，沿用建库和导入角色。

```bash
python3.11 scripts/pg_verify_integrity.py --database "$PGDATABASE"
```

`--database` 使用其他 `PG*` 连接设置，也可改用 `--database-url` 明确传入连接串。验收覆盖生命周期引用、安装区间、成员资格、放行证据、确认合同明细及租约重叠。单连接检查回滚每条用例。双连接检查会确认第二笔事务等待第一笔，随后验证第一笔提交后第二笔收到重叠错误，并删除本轮测试的租约和明细。任一检查失败时脚本退出码为 1。

### 视图结果核对

```bash
python3.11 scripts/pg_verify_views.py --database "$PGDATABASE"
```

核对 14 个视图的名称、列顺序和全部结果行，保留重复行并统一时间戳表示。租赁视图沿用整合库的演示时点 `2026-11-22 12:00:00+08:00`。

### 一键重建与验收

创建一个空数据库，激活已安装 `requirements.txt` 的虚拟环境，并确保 `psql` 在 `PATH` 中。导出 `PGHOST`、`PGPORT`、`PGUSER` 和目标 `PGDATABASE` 后，在仓库根目录运行：

```bash
bash scripts/pg_rebuild.sh
```

也可用 `DATABASE_URL` 指定连接。它提供的连接参数优先于对应的 `PG*` 设置。脚本默认使用 `python3`，可用 `PG_REBUILD_PYTHON` 指定虚拟环境的解释器。

脚本依次在空库创建表、视图和索引，导入并分析全量数据，再执行 40 项校验、视图核对、q01–q06、SQL 负例和并发验收。发现已有对象时，脚本在建表前退出。阶段出错会立即停止。建表已完成后，如需从头重试，请创建新的空库。完整步骤、已知规则缺口和独立权限配置见 [运行手册](POSTGRES_RUNBOOK.md)。

`.env.example`：

```
DATABASE_URL=postgresql://iba6151_app@localhost:5432/iba6151
```
