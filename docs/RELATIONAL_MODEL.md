# 关系模型（Logical Design · Relational Models）

**项目**：电池护照与二次利用资格租赁数据库（IBA6151 Database Management, Fall 2026）
**版本**：v1.0 · 2026-11-30
**范围**：27 张关系表的主键、候选键、函数依赖、范式判定与完整性约束

**对应课程要求**：Group Project Requirement 第 3 项 *Logical design – relational models*（week 5–6）；教材 Coronel《Database Systems》Ch.9（不含 physical design / maintenance）；课堂 LN5（ER/EER → 关系映射，PDF 实页 50 的共享主键映射）与 LN6（函数依赖与 1NF/2NF/3NF，PDF 实页 16、24、31）。

> 本文只描述**逻辑设计**。ER/EER 见 [`data/final/Global_Integrated_ERD.pdf`](../data/final/Global_Integrated_ERD.pdf)，逐字段数据字典见 [`System_Overview_and_Database_Integration_ZH.pdf`](../data/final/System_Overview_and_Database_Integration_ZH.pdf)，物理实施、导入与复现见 [`POSTGRES_RUNBOOK.md`](POSTGRES_RUNBOOK.md)。**DDL 是最终事实源**：[`sql/postgres/`](../sql/postgres/)；本文与 DDL 不一致时以 DDL 为准。

---

## 1. 结论先行

- 五个业务模块映射为 **27 张关系表**：① 资产与来源 6 张、② 诊断与匹配 5 张、③ 使用资格 5 张、④ 组包与维护 7 张、⑤ 项目与租赁 4 张。
- 固定快照共 **32,691 行**；系统目录实测 **27 个主键、62 个外键（其中 13 个复合外键）、24 个 UNIQUE 约束（另有 1 个部分唯一索引）、137 个 CHECK、2 个区间排除约束、21 个触发器（7 个约束触发器）、60 个索引、14 个视图**。
- 主体表满足 3NF；**5 处有意的受约束冗余 + 2 处 JSON 多值列**在 §4.3–§4.4 单独说明。本文不把全库笼统概括为“3NF”，报告也不应这样写。
- 同类事实用同一套键连接：电芯 `unit_id`、组 `pack_id`、事件 `event_id`、合同明细 `lease_contract_item_id`。跨模块只引用这些主键，不复制业务语义。
- 空库重建、40 项数据校验、14 个视图逐行核对、6 条业务查询、SQL 负例与双会话并发验收均已通过（2026-11-30 复核）。

---

## 2. ER/EER → 关系的映射规则

### 2.1 实际采用的九条规则

| # | ER/EER 构造 | 本项目做法 | 实例 |
|---|---|---|---|
| 1 | 强实体 | 独立表，实体标识作主键 | `battery_unit(unit_id)`、`organization(organization_id)`、`battery_pack(pack_id)` |
| 2 | 1:N 联系（含角色） | 在 N 端放外键，角色写进列名 | `lease_contract.project_id`；`battery_pack.current_owner_org_id`；合同的 `lessor_org_id` / `lessee_org_id` 指向同一 `organization` |
| 3 | M:N 联系 | 独立关联表，两端键组成主键 | `battery_pack_unit`（组 × 电芯）；`service_release_inspection`（放行 × 检查） |
| 4 | 带属性的联系 / 历史 | 联系属性进关联表，并加时间区间 | `battery_pack_unit` 保存 `position_code`、`joined_at`、`removed_at`、安装依据与评估依据 |
| 5 | 1:1 / 可选参与 | 共享主键，或“唯一外键 + 共享键” | `battery_unit_curve_reference.unit_id` 既是 PK 又是 FK；`maintenance_event.maintenance_id` 沿用父事件键 |
| 6 | 部分特化（子类型） | 子表主键 = 父表主键，父表只生成“可被引用”的键 | `maintenance_event` 是 `lifecycle_event` 的维护子类型；`lease_event_detail` 是 `lease_out` / `lease_return` 的子类型 |
| 7 | 多值属性 | 优先独立表；保留源列清单时用受控 JSON | `testmeasurement` 把测点展开为行；`battery_unit_curve_reference.charge_curve_ids` 等保存源文件列清单（见 §4.3） |
| 8 | 时态事实 | 半开区间 `[joined_at, removed_at)` + 区间排除约束 | `battery_pack_unit` 的两条 `EXCLUDE USING gist`：同一电芯不重叠、同组同位置不重叠 |
| 9 | 可更正事实 | 只追加、不覆盖；更正用 `supersedes_event_id` 指向前一条 | `lease_event_detail` 的归还时间更正；`lifecycle_event` 上的只追加触发器 |

