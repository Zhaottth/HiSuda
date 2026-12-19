# HS2-MW1 · MW-02 任务停止范围（独立部分）

## 开工冻结

2026-12-16 台北。Terry 19:21 只放行独立项。源树 C:\Users\ZhaoTerry\.codex\worktrees\v2-09\hisuda_v2_development，codex/v2-09，HEAD bc13c37ad352f911e7e84eadbddac130dec9b77e，4b841c6 为祖先。git worktree list、status --short --branch、rev-parse HEAD、merge-base --is-ancestor、diff --cached --stat 退出 0。源树 23 改 18 未跟踪，无暂存。按 MW-01 的状态行、空格、文件大写 SHA-256、LF 合并计算，摘要 E020B812C02B013669657308D71A8E0F1CD4B598B813177FD1354AB44D0304DE。

隔离树 C:\Users\ZhaoTerry\.codex\worktrees\mw-02\hisuda_v2_development，codex/mw-02，同一 HEAD。从源树仅带入 internal 与 tests/live 的在途 Go、tests/pg.sh、migrations/migrate.go 与 26–30 原 SQL，逐项比较原字节，26 项摘要 6C636B4ED78FC1D1360C2B87AC2BBC27E704F038C85543E6054880EC5B95B075。未复制在途 Web、浏览器测试、报告、忽略配置、用户文件、凭据或构建物。源树报告只读。00030_history_range.sql 摘要 2BA628CD9756B677B6241AA9474FDE15018D7A0B21BE718BE33CB0A2EE64213F，migrate.go 00C8E2F6F495F0CFA51C453090126305F8CE0A1587A7B117752C6CF7EF0EF5C2，pg.sh 7BD1561CD212BFD851A23B975170800D80CEF16F515230D36C27CE685D2EDFE4。

依据源树 AGENTS、README、V2-08 受限 T10、V2-09 含 19:14 更正、HS2-MW-01 离线协议。核对桌面 HS2-MW1 主稿 810002530920043BD48C42A34838C90287DD1E16DB2FFDE784E4C5E7278DDC21、00 入口 99065219B7D3D20D35420101A850C8E1FE4D130F61F2358AC5B527B9BDD7F653，01 §25.1、3–5，03、07、13 §21.8–9、14 §22.5、16 INT03–07、17 及 Refactor_Diff_and_Removals 第 32 行。T10.04 的 T10.02 与 T09.03 有原受限域证据。V2-09 partial，UI_REVIEW_PENDING、实机、完整一小时、上游账单与短信缺证均保留。MW-01 未接模型。初查 Windows/WSL 未见 8000、5173、57362、5432 监听，WSL 无 live.test，已有一个临时目录不动。Go 1.27.5 linux/amd64，PG 18.7。

本批写入白名单仅 docs/reports/HS2-MW-02.md、tests/live/t10_04_test.go、migrations/00031_task_stop.sql、migrations/migrate.go、tests/pg.sh、README.md、AGENTS.md。如控制入口确需改动先补范围。先以原 30 复现子任务停止误伤根、漏后代及效果，保留 TestPlanControls、TestPlanConcurrent。再修复同一事务，验证真实低权客户控制、合成多分支、授权负例、租约、排队、审批、回执、迟到和重启。WSL 仅隔离空库、plans 25 和真实 30 升级，并发与重复迁移，指定 -race 测试，复核格式、差异、监听与源树摘要。仅限任务控制，禁止模型派发、预览、真实账号、上游、短信、暂存、提交、合并、推送、部署和 CI。独立部分交接即停，整批 MW-02 未验收，不开 MW-03。

## 交付范围与文件清单

**仅交付 MW-02 的隔离任务控制部分。** V2-09 和 MW-02 整批均未验收。下表是本轮相对隔离基线的完整差异。不要把从 bc13c37 起算的所有变更作为本轮增量。

