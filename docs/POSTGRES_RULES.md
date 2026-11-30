# PostgreSQL 规则迁移对照

源清单来自整合快照 `data/final/IBA6151_Integrated.sqlite` 中的 `sqlite_schema`，共 44 个触发器。按每个源触发器的规则核对，PostgreSQL **强制 39 条、部分强制 2 条、保留缺口 3 条**。一条 PostgreSQL 约束可覆盖多个 SQLite 触发器。

「强制」表示目标库通过约束或触发器执行对应规则。「部分强制」以表中列出的具体条件为限。「缺口」表示该源规则在当前入库路径没有对应检查。只读视图、导入验收和角色权限各有自己的适用范围。角色限制可以拒绝特定角色写表，表中的状态描述具备写权限时 PostgreSQL 执行的业务检查。

实现见 [上游模式](../sql/postgres/01_upstream.sql)、[第④板块](../sql/postgres/02_module4.sql)、[第⑤板块](../sql/postgres/02_module5.sql)、[跨板块外键](../sql/postgres/03_constraints.sql)、[最佳匹配](../sql/postgres/04_assessment_integrity.sql)、[组包来源与证据](../sql/postgres/04_pack_integrity.sql)、[实际交接与归还](../sql/postgres/04_lease_events.sql)、[正式合同条款](../sql/postgres/04_contract_terms.sql) 和 [出租期间的资产保护](../sql/postgres/04_occupied_pack.sql)。

## 第③板块 · 6 条

| SQLite 触发器 | PostgreSQL 状态 | 执行情况 |
|---|---|---|
| `part3_assessment_best_insert` | 强制 | 评估的 (test_id, group_no) 引用匹配表仅对最佳候选生成的键；测试与电芯另由复合外键对应。 |
| `part3_assessment_best_update` | 强制 | 更改评估时核对同一个最佳匹配外键。一次测试最多一个最佳组。 |
| `part3_preserve_referenced_best` | 强制 | 已被评估引用的最佳标记受外键保护；更正时可在同一事务中同时调整最佳组和全部引用。 |
| `part3_no_retest_evaluation_insert` | 缺口 | 用途评价外键只要求评估存在。可为待复测评估新增评价。 |
| `part3_no_retest_evaluation_update` | 缺口 | 可把用途评价改挂到已存在的待复测评估。 |
| `part3_retest_status_requires_no_evaluation` | 缺口 | 评估状态 CHECK 检查结果列。已经存在用途评价的评估仍可转为待复测。 |

## 第④板块 · 15 条

| SQLite 触发器 | PostgreSQL 状态 | 执行情况 |
|---|---|---|
| `part4_pack_unit_add_source_insert` | 强制 | 加入来源在作业和维护中二选一；两者都缺失时须提供非空白理由。 |
| `part4_pack_unit_add_source_update` | 强制 | 相同来源条件同样约束更新，有缺源理由时仍禁止并列两个来源。 |
| `part4_pack_unit_remove_source_insert` | 强制 | 已移出记录须有一个移出来源，或有理由说明两个来源都缺失。 |
| `part4_pack_unit_remove_source_update` | 强制 | 更新移出时间、来源或理由也触发行内检查。 |
| `part4_pack_unit_source_same_pack_insert` | 强制 | 四个来源引用都包含组键，安装与移出必须各自指向本组作业或维护。 |
| `part4_pack_unit_assessment_check_insert` | 强制 | `battery_pack_unit_eligible_assessment_fkey` 通过生成键要求同一单元的最终 P01–P09 评估。也保护更新，合成安装要求评估非空。 |
| `part4_pack_unit_overlap_unit_insert` | 强制 | `battery_pack_unit_no_unit_overlap` 防止同一单元的安装时段重叠。 |
| `part4_pack_unit_overlap_position_insert` | 强制 | `battery_pack_unit_no_position_overlap` 防止同组同位置的安装时段重叠。 |
| `part4_pack_unit_overlap_unit_update` | 强制 | 同一单元排除约束也检查更新。 |
| `part4_pack_unit_overlap_position_update` | 强制 | 同组同位置排除约束也检查更新。 |
| `part4_job_maintenance_same_pack_insert` | 强制 | 维护子记录与维护父事件的组键共同限定组装作业的来源。 |
| `part4_maintenance_parent_check_insert` | 强制 | 只有组级、有执行机构、类型为 maintenance 的父事件生成可引用的维护键。 |
| `part4_inspection_trigger_same_pack_insert` | 强制 | 作业与维护来源互斥，当提供来源时，复合外键要求与被检查组相同。 |
| `part4_release_evidence_same_pack_composition_insert` | 强制 | 复合外键保护组与时点。提交前另校验顺序、检查时间，以及 allowed 决定至少保留一份通过的检查；并发删除证据按放行记录串行校验。 |
| `part4_lifecycle_event_pack_target_insert` | 强制 | `lifecycle_event_pack_fk` 检查已填组确实存在，也保护更新及被引用组的删除。 |