### 2.2 一条贯穿全部模块的例子

以主展示电芯 `SIM-SN-000681` 为例，键的链路是：

```
battery_unit.unit_id
  └─ battery_unit_source.unit_id ── data_source.source_id            （来源与许可）
  └─ diagnostictest.unit_id ── testmeasurement.(test_id,direction,point_no)
        └─ matchresult.(test_id,group_no) ── 两条参考曲线 curve_id
              └─ eligibility_assessment.(test_id,group_no) + (test_id,unit_id)
                    ├─ assessment_metric.assessment_id
                    └─ purpose_evaluation.(assessment_id,purpose_id)
  └─ battery_pack_unit.(assessment_id,unit_id) ── battery_pack.pack_id
        └─ pack_inspection.(inspection_code,pack_id,composition_as_of)
              └─ service_release_inspection.(release_code,inspection_code)
                    └─ service_release.release_code
                          └─ lease_contract_item.(lease_contract_item_id,pack_id)
                                └─ lifecycle_event.(lease_contract_item_id,battery_pack_id)
                                      └─ lease_event_detail.event_id
```

这条链路同时说明了三件事：**身份**（同一 `unit_id` 贯穿到底）、**证据**（检查与放行必须落在同一组、同一组成时点）、**事实**（交接与归还是带时间的事件，不是合同上的一个状态字段）。展示时用它从一颗电芯追到一次合同交接，比逐表念结构更清楚。

---

## 3. 27 张关系表

行数来自 `data/final/IBA6151_Integrated.sqlite`，与 PostgreSQL 重建结果一致。表中“主要键”只列识别行所必需的键，完整字段见数据字典。

### 3.1 模块① 资产与来源（6 张）

| 关系（主键） | 行数 | 一行代表 | 主要键与联系 |
|---|---:|---|---|
| `organization` (`organization_id`) | 20 | 一家机构；同一目录承担来源方、所有者、执行方、检查方、合同双方 | PK；`name`、`organization_type`；无外键 |
| `data_source` (`source_id`) | 10 | 一项外部数据来源 | PK；`publisher`、`license`、`source_url` |
| `battery_unit` (`unit_id`) | 1,000 | 一颗已登记或待登记电芯 | PK；候选键 `dataset_identifier`、(`identifier_namespace`,`external_identifier`)；FK `physical_source_org_id`、`current_owner_org_id` |
| `battery_unit_source` (`unit_source_id`) | 1,000 | 电芯与来源的一条证据 | PK；UQ (`unit_id`,`source_id`,`source_file`)；FK `unit_id`、`source_id` |
| `battery_unit_curve_reference` (`unit_id`) | 1,000 | 一颗电芯至多一条参考曲线分配 | PK = FK `unit_id`；源文件与列清单以 JSON 保存（§4.3） |
| `lifecycle_event` (`event_id`) | 1,241 | 一次通用事件；目标只能是电芯或电池组之一 | PK；FK `battery_unit_id`、`battery_pack_id`、`actor_org_id`、`from_owner_org_id`、`to_owner_org_id`、(`lease_contract_item_id`,`battery_pack_id`)；CHECK 目标 XOR |

### 3.2 模块② 诊断与匹配（5 张）

| 关系（主键） | 行数 | 一行代表 | 主要键与联系 |
|---|---:|---|---|
| `chargereferencecurve` (`curve_id`) | 30 | 一条公开充电参考曲线 | PK；UQ (`source_cell_ref`,`run_no`)；无外键 |
| `dischargereferencecurve` (`curve_id`) | 30 | 一条公开放电参考曲线 | 同上 |
| `diagnostictest` (`test_id`) | 1,000 | 一次诊断采样 | PK；FK `unit_id`；UQ (`test_id`,`unit_id`) 供复合外键使用 |
| `testmeasurement` (`test_id`,`direction`,`point_no`) | 6,000 | 一个电压测点 | 复合 PK；FK `test_id`；(方向, 点号) 限定在充电/放电各 1–3 |
| `matchresult` (`test_id`,`group_no`) | 3,000 | 一次测试下的一个成对匹配候选 | 复合 PK；FK `test_id`、`charge_curve_id`、`discharge_curve_id`；生成列 `best_group_no` + UQ；部分唯一索引保证每次测试至多一个最佳 |

### 3.3 模块③ 使用资格（5 张）

