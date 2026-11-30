# IBA6151 PostgreSQL 实施与验收手册

电池护照与梯次利用租赁系统使用 PostgreSQL 17 实现。整合 SQLite 快照提供可复现的基线数据，PostgreSQL 负责约束、查询和多会话事务。课程要求将数据库实现及数据使用讨论纳入项目报告和展示。本手册提供实施部分的操作步骤和证据。

## 从空库重建

准备 PostgreSQL 17 和 `btree_gist` 扩展、Python 3.11、可从终端调用的 `psql` 和 `createdb`。启动本地 PostgreSQL，用有权创建数据库及启用扩展的账号执行。先进入仓库或附件的根目录，按本机设置连接。

```bash
python3.11 -m venv .venv
source .venv/bin/activate
python -m pip install -r requirements.txt

unset DATABASE_URL
export PGHOST=127.0.0.1 PGPORT=5432
export PGUSER="$(id -un)" PGDATABASE=iba6151_demo PGTZ=Asia/Shanghai
createdb "$PGDATABASE"
bash scripts/pg_rebuild.sh
```

将 `PGUSER` 改为实际的 PostgreSQL 账号。使用连接串时，设置带数据库名的 `DATABASE_URL`。连接串中提供的值优先于相应的 `PG*` 设置。密码通过 libpq 的本机配置管理。

重建脚本先在事务内创建模式、约束、视图及索引，再按外键依赖全量导入参考快照，最后核对数据、视图、查询及写入约束。遇到错误会立即退出。目标库已有对象时，脚本会在建表前退出。若一次尝试已完成建表，使用另一个空库重试。

## 既有 PostgreSQL 数据库升级

按交付包版本选择入口。在备份恢复出的副本上以对象所有者执行。每个升级脚本在独立事务中锁定涉及的表，检查历史数据后提交。遇到冲突或锁超时，当前步骤会整体回滚。在副本上验证通过后，再安排实际库的维护窗口。

| 当前版本 | 运行顺序 |
|---|---|
| 11 月 29 日首版 | 先执行 `08_upgrade_from_20261129.sql` 升至 R2，再执行 `09_upgrade_from_r2.sql` 升至 R3 |
| R2 | 直接执行 `09_upgrade_from_r2.sql` |
| 全新空库 | 运行 `bash scripts/pg_rebuild.sh` 创建 R3 并导入课堂快照 |

```bash
# 仅首版需要先执行
psql -X -v ON_ERROR_STOP=1 -d "$PGDATABASE" -f sql/postgres/08_upgrade_from_20261129.sql
# 当前为 R2 时从这里开始
psql -X -v ON_ERROR_STOP=1 -d "$PGDATABASE" -f sql/postgres/09_upgrade_from_r2.sql
```

R3 核对实际租期内既有的安装和移出时间、在租组的所有方、已取消单据的交接记录，以及已关合同的实际归还与取消时间。旧库只有当前所有方和现存合同条款，过往已被覆盖的字段值无法从单份快照还原。升级后，使用权限分组的库由管理员执行第 07 号脚本。课堂回归使用固定示例及精确行数，适合在快照测试库运行。

## 验收和演示

完整重建应报告 **27 张表、32,691 行、14 个视图、40 项数据校验、6 条演示查询**。视图逐列逐值比对共 2,163 行。第 90 号测试覆盖基本约束、最佳匹配和取消状态，第 91 号验证放行证据、装配来源和维护子类型，第 93 号对比不同发生及登记时点的查询结果。Python 套件另测计划预约、实际交接、放行证据、出租期间换件以及合同确认与编辑的双会话冲突。

以下命令需连接已重建并导入原始快照的隔离库，可独立重复运行。

```bash
python scripts/pg_validate.py --database "$PGDATABASE"
python scripts/pg_verify_views.py --database "$PGDATABASE"
python scripts/pg_verify_queries.py --database "$PGDATABASE"
psql -X -v ON_ERROR_STOP=1 -f sql/postgres/90_negative_tests.sql -f sql/postgres/91_pack_integrity_tests.sql -f sql/postgres/93_as_of_tests.sql
python scripts/pg_test_lease_events.py --database "$PGDATABASE"
python scripts/pg_test_evidence_race.py --database "$PGDATABASE"
python scripts/pg_test_contract_terms.py --database "$PGDATABASE"
python scripts/pg_test_occupied_pack.py --database "$PGDATABASE"
python scripts/demo_concurrency.py --database "$PGDATABASE"
```

**课堂上可以演示两个写入场景。** 运行 `pg_test_occupied_pack.py`，观察逾期未还时转移所有权被拒、提前归还后在归还时刻同槽换件成功，以及补录更正不能把一次既有换件包进租期。运行 `pg_test_contract_terms.py`，观察同一份合同在草稿时可以改租期、确认后修改被拒，以及确认与改租期同时发生时两个会话的等待和结果。

普通回归执行后恢复课堂数据。要演示赢家**实际提交**，分别在一次性快照副本运行 `demo_concurrency.py`、`pg_test_lease_events.py` 或 `pg_test_contract_terms.py`，在原命令末尾加 `--commit-race`。各副本会保留胜出的正式合同、交接或期限调整。等待中的冲突操作会收到 `23P01 lease_contract_reservation_no_overlap`、`23P01 lease_actual_occupancy_no_overlap` 或 `23514 lease_item_terms_frozen`。放行证据试验则验证两份合格证据并发删除时至少保留一份。

六条演示查询的输入在各文件开头的 `parameters` 中。

```bash
for query in sql/postgres/queries/q0[1-6]_*.sql; do
    psql -X -v ON_ERROR_STOP=1 -P pager=off -f "$query" || break
done
```