## 第⑤板块 · 23 条

| SQLite 触发器 | PostgreSQL 状态 | 执行情况 |
|---|---|---|
| `trg_s5_project_history` | 强制 | 项目有过确认记录后，项目键、运营方、用途冻结；显示名称和地点说明仍可维护。 |
| `trg_s5_contract_insert` | 强制 | 新合同从草稿建立。导入先恢复草稿和明细，再按源时间确认及结案或取消。 |
| `trg_s5_contract_update` | 强制 | 校验草稿、确认、终态之间的转换。正式合同主体、来源、确认时间以及终态事实冻结，有过交接的合同不能取消。 |
| `trg_s5_contract_confirm` | 部分强制 | 延迟约束要求已确认合同至少有一条未取消明细，且同组已确认的计划时段不可重叠。项目地点和活跃用途、组所有权与业务状态、放行证据、已关闭预约和提前归还释放、逾期实际占用均未纳入确认写入检查。 |
| `trg_s5_contract_close` | 强制 | 至少一条明细有有效交接及归还；其余明细须已归还或取消。关单时间不能早于最后一次有效归还或明细取消。 |
| `trg_s5_contract_delete` | 强制 | 仅可删除草稿合同，引用明细仍受外键保护。 |
| `trg_s5_item_insert` | 强制 | 新增明细时锁定父合同，只有草稿可加行。 |
| `trg_s5_item_update` | 强制 | 正式明细的标识、合同、组、行号、计划起止、来源均冻结。两端都为草稿才可移行；已履行明细不能取消，已有取消记录保留原日期与原因。 |
| `trg_s5_item_delete` | 强制 | 仅可删除草稿明细，正式及终态合同的明细均保留。 |
| `trg_s5_detail_insert` | 强制 | 租赁明细须匹配同一父事件，交接要求放行。更正保持组、合同明细和类型，沿链录入时间严格递增。 |
| `trg_s5_detail_update` | 强制 | 租赁事件明细只追加，更正另建一对父子记录。 |
| `trg_s5_detail_delete` | 强制 | 已记录的租赁事件明细禁止删除。 |
| `trg_s5_parent_reference_insert` | 强制 | 组键及明细组键由外键校验，租赁事件明细仅能配对交接或归还。 |
| `trg_s5_parent_lease_insert` | 强制 | 事务结束时父子成对，可按任一顺序写入。校验执行机构、合成来源、事实时间、合同状态、更正身份及有效事件唯一性；timestamptz 比较实际时刻。 |
| `trg_s5_parent_out_insert` | 部分强制 | 新交接检查所有权、运营状态、预约时间、同用途放行、组成和检查、归还后复核及跨单实际占用。更正历史交接时沿用原身份，避免用今天的所有权否决过去的事实。 |
| `trg_s5_parent_return_insert` | 强制 | 归还需要已有有效交接；提前归还须填原因，可选放行须对应组和用途。重算有效区间，拒绝与其他租用交叉。 |
| `trg_s5_parent_update` | 强制 | 租赁父记录禁止更新，也禁止把普通父记录直接改成租赁事实。 |
| `trg_s5_parent_delete` | 强制 | 租赁父记录禁止删除。 |
| `trg_s5_pack_delete` | 强制 | 租赁明细及生命周期组外键保护被引用的组。 |
| `trg_s5_pack_owner_update` | 强制 | 实际交接尚未归还，或已登记的实际区间仍覆盖写入时刻时，组所有方及所有权验证状态冻结。 |
| `trg_s5_member_insert_guard` | 强制 | 新安装不能改变任一实际租用区间内的组成。录入交接、归还或更正时也检查区间内既有的换件。 |
| `trg_s5_member_delete_guard` | 强制 | 删除与实际出租时段重叠的安装记录会被拒绝，包括已归还租约的历史成员。 |
| `trg_s5_member_update_guard` | 强制 | 比较修改前后的成员身份、槽位和有效区间，跨组移动时同时检查原组与目标组。实际归还时刻允许换件。 |

## 验收

从空库重建会执行原有 40 项基线检查，以及写入负例、历史查询和并发回归。写入试验覆盖登记事件冒充维护、引用其他组作业、评估关联非最佳匹配、放行最后一份有效证据被移除、无归还的二次交接、取消时间缺失等情形。后续归还和更正在达到其发生及登记时点后才进入历史租赁结果。[验收手册](POSTGRES_RUNBOOK.md)

租赁回归还覆盖提前归还、逾期、已登记的未来归还、跨组移行和更正扩大占用区间；并发回归覆盖确认与改租期、交接与换件。确认时的资格预审与第③板块的待复测规则仍按上表记录。