| 关系（主键） | 行数 | 一行代表 | 主要键与联系 |
|---|---:|---|---|
| `use_purpose` (`purpose_id`) | 10 | 一种二次利用用途 | PK；候选键 `purpose_code`、`purpose_name`、`priority_no`；CHECK `P01`–`P10` |
| `purpose_criterion` (`criterion_id`) | 29 | 某用途的一条版本化判定规则 | PK；FK `purpose_id`；阈值区间与权重 CHECK |
| `eligibility_assessment` (`assessment_id`) | 1,000 | 一颗电芯的一次完整评估 | PK；FK `unit_id`、`final_purpose_id`；复合 FK (`test_id`,`group_no`) → 仅最佳匹配；复合 FK (`test_id`,`unit_id`) → 测试与电芯一致；生成列 `assembly_eligible_unit_id` + UQ 供组包引用 |
| `assessment_metric` (`metric_id`) | 9,000 | 一次评估的一项指标值 | PK；FK `assessment_id`；UQ (`assessment_id`,`metric_name`) |
| `purpose_evaluation` (`assessment_id`,`purpose_id`) | 6,750 | 一次评估针对一种用途的结果 | 复合 PK；FK 两端；UQ (`assessment_id`,`rank_no`) |

### 3.4 模块④ 组包与维护（7 张）

| 关系（主键） | 行数 | 一行代表 | 主要键与联系 |
|---|---:|---|---|
| `battery_pack` (`pack_id`) | 160 | 一个可登记、检查、维护和租赁的电池组 | PK；UQ `pack_code`；FK `current_owner_org_id`；状态与原因 CHECK |
| `battery_pack_unit` (`pack_unit_id`) | 653 | 一颗电芯在某组某位置的一次安装历史 | PK；UQ (`pack_id`,`unit_id`,`occurrence_no`)；FK `pack_id`、`unit_id`、(`assessment_id`,`unit_id`)、4 个“作业/维护 × 加入/移出”来源（均带 `pack_id` 复合键）；2 个 `EXCLUDE` 区间约束 |
| `assembly_job` (`job_code`) | 175 | 一次实际开始的初装或重组作业 | PK；FK `pack_id`、`executor_org_id`、`maintenance_id`、(`maintenance_id`,`pack_id`) → 维护父事件 |
| `maintenance_event` (`maintenance_id`) | 23 | 一条生命周期事件的维护专属信息 | PK = FK `lifecycle_event.maintenance_parent_id`（仅组级、有执行方的 `maintenance` 事件生成该键） |
| `pack_inspection` (`inspection_code`) | 175 | 对某组某次实际组成的一次检查 | PK；UQ (`inspection_code`,`pack_id`,`composition_as_of`)；FK `pack_id`、`inspector_org_id`、(`triggered_by_job_code`,`pack_id`)、(`triggered_by_maintenance_id`,`pack_id`) |
| `service_release` (`release_code`) | 179 | 对某组某组成、某用途的一次允许/拒绝/暂缓决定 | PK；UQ (`release_code`,`pack_id`,`composition_as_of`)；FK `pack_id`、`responsible_org_id`、`purpose_id` |
| `service_release_inspection` (`release_code`,`inspection_code`) | 175 | 一次决定引用的一份检查证据 | 复合 PK；两个复合 FK 同时绑定 `pack_id` 与 `composition_as_of` |

### 3.5 模块⑤ 项目与租赁（4 张）

| 关系（主键） | 行数 | 一行代表 | 主要键与联系 |
|---|---:|---|---|
| `storage_project` (`project_id`) | 3 | 一个储能项目 | PK；FK `operator_org_id`、`purpose_id` |
| `lease_contract` (`contract_id`) | 7 | 一份租赁合同 | PK；UQ `contract_no`；FK `project_id`、`lessor_org_id`、`lessee_org_id`；状态与日期组合 CHECK |
| `lease_contract_item` (`lease_contract_item_id`) | 12 | 一条合同明细：为一个组预约一个计划时段 | PK；UQ (`contract_id`,`line_no`)、(`lease_contract_item_id`,`pack_id`)；FK `contract_id`、`pack_id` |
| `lease_event_detail` (`event_id`) | 9 | 一次交接或归还的租赁专属信息 | PK = FK `lifecycle_event.event_id`；FK `release_code`、`supersedes_event_id`；UQ `supersedes_event_id` |

### 3.6 关系模式（键级简写）

方括号内为主键，箭头为外键方向；省略非键属性。