| 文件 | 实际变动与保留理由 | SHA-256 |
| --- | --- | --- |
| migrations/00031_task_stop.sql | 新增 Goose 31。复用原表、原领取与可见事件，替代 25 的取消段和 17 的回调定位，增加分支锁定与受限巡检核权 | EC565838E0E485AA50B30652B99C3186F7AAEB02B7D7D53AFB1FB87131AA010D |
| migrations/migrate.go | 相对 30 仅追加一条 release。目录指纹为 49db510a8a6218b71273fe8fb9ba95fc969af6be4a7705e1449eeddec5d138f2 | 2D32DD7459AB36F743DDE33884F846C5109F632E87064C6C4ED46CF35177B7B9 |
| tests/live/t10_04_test.go | 共用 planSetup 的原始登录与授权路径，允许控制算术进程返回时点，新增 TestTaskStopScope。原测试和断言保留 | D2226A3AE3BE24FC5DA0755C7533211A6BB5DCFB6BBD1AE5662EC58E6352EF97 |
| tests/pg.sh | 增加 history30，旧清单及控制回执双重比对。保留原 plans 25 与历史模式 | 2020506B076AF8E4E61C4ECAFC487EA19C6D811F696389C2C54E5CF85A2E95DA |
| AGENTS.md | 指向外部 HS2-MW1 主稿、拆分入口及摘要。旧 8,864 行摘要仅作历史。保留原交接和 UI 决定 | 13182ED5D6132FEF8253F61900EDC2B893D0B1BA147A54021534A1C03BC276D5 |
| README.md | 追加合同、隔离复验和停止说明 | 5FF4723A0E16293485E43D4A1878C305352A5061268386921AB906BB33AF5AC6 |
| docs/reports/HS2-MW-02.md | 冻结、反例、实测、缺口、回退。不做自引用 | 本文 |

隔离前置的 26 项如下。两项共享文件的本批差异已在上表单列。

- internal/runtime 下的 agent.go、context.go、model.go、runtime.go、store.go、tools.go、t13_01_test.go、task_action.go、task_action_test.go 及 providers 下的 t13_01_test.go、task_action_test.go。
- internal/server 下的 access.go、dispatch.go、messages.go、files.go。
- tests/live 下的 t09_01_test.go、t13_01_test.go、t15_01_test.go、t15_02_test.go 与 tests/pg.sh。
- migrations 下的 migrate.go、00026_context.sql、00027_files.sql、00028_file_access.sql、00029_share_fence.sql、00030_history_range.sql。

## 调用链与边界