| 查询 | 固定示例的验收结果 |
|---|---|
| q01 单元全链路 | `SIM-SN-000681` 贯通来源、检查匹配、评估 605、P04、`SIM-PACK-0007` 和租约 001。返还时间从 11/21 08:55 更正为 09:00。 |
| q02 用途资格库存 | P04 的 1,000 个电芯中 248 合格、502 不合格、250 待定。结果基于每个电芯最新评估的用途判定，包含已组包资产。 |
| q03 当前组成与检查 | `SIM-PACK-0020` 当前 4 个成员。SLOT-02 已换为安装记录 642，放行 `SIM-REL-00164` 匹配当前组成，并关联通过的 `SIM-INSP-00160`。 |
| q04 活跃租约到期 | 4 条尚未归还，`SIM-PACK-0015` 逾期 2 小时，另外 3 条在 30 天窗口内到期。 |
| q05 维护历史 | 23 条维护，22 条已完成、1 条进行中。5 组可按演示周期推算下次日期，`SIM-PACK-0007` 为 12/20 07:52。 |
| q06 单元生命周期 | `SIM-SN-000012` 有登记、所有权转移和更正三条记录，窗口函数计算相邻两段间隔。 |

q04 可调整 `parameters.snapshot_at`。也可调用 `lease_item_state_as_of(timestamptz)` 查看指定时点已发生并已登记的交接、归还和更正。以合同 001 为例，归还更正登记前显示旧时间 08:55，登记后显示 09:00。项目显示名称、所有权及草稿阶段的条款没有逐次版本，历史查询中的这些字段取自现存记录。正式合同的计划由确认时起冻结。租赁视图和默认时点查询沿用整合快照的 `2026-11-22 12:00:00+08:00`。q05 的 30 天是示例参数，从最近已完成的定期维护事件发生时刻推算。

## 两项业务规则的边界

- **电池组。** 从实际交接起，到有效归还时刻为止。计划到期不释放电池组，提前归还可提前释放。未归还的组冻结所有方和验证状态；如果已经登记未来归还，当前时刻仍在租期内也受保护。成员身份、位置和在组时段按实际区间 `[交接, 归还)` 核对。返回后可以换件，回填过去的安装、移出或删除仍须保全租期内组成。合法更正按其有效事件重新校验。
- **租约。** 先建草稿、填写明细，再确认。确认冻结合同号、双方、项目和确认时间，以及正式明细的组、行号、计划起止及来源。引用项目的运营方与用途也受保护。未履行的合同可按流程取消，已交接的明细须归还；关单时所有行都已归还或取消，且至少有一行实际履行。终态和已记录取消原因保留供查询。

## 索引与权限

PostgreSQL 共 60 个索引，含 27 个主键、24 个唯一约束、2 个排除约束及 7 个显式索引。另有 62 个外键。SQLite 的 59 个索引由 22 个主键、15 个唯一约束和 22 个显式索引构成。PostgreSQL 的外键和技术键使用其自身约束结构，显式索引集中覆盖按电芯查评估、安装及时间线、按组取最新放行、查未取消租赁的到期日及预约冲突。q06 建索引前为生命周期事件顺序扫描，建索引后自然使用 `lifecycle_event_unit_timeline_idx`。估算输入很小的 q04 选择顺序扫描。

权限设置是专用库的独立步骤，需要有权创建集群角色及授予对象权限的管理员执行。

```bash
psql -X -v ON_ERROR_STOP=1 -f sql/postgres/07_roles.sql
```

| `NOLOGIN` 角色 | 权限 |
|---|---|
| `iba6151_owner` | 对业务对象有可授予的管理权限。已建对象的 DDL 所有权由建库账号持有。 |
| `iba6151_app` | 可查询，维护项目及租约、追加租赁事件。可更新预约串行化所需的电池组字段。 |
| `iba6151_readonly` | 可查询业务表与视图。 |

管理员为合适的登录账号授予角色成员资格。可在有权切换角色的连接中用 `SET LOCAL ROLE iba6151_readonly` 验证读取租约状态及写入被拒绝。

## 数据来源与实现边界

- 业务快照的 1,000 个电芯身份、6,000 个诊断点、评估、组包、维护和租赁均属于模拟场景。60 条参考曲线记录来自 CC BY 4.0 数据集，指向外部 CSV 的列并保存摘要。703,657 个原始测点保存在数据集文件中。来源见 [数据审计](DATA_AUDIT.md)。
- 组包铭牌继承整合快照的演示取值，部分串联容量有偏差。报告中的业务分析可使用资格计数、租赁到期及生命周期追溯。
- PostgreSQL 用复合外键、检查约束、GiST 排除约束及事务结束校验覆盖交付验收的写入场景。SQLite 的其他工作流规则以及哪些由快照检查或视图提供，见 [规则迁移对照](POSTGRES_RULES.md)。

## 排查

| 信息 | 核对方式 |
|---|---|
| 找不到 `psql` 或 `createdb` | 将 PostgreSQL 安装目录下的 `bin` 加入 `PATH`。 |
| 连接失败或数据库不存在 | 先用相同 `PG*` 设置测试 `psql -X -c 'select current_database();'`，并核对目标库已经创建。 |
| `btree_gist` 无法启用 | 确认服务器含该扩展，且建库账号有权创建它。 |
| 提示目标库已有对象 | 改连新建的空库。 |
| 快照行数、视图或查询差异 | 查看失败项和 SQLSTATE，确认使用附件内原始 SQLite 快照及默认演示参数。 |