```text
organization[organization_id]
data_source[source_id]
battery_unit[unit_id] → organization (physical_source_org_id, current_owner_org_id)
battery_unit_source[unit_source_id] → battery_unit, data_source
battery_unit_curve_reference[unit_id] → battery_unit
lifecycle_event[event_id] → battery_unit, battery_pack, organization (actor, from_owner, to_owner),
                             lease_contract_item (lease_contract_item_id, battery_pack_id)

chargereferencecurve[curve_id]
dischargereferencecurve[curve_id]
diagnostictest[test_id] → battery_unit
testmeasurement[test_id, direction, point_no] → diagnostictest
matchresult[test_id, group_no] → diagnostictest, chargereferencecurve, dischargereferencecurve

use_purpose[purpose_id]
purpose_criterion[criterion_id] → use_purpose
eligibility_assessment[assessment_id] → battery_unit, use_purpose,
                                         matchresult (test_id, best_group_no),
                                         diagnostictest (test_id, unit_id)
assessment_metric[metric_id] → eligibility_assessment
purpose_evaluation[assessment_id, purpose_id] → eligibility_assessment, use_purpose

battery_pack[pack_id] → organization
battery_pack_unit[pack_unit_id] → battery_pack, battery_unit,
                                  eligibility_assessment (assessment_id, assembly_eligible_unit_id),
                                  assembly_job ×2 (join/remove, + pack_id),
                                  lifecycle_event ×2 (join/remove, + pack_id)
assembly_job[job_code] → battery_pack, organization,
                         lifecycle_event (maintenance_id, pack_id) → (event_id, battery_pack_id)
maintenance_event[maintenance_id] → lifecycle_event (maintenance_parent_id)
pack_inspection[inspection_code] → battery_pack, organization,
                                   assembly_job (triggered_by_job_code, pack_id),
                                   lifecycle_event (triggered_by_maintenance_id, pack_id)
                                   → (event_id, battery_pack_id)
service_release[release_code] → battery_pack, organization, use_purpose
service_release_inspection[release_code, inspection_code]
    → service_release (release_code, pack_id, composition_as_of)
    → pack_inspection (inspection_code, pack_id, composition_as_of)

storage_project[project_id] → organization, use_purpose
lease_contract[contract_id] → storage_project, organization (lessor, lessee)
lease_contract_item[lease_contract_item_id] → lease_contract, battery_pack
lease_event_detail[event_id] → lifecycle_event, service_release, lease_event_detail (supersedes_event_id)
```

### 3.7 表名对照

SQLite 快照保留部分 CamelCase 表名；PostgreSQL 在 `public` 中使用小写标识符，不改变拼写。报告和数据字典统一用大写逻辑名，SQL 用实际名。

| 逻辑名 / SQLite | PostgreSQL |
|---|---|
| `DiagnosticTest` | `diagnostictest` |
| `TestMeasurement` | `testmeasurement` |
| `ChargeReferenceCurve` | `chargereferencecurve` |
| `DischargeReferenceCurve` | `dischargereferencecurve` |
| `MatchResult` | `matchresult` |
| `BATTERY_UNIT` | `battery_unit` |
| 其余大写表 | 同名小写 |

---

## 4. 键、函数依赖与范式

### 4.1 主键与候选键

每张表有且仅有一个主键（27 个 PK 约束）。除主键外，以下唯一约束承担候选键或“供复合外键引用”的键：

| 表 | 主键 | 其他候选键 / 受唯一约束的键 | 说明 |
|---|---|---|---|
| `battery_unit` | `unit_id` | `dataset_identifier`；( `identifier_namespace`,`external_identifier`) | 外部编号可为空；命名空间与外部号成对出现 |
| `battery_unit_source` | `unit_source_id` | (`unit_id`,`source_id`,`source_file`) | 同一来源文件可保留多条证据 |
| `battery_unit_curve_reference` | `unit_id` | — | 1:1，主键即外键 |
| `use_purpose` | `purpose_id` | `purpose_code`；`purpose_name`；`priority_no` | 代理键 + 三个业务键 |
| `diagnostictest` | `test_id` | (`test_id`,`unit_id`) | 复合键专门供 `eligibility_assessment` 使用 |
| `matchresult` | (`test_id`,`group_no`) | (`test_id`,`best_group_no`)；部分唯一 `(test_id) WHERE is_best` | 每次测试至多一个 `is_best` |
| `eligibility_assessment` | `assessment_id` | (`assessment_id`,`assembly_eligible_unit_id`) | 生成键只在 `final` 且用途为 P01–P09 时出现 |
| `assessment_metric` | `metric_id` | (`assessment_id`,`metric_name`) | 一次评估每个指标一行 |
| `purpose_evaluation` | (`assessment_id`,`purpose_id`) | (`assessment_id`,`rank_no`) | 合格用途的排名唯一 |
| `battery_pack` | `pack_id` | `pack_code` | 内部键与业务编码分离 |
| `battery_pack_unit` | `pack_unit_id` | (`pack_id`,`unit_id`,`occurrence_no`) | `occurrence_no` 区分拆下再装回 |
| `pack_inspection` | `inspection_code` | (`inspection_code`,`pack_id`,`composition_as_of`) | 复合键锁定“组 + 组成时点” |
| `service_release` | `release_code` | (`release_code`,`pack_id`,`composition_as_of`) | 同上 |
| `lease_contract` | `contract_id` | `contract_no` | |
| `lease_contract_item` | `lease_contract_item_id` | (`contract_id`,`line_no`)；(`lease_contract_item_id`,`pack_id`) | 后者供 `lifecycle_event` 复合外键使用 |
| `lease_event_detail` | `event_id` | `supersedes_event_id`（可空唯一） | 一条事实最多被更正一次，避免分叉 |
| 其余表 | 单列主键 | — | |