1. 已查 web/src/client.ts、TaskBox.tsx、internal/server/access.go、wire.go、messages.go 的 customers.task。客户仍走原 HTTPS 会话、Origin、严格 JSON 和独立 control 连接，直达六参数 app.manage_task。23 首建、25 覆盖，26–30 无后续覆盖。原请求只接收 version=1、expected_revision、Idempotency-Key，只有 resume 必带 pause_revision。scope 和 cascade 均不能写进 v1 请求。无新请求版本、路由或 UI。CLI 的 run.stop_work 只面向原开发身份与 Run 或 root，有现存调用方，保留并单独回归。
2. 先授权和确定可见任务，按房间、根、预算、容量、租约、会话和任务加锁，锁内重查权限、受众与原幂等回执。只有顶层 work 触及整根。子节点必须能回溯到唯一 work，递归按租户、根和 parent_id 收敛。叶子自然只命中自身。受限域只接受同授权快照、Bot 和会话，未接入跨 Bot 委派。不同目标或参数占用同一键返回冲突。终态新键只记 cancel_observed，原键返回原内容，旧回执保留原字段。
3. app.request_cancel 是私有的同一取消事务。受影响的非终态任务只增代一次，先禁止推进，再停对应 Run、按 owner 与 epoch 释放租约，撤销未执行队列、待批及未派发许可，按 run.occupancy 重计占用。保留终态、历史、原始派发证据、消耗与计数。最后一次提升任务 revision，原 task_event 产生可见进度。控制通知仍由原监听器重查真实状态。帧清理由原 dm_cleanup 协议负责。
4. 回执的 scope 与 outstanding 覆盖实际范围，新增带自身 version=1 的 stop_receipt，含 accepted 或真实终态、cancel_epoch 与待核项的效果 ID 和状态。只对 prepared 记未发。失去运行写者的 dispatching 记 unknown。pending 保留原尝试、句柄和核查期，已派发产品效果留给原执行者核实。run.record_task_result 按效果的原任务与代次接收算术回调。未过期 pending 的真实结果可以落账为该效果的结果，已取消任务不唤醒。过期或 unknown 的停止项只经 run.late_fact 追加去重证据。无新外发或重扣。客户界面未改，不声称已展示新增明细。
5. app.stop_inspected 只给 hisuda_runtime，独立于客户会话。由可信检查事件提供当次凭据摘要、目标、有效期、规则、授权版本、Run 与代次、任务版本、进展版本及取消代次。重新核对当前身份、源消息、房间、策略、租约、等待和进展。仅放行明确授予 task.inspect.stop、命中授权失败键与次数的受检 child 叶子。有下属分配的检查目标拒绝，避免凭单目标许可扩大范围。拒绝按检查与原因留痕。测试以现有 failure_key、failure_streak 和合成策略验证 repeated_tool_error，阈值 2 仅是夹具。未增加生产签发、定时器、主副模型派发、语义判断、调度器或外部工具。原单一 RunAgent 保持不变。

## 先败与修复

19:35:37–39 在新增迁移前，以 plans 从 25 升到原 30，执行下节指定三项，退出 1。TestPlanControls 和 TestPlanConcurrent 通过。TestTaskStopScope 的 subtree 测得根 cancelled、代次 1，预期 active、0。取消的任务数 1，预期 2。后代回收事件数 0，预期 3。审批关联仍为 prepared 与 pending。in_flight 回执 outstanding=0，预期 1。pending 没有取消请求，原回调按 kind=work 取错行并报 P0002。先按任务关系修正事务，再沿效果绑定取回原任务，去掉运行时按 work 猜回调归属的行为。19:39:51 首轮 history30 复测两例通过，继续扩展负例和回归。

开发中三次在一次性空库或 30 升级库采集未发布 31 草案的目录摘要，清单未填最终指纹时均按预期拒绝 schema_drift，退出 1。伴随的 57P01 出现在脚本清理临时库、中止另一个并发迁移连接时。没有跳过校验。按实测指纹锁定后再以全新库运行。正式 1–30 文件及清单原字节不变，未给任何持久库应用草案。

## WSL 复现与结果

在上述隔离树根目录使用 bash，按行串行执行。每次 pg.sh 都从本机 PG 18.7 的新集群开始，固定 127.0.0.1:57362 和 hisuda_test。测试 TLS 只绑定本机 8000，使用临时合成身份。只由脚本管理本轮临时库凭据，无外部账号或密钥。