### 4.2 函数依赖

四条核心依赖，足以解释绝大部分规范化取舍：

| # | 函数依赖 | 业务含义 | 在何处体现 |
|---|---|---|---|
| FD1 | `organization_id → name, organization_type` | 机构名称与类型由主数据维护 | 合同只存机构键，改名不必逐份更新 |
| FD2 | (`test_id`,`direction`,`point_no`) → `elapsed_time_s`, `voltage_v` | 测值由“哪次测试、哪个方向、第几个点”唯一决定 | `testmeasurement` 的复合主键 |
| FD3 | (`assessment_id`,`purpose_id`) → `score`, `is_eligible`, `rank_no`, `fail_reason` | 同一评估对不同用途可有不同结果 | `purpose_evaluation` 的复合主键 |
| FD4 | `test_id → unit_id` | 一次测试只属于一颗电芯 | `diagnostictest`；评估表另存 `unit_id` 并用复合外键校验 |

另有若干“键 → 该行属性”的平凡依赖，以及为约束而保留的派生依赖：

- `inspection_code → pack_id, composition_as_of`，`release_code → pack_id, composition_as_of`：这是 `service_release_inspection` 复制两列的依据（§4.4）。
- `lease_contract_item_id → pack_id`：这是 `lifecycle_event.battery_pack_id` 可由明细推出的原因（§4.4）。
- `assessment_id → test_id → unit_id`：这是 `eligibility_assessment.unit_id` 的传递依赖（§4.4）。
- `contract_id → project_id, lessor_org_id, lessee_org_id`；(`contract_id`,`line_no`) → `pack_id`, 计划起止。

### 4.3 范式判定

按 LN6 的三步判据逐项检查（PDF 实页 16、24、31）：

**1NF（原子值）。** 主体表的所有列都是单一值；复合主键各列语义独立。两处有意保留的多值列为：

1. `battery_unit_curve_reference.charge_curve_ids` / `discharge_curve_ids`：JSON 数组，保存公开源文件中电压列标签的有序清单（每颗电芯每组 3 个，共 6,000 个标签）。
2. `battery_unit_source.screening_details_json`：筛查明细 JSON。

这两列**不满足严格 1NF**。保留原因是它们记录的是“源文件里有哪些列”的原始定位，不是可独立查询的业务实体；若报告需要按单个标签连接或校验，应拆出 `battery_unit_curve_column(unit_id, direction, column_no, column_label)` 子表。当前按标签查询为 0 条命中（没有表直接以标签作外键），所以不把这两列当作可连接键使用。`battery_pack.design_requirements`、`nameplate_ratings` 是文档引用（单值），不属于多值属性。

**2NF（消除部分依赖）。** 四个复合主键表逐一检查：

- `testmeasurement(test_id,direction,point_no)`：`elapsed_time_s`、`voltage_v` 需要完整三点才能定位，`test_id` 单独不能决定测值，`direction` 单独也不能；无部分依赖。
- `matchresult(test_id,group_no)`：两条曲线、时间窗、RMSE 都由“测试 + 候选组”共同决定；无部分依赖。
- `purpose_evaluation(assessment_id,purpose_id)`：分数、资格、排名由“评估 + 用途”共同决定；无部分依赖。
- `service_release_inspection(release_code,inspection_code)`：没有非键属性；**但其复制的 `pack_id`、`composition_as_of` 只由 `release_code`（或 `inspection_code`）单独决定，构成部分依赖**。这是为“同一组、同一组成”而做的有意冗余，见 §4.4。

**3NF（消除非主属性对键的传递依赖）。** 主体表满足；三处受约束的例外：

1. `eligibility_assessment.unit_id`：`assessment_id → test_id → unit_id`，`unit_id` 是非主属性，严格说违反 3NF。
2. `lifecycle_event.battery_pack_id`：当事件是租赁事实时，`lease_contract_item_id → pack_id`，`battery_pack_id` 由明细传递决定。
3. `eligibility_assessment.final_purpose_id` / `final_score`：最终用途与分数是 `purpose_evaluation` 的“选中结果”，属于派生缓存；数据库只校验状态与空值组合，未强制与逐用途结果逐行相等。

`battery_pack_unit.unit_id` 由 `assessment_id` 决定，但 `unit_id` 本身是自然键 (`pack_id`,`unit_id`,`occurrence_no`) 的一部分，是主属性，因此不构成 3NF 违规；`assessment_id` 与 `unit_id` 的一致性由复合外键 `(assessment_id, unit_id) → eligibility_assessment(assessment_id, assembly_eligible_unit_id)` 保证。

**BCNF。** 在不考虑上述受控冗余与 JSON 列的前提下，多数表的每个非平凡决定因素都是候选键（如 `use_purpose` 的四个键、`battery_unit` 的两个外部编号键），可视为 BCNF；但本文不宣称 27 张表全部 BCNF——生成列、部分唯一索引和复合外键支撑的键不满足教科书式的“每个决定因素都是候选键”表述。

### 4.4 五处有意的受约束冗余

| # | 位置 | 理论判定 | 为什么保留 | 如何防止更新异常 |
|---|---|---|---|---|
| 1 | `service_release_inspection.pack_id`, `composition_as_of` | 对复合主键的部分依赖（违反 2NF） | 让“放行证据必须同组、同组成”成为**声明式复合外键**，而不是应用层检查 | 两个复合外键分别指向 `service_release(release_code,pack_id,composition_as_of)` 与 `pack_inspection(inspection_code,pack_id,composition_as_of)`；写入前由触发器从放行记录填充共享键；改任一端都会被拒绝 |
| 2 | `eligibility_assessment.unit_id` | 传递依赖（违反 3NF） | `battery_pack_unit` 需要 (`assessment_id`,`unit_id`) 这一个复合键同时证明“评估属于该电芯”和“评估可用于组包” | 复合外键 (`test_id`,`unit_id`) → `diagnostictest(test_id,unit_id)`；另一复合外键把评估与安装绑定；反例测试覆盖“张冠李戴”的评估 |
| 3 | `lifecycle_event.battery_pack_id` | 传递依赖（违反 3NF） | 事件表同时服务电芯事件与组事件；组键让外键、索引和“租赁事实必须指向明细”的检查更直接 | 复合外键 (`lease_contract_item_id`,`battery_pack_id`) → `lease_contract_item(lease_contract_item_id,pack_id)`；CHECK 要求租赁事件必须有明细 |
| 4 | `eligibility_assessment.final_purpose_id`, `final_score` | 派生缓存 | 报告与查询频繁读取“最终用途 + 分数”，避免每次连接 6,750 行逐用途结果 | 仅 CHECK 状态与空值组合（`draft`/`need_retest` 必须为空；`final` + P01–P09 必须有分数）；**没有**数据库级“与 `purpose_evaluation` 相等”的约束，这是已知边界，数据由生成脚本保证一致（750 条 final 中 25 条为 P10 兜底、无分数） |
| 5 | `battery_pack_unit.assessment_id` 与 `unit_id` 并存 | 主属性间依赖，非 3NF 违规 | 安装记录必须能回答“当时凭什么评估装这颗电芯” | 复合外键 (`assessment_id`,`unit_id`)；合成数据强制 `assessment_id` 非空；评估状态/用途由生成列限定为 `final` + P01–P09 |

**如果强行分解会怎样？** 以 #1 为例，把 `pack_id`、`composition_as_of` 移出桥表后，数据库只能验证“放行存在、检查存在”，无法在声明层阻止“A 组的放行引用 B 组的检查”。要补回同等强度，需要写触发器逐行比对两端，代码更多、并发路径更难证明。#2、#3 同理：去掉复制键后，跨表一致性从“复合外键”退化为“应用检查”。这正是报告中可以展开的“理论规范 vs 约束可表达性”的取舍，而不是一句“我们做到了 3NF”。

---

## 5. 完整性约束

### 5.1 约束清单（PostgreSQL 系统目录实测）

| 类型 | 数量 | 作用 | 例子 |
|---|---:|---|---|
| PRIMARY KEY | 27 | 每表一个 | `battery_pack_unit(pack_unit_id)` |
| FOREIGN KEY | 62（13 个复合） | 跨表引用；复合键锁定“同组/同组成/同单元” | (`assessment_id`,`unit_id`) → `eligibility_assessment` |
| UNIQUE | 24（另有 1 个部分唯一索引） | 候选键、业务编码、复合外键目标 | `pack_code`；(`pack_id`,`unit_id`,`occurrence_no`)；`matchresult (test_id) WHERE is_best` |
| CHECK | 137 | 域、状态、时间顺序、条件必填 | `removed_at > joined_at`；`allowed` 决定必须有检查证据 |
| EXCLUDE | 2 | 时态区间不重叠 | 同一电芯的安装区间；同组同位置的安装区间 |
| TRIGGER | 21（7 个约束触发器） | 跨行/跨表规则、只追加、占用保护、事务结束成对校验 | 交接父子成对；出租期间冻结所有者与成员 |
| INDEX | 60 | 主键/唯一自动索引 + 业务查询索引 | 电芯时间线；租约到期；组最新放行 |
| VIEW | 14 | 只读业务视图 | 当前组成、放行证据、租赁门槛、交接告警 |