```bash
export PATH="$HOME/.local/share/hisuda/v2-01/go/bin:$HOME/b16/pg/usr/lib/postgresql/18/bin:$PATH"
export LD_LIBRARY_PATH="$HOME/b16/pg/usr/lib/x86_64-linux-gnu"
export GOTOOLCHAIN=local GOPROXY=off GOFLAGS=-mod=readonly WEB_REAL=0
unset HISUDA_LIVE HISUDA_OPENAI_TEST_KEY PREDICTION_LIVE PREDICTION_CASE WEB_SESSION HISUDA_DEV_TOOLS HISUDA_WEB_ROOT
export GIT_DIR=$(wslpath "$(sed -e 's/^gitdir: //' -e 's/\r$//' .git)") GIT_WORK_TREE=$PWD
go version
postgres --version
bash tests/pg.sh plans go test -race -count=1 -v -run '^(TestPlanControls|TestPlanConcurrent|TestTaskStopScope)$' ./...
bash tests/pg.sh history30 go test -race -count=1 -v -run '^(TestPlanControls|TestPlanConcurrent|TestTaskStopScope)$' ./...
bash tests/pg.sh go test -race -count=1 -v -run '^Test(T1004|Plan.*|TaskStopScope)$' ./...
bash tests/pg.sh go test -race -v -count=1 -run '^TestT0704$' ./internal/runtime
bash tests/pg.sh go test -race -count=1 -v -run '^TestT1001$' ./tests/live
bash tests/pg.sh go test -race -v -count=1 -run '^TestT1002$' ./tests/live
bash tests/pg.sh go test -race -count=1 -v -run '^TestT1003$' ./tests/live
go test -race -count=1 -v -run '^TestTaskAction' ./internal/runtime ./internal/runtime/providers
gofmt -l migrations/migrate.go tests/live/t10_04_test.go
bash -n tests/pg.sh
go mod verify
go build -mod=readonly ./...
go vet ./...
git diff --check
git diff --cached --exit-code --name-status
```

| 台北时间 / 命令 | 退出码 | 实际结果 |
| --- | --- | --- |
| 19:51:19 plans | 0 | 从 4b841c6 的 25 升级。并发 applied=0、6，再跑 0。三个顶层用例均执行，tests/live 8.919 秒，专项 6.83 秒 |
| 19:51:33 history30 | 0 | 在脚本临时目录选取 1–30 原 SQL，仅从临时 release 文本剔除 31 并核对开工摘要。旧版命令实际应用 30，重复 0。以 bc13c37 原 TestPlanControls 建立已取消任务，0.39 秒。升级并发 0、1，再跑 0。原 task_control 事件 payload_hash 相同。三个顶层用例 tests/live 8.871 秒 |
| 19:51:52 空库 | 0 | 并发 31、0，再跑 0。TestT1004、TestPlanRejections、Controls、Operations、Amend、Stream、Concurrent、Capacity 和 TestTaskStopScope 共 9 个顶层，16.884 秒，含 11 条拒绝、81 步与 129 操作边界 |
| 19:49:06 TestT0704 | 0 | 1.66 秒。原 CLI Run 与 root、重复控制、派发前重启与 SIGINT，未核实仍报 outcome_unknown |
| 19:49:23 TestT1001 | 0 | 3.29 秒。早回、晚回、未知、3 个尝试边界子例 |
| 19:52:13 TestT1002 | 0 | 3.78 秒。最新输入、撤权、过时来源及交付前后改要求 |
| 19:49:31 TestT1003 | 0 | 6.03 秒。重启消费、竞争、拒绝、过期、撤权和变更 |
| 19:52:34–39 TestTaskAction、格式、脚本语法、模块校验、构建、vet、Git 两项 | 0 | 离线协议 6 个顶层测试通过。两包 1.021 与 1.012 秒。格式无差异、模块通过、无诊断或暂存 |

每个最终专库均跑了身份拒绝、未知库、并发迁移、重复应用、API 与 runtime 低权登录 SQL、TestT0601、漂移与未知版本拒绝，均通过。专项没有跳过。指定 ./... 的命令只有 tests/live 命中三项，其他包无匹配或无测试文件，不记功能通过。开发中另在空库单跑新增 dispatching、inspection 和 inspection_race 及原范围子集。正常测试日志的 task_waiting_for_approval、受控派发断连后的 task_acceptance_unknown 与 HS002 分别对应等待和已收回写权，均由状态断言复核。

## INT03–07 对照