### 5.2 业务规则如何落到约束

| 业务规则 | 约束落点 |
|---|---|
| 同一电芯不能同时装在两个组；同组同位置不能同时装两颗 | 两条 `EXCLUDE USING gist`，半开区间 `[joined_at, removed_at)`；换件可在归还时刻无缝衔接 |
| 新装/换入必须有该电芯的、可用的资格评估 | 复合外键 (`assessment_id`,`unit_id`) → 生成键；`data_origin='synthetic'` 时 `assessment_id` 必填 |
| 维护是生命周期事件的子类型，且父事件必须是组级、有执行方 | 生成列 `maintenance_parent_id`（仅 `event_type='maintenance'` 且组/执行方非空时生成）+ 唯一约束 + 子表 FK |
| 放行证据必须来自同一组、同一组成时点 | 桥表两列由触发器从放行记录填充；两个复合外键分别校验两端 |
| 已确认合同至少一条未取消明细，同组计划时段不重叠 | 两条延迟约束触发器（`lease_contract_reservations_check`、`lease_contract_item_reservations_check`）在事务结束校验明细数与预约冲突；冲突检测用 PL/pgSQL 的半开区间比较，不是 `EXCLUDE` |
| 交接/归还父子记录必须成对，更正只追加 | 约束触发器在事务结束校验；`lease_event_detail` 的 UPDATE/DELETE 触发器拒绝改写 |
| 出租期间不能改组所有者、不能换件 | 占用区间查询 + 组/成员触发器 |
| 合同确认后主体、项目、组与计划日期冻结 | `lease_contract_guard_terms` / `lease_item_guard_terms` 触发器 |

### 5.3 已知边界

这些不是“设计意图”，而是当前实现有意识保留的缺口，报告与答辩应主动说明：

1. **模块③ 的待复测（`need_retest`）规则未完全迁移**：`POSTGRES_RULES.md` 记录 3 条源触发器为缺口（可为待复测评估新增/改挂用途评价、已有评价的评估仍可转为待复测）。关系模型有 `status` 与 CHECK，但跨行一致性未强制。
2. **合同确认时的预审不完整**：项目地点/用途、组所有权与业务状态、放行证据、关闭预约、逾期占用等未全部纳入确认写入路径（`POSTGRES_RULES.md` 标为“部分强制”）。
3. **`final_purpose_id`/`final_score` 的派生一致性**：只有 CHECK，没有与 `purpose_evaluation` 的逐行比对（§4.4 #4）。
4. **历史时点口径**：`q04` 类查询按“截至当时已发生”解释；迟到录入的更正需要额外截止参数，当前以固定演示时点 `2026-11-22 12:00 +08:00` 为准（见 `POSTGRES_RUNBOOK.md`）。
5. **`service_release_inspection` 的顺序空值**：组成时点相同、`composition_order` 一空一非空时，桥表与审计视图的“同一组成”判断可能不一致；这是审阅记录中的已知问题，修复方向是统一空值安全相等。

### 5.4 验证方式

```bash
# 空库 → 27 表 → 14 视图 → 导入 → 校验 → 查询 → 负例 → 并发
bash scripts/pg_rebuild.sh
```

2026-11-30 在隔离库 `iba6151_r3_verify`（PostgreSQL 17.12）复核：

- 建表、视图、索引、全量导入成功，**32,691 行**；
- **40/40** 项 P0 校验通过；
- **14/14** 个视图与 SQLite 快照逐行一致；
- **6/6** 条演示查询返回预期值；
- SQL 负例与双会话并发验收全部通过（含 `23P01` 区间冲突）。

证据文件位于本地 `Project/output/evidence/DBMS_2026-11-29/`（不入库）。

---

## 6. 与物理实现的关系