| 编号 | 本次已有实证 | 仍须联测 |
| --- | --- | --- |
| INT03 | 客户直接控制经真实登录、独立连接与事务受理。dispatching 子例在已记录派发、尚无句柄时阻塞受控适配器，控制使当前上下文终止，旧写者失效。原代次 1，待核 1，状态 unknown | 主模型在连续对话中依据语义识别、调用 Stop 一次及真实用户观察 |
| INT04 | v1_leaf 拒绝漏键、额外 scope/cascade/source、错版本、重复字段及非法 pause_revision。原 pause/resume、竞争和 MW-01 离线结构测试通过。没有按文本匹配的取消入口 | 引用、否定、假设、插话和截断语音的真实模型识别 |
| INT05 | 合成树含顶层 work、两个分支与一个孙级等待任务。叶子只停一项，子树只停两项，根保持 active、代次 0，兄弟三条队列保留。授权整根随后取消，四任务各升代一次，四条可见取消更新。另一个合成租户获自己范围的 task.plan 后控制负例 404，受众修订后原键也拒绝 | 模糊指代澄清、真实子代理与委派授权。未从最后更新时间猜目标 |
| INT06 | inspection_race 中两次客户控制均 200，巡检 accepted，有效 cancel 事件仅一条，租约、会话写权和容量已回收。另验原键同参重放、异参 409、后代三种排队清理、审批撤销。真实算术进程只启动一次，pending 计 1，停止后 425 仅追加一次观察，旧代拒绝，未唤醒，预留条数与已消耗额不变。服务重启后原键回执逐字不变，新键待核数为 0。unknown 的受控迟到补证仅追加一次，原回执和状态未改。完成先到返回 succeeded，本次同时竞争命中 409，完成保持成功 | 聊天模型、巡检模型和真实按钮三方联动、真实外部写与供应商账单、客户界面待核明细。重启为服务重启，未演练主机断电 |
| INT07 | 真实 hisuda_runtime 登录，用合成许可、检查点与活动 Run 验明确失败规则。拒绝等待审批、无证据、只有静默、未知结果、错目标、父分支、过期许可、旧执行代次、旧进展和撤权重放，断言拒绝记录。两个服务角色均无内部取消函数直调权，客户 API 无巡检权，runtime 无客户控制权 | 真实异常与进展采集、生产策略签发、巡检模型、等待时钟、真实费用。单凭心跳或用户沉默不授予停止权 |

**实测与合成分界。** Go、TLS、原认证、低权存取、PostgreSQL 事务与触发器、运行中断、受控本机 Python 算术子进程及服务重启均实际执行。模型回复、失败策略、检查事件、超时与不确定回执为受控样本。多分支使用测试属主在专库布置父子关系、合成队列、Run 和租约，原等审批或在途任务的效果与来源保持绑定。控制从低权路径进入，未启动真实子代理。没有外部请求、真实费用、短信或可报告的上游请求 ID。原三笔待核预测维持原状。未新做浏览器或人工验收。

## 差异复核与停止

按 G 复核。相对 Git HEAD 隔离树共 15 改、16 未跟踪，包含基线 26 项。24 项保持源树字节，另两项在内存中去掉本次清单行和 history30 增量后与原件完全一致。31 份 SQL 与清单逐份核对，七项白名单均为无 BOM UTF-8、LF、末尾换行、无行尾空白。源树分支、HEAD、41 项状态与摘要及空暂存复核一致。外部两份设计稿摘要未变。WSL 临时数据库、测试服务均退出，未见上述端口监听或 live.test，原有一个临时目录保留。

**回退**先停新增巡检和分支调用，保留原控件、控制回执、历史、审批、不可变账务和已应用迁移。对 pending、dispatching 或 unknown 只查原操作证据，不重发、不补扣。若已应用 31 且必须修复，按下一空闲号前向修正。未经授权未在原树演练回退或合入。后续集成须重新核对源树、迁移号和共享文件差异。当前停在 MW-02 独立部分，不解锁整批或 V2-09，不启动 MW-03。无暂存、提交、推送、部署或 CI。