- **主键类型**：业务主键保持 `text`（如 `BATT_001`、`SIM-PACK-0001`），不改为 UUID，避免 27 表外键连锁改动；代理键用 `bigint GENERATED BY DEFAULT AS IDENTITY`。
- **时间**：统一 `timestamptz`，历史无偏移值按 `Asia/Shanghai` 解释；区间用半开 `[start,end)`。
- **区间约束**：启用 `btree_gist`，才能把等值列与 `tstzrange &&` 放进同一个 `EXCLUDE`。
- **生成列**：`matchresult.best_group_no`、`eligibility_assessment.assembly_eligible_unit_id`、`lifecycle_event.maintenance_parent_id` 把“只有满足条件的行才能被引用”写成键，减少触发器。
- **延迟约束**：交接父子成对、合同明细完整性在事务结束校验，允许按任意顺序写入同一事务。
- **触发器只做声明式约束做不到的事**：跨行占用、只追加历史、跨表同组校验；其余优先 `CHECK`/`FK`/`EXCLUDE`。
- **课程分类**：relational · centralized · multiuser workgroup · operational（见 [`DBMS_CLASSIFICATION.md`](DBMS_CLASSIFICATION.md)）。

---

## 7. 报告与展示可直接使用的结论

### 7.1 三句话版本

1. **映射有规则**：强实体、1:N、M:N、带属性联系、1:1、部分特化、多值属性、时态事实、可更正事实九类构造逐条落到 27 张表，跨模块只共享 `unit_id`、`pack_id`、`event_id`、`lease_contract_item_id` 四个标识。
2. **范式有取舍**：主体表满足 3NF；`service_release_inspection` 的共享键、`eligibility_assessment.unit_id`、`lifecycle_event.battery_pack_id` 是为复合外键而保留的受控冗余，报告明确写出“不宣称全库严格 3NF”。
3. **约束可验证**：62 个外键、2 个区间排除约束、21 个触发器把“成员不重叠、证据同组成、租赁事实成对、出租期间资产冻结”变成数据库行为；空库重建与负例测试可现场复现。

### 7.2 常见追问

- **为什么 27 张表，不是最初 12 张？** 业务模块从“资产—诊断—资格—组包—租赁”展开后，检查、放行、组装作业、合同明细、事件明细都需要独立的事实粒度；实体数不是评分门槛，能否回答业务问题才是。
- **哪里反规范化了？** 见 §4.4 五处；每一处都说明“保留了哪个键、由哪个复合外键或触发器兜底”，不要回答“没有”。
- **JSON 列是否违反 1NF？** 是，见 §4.3；保留的是源文件列定位，不用于连接。如果老师追问，给出拆表方案。
- **为什么用业务主键而不全用自增？** 数据来自多个模块的既有编码，`text` 键让导入、对照和演示查询可直接读；代理键只用于无自然键的评估、指标、安装记录。
- **关系模型和 ER 图哪里不一致？** R20 在 ER 图画为“安装可选评估”，实现要求合成安装必须有 final P01–P09 评估；R46/R47 的虚线是 SQLite 触发器引用，PostgreSQL 改成复合外键；R53 放行引用可空，快照中 6 次交接有放行、3 条归还无放行。这些差异应在报告 §3 或 §4 明说。

### 7.3 不能声称的内容

- 不能声称全库严格 3NF/BCNF（§4.3–§4.4）。
- 不能声称 44 条 SQLite 触发器全部迁移（实为强制 39、部分 2、缺口 3，见 `POSTGRES_RULES.md`）。
- 不能把合成业务记录说成真实企业数据；公开数据只有 60 条参考曲线的文件/列定位与摘要，703,657 个原始测点在外部 CSV。
- 不能声称资格判定是认证安全结论；它是课堂演示规则。

---

## 8. 复现与引用

```bash
# 1. 建空库并重建（需要 psql 与 requirements.txt 依赖）
export PGHOST=127.0.0.1 PGPORT=5432 PGUSER=<role> PGDATABASE=<empty-db>
bash scripts/pg_rebuild.sh

# 2. 只核对对象数量
psql -d "$PGDATABASE" -c "\dt" -c "\dv" -c "\di"
```

- 课堂理论：LN5（ER/EER → 关系，共享主键映射，p.50）；LN6（1NF/2NF/3NF，pp.16/24/31）；教材 Ch.9。
- 设计依据：[`PROJECT_CONTEXT.md`](PROJECT_CONTEXT.md)、[`DECISIONS.md`](DECISIONS.md)、[`2026-11-12_第四板块关系模式.md`](2026-11-12_第四板块关系模式.md)。
- 规则迁移：[`POSTGRES_RULES.md`](POSTGRES_RULES.md)；运行与升级：[`POSTGRES_RUNBOOK.md`](POSTGRES_RUNBOOK.md)。

---

*本文与 `sql/postgres/` 同版维护；修改 DDL 时同步更新 §3–§5 的键与约束描述。*
