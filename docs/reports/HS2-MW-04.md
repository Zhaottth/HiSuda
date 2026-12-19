# HS2-MW1 · MW-04 一次决策与受理回执

## 开工冻结

2026-12-16 台北。仅 codex/mw-04，bc13c37ad352f911e7e84eadbddac130dec9b77e。以 codex/mw-03 同 HEAD 的 39 个在途文件逐项核对装配，暂存为空，32 的 SHA-256 D7B4756B205A6E8F9651044AB4FBFA244869B6EB24A3326B03BA4D9819908AEF。16 项前批增量与报告一致。HS2-MW1 主稿 81000253…ddc21，00 99065219…7f653，01 §25.1 G、03、06–08、13–17、20 相关段和差异表 MW-04 行。消费 MW-01 离线协议、MW-02 限域取消、MW-03 17 组本地回归与 T09/T10 受限实证。

本批白名单为 AGENTS.md、README.md、本报告、internal/runtime/{agent,runtime,plan,context,tools,frames}.go、internal/runtime/providers/{openai.go,task_action_test.go}、internal/server/messages.go、migrations/{00033_task_action.sql,migrate.go}、tests/pg.sh、tests/live/{task_action,t09_01,t09_02,t10_04}_test.go。先反例和保留项回归，再实现与复测。只做真实单链、权限及幂等负测，Go 1.27.5 离线和 PG18.7 合成专库。指定命令如下，补空库、32 升级、帧、停止、窗口与构建检查。

```bash
bash tests/pg.sh plans go test -race -count=1 -v -run '^(TestTaskAction.*|TestDM|TestFrameInterruption|TestFrameRestart|TestFrameAct|TestPlanAmend|TestPlanControls|TestPlanConcurrent|TestPlanCapacity)$' ./...
git diff --check
```

不碰来源树、Web、历史 SQL、私密材料或持久数据库。无实调、发布或下一批。旧 UI 待验不变。G 禁止带入未验依赖。回退先冻结领取和派发，按原键核未知效果与账务，禁止重派。

## 核对后增补

现有 decodeResponses 只在 response.completed 后经 finish 交出调用。为让完整与截断的同种 SSE 直接穿过此解码器、RunAgent 和低权库，导出原函数为 DecodeResponses，增补唯一既有测试调用文件 internal/runtime/providers/t04_02_test.go。协议实现不复制，保留原断言。32 夹具用原 SQL 和清单建库，调用方必须支持 TurnVersion=2。最终由本树客户写入单输入旧控制回执。合跑中帧用例的全库计数会串入其他用户，按各自合成身份隔离。

## 基线与本批实现

- 来源 `C:\Users\ZhaoTerry\.codex\worktrees\mw-03\hisuda_v2_development`，目标 `C:\Users\ZhaoTerry\.codex\worktrees\mw-04\hisuda_v2_development`，以 git worktree add -b codex/mw-04 在固定提交建树并挂接当前会话。只逐项带入 18 改、21 未跟踪的在途文件，均与来源字节相同。未使用旧 Rust 工作区、忽略配置、真实用户资料、运行库、构建产物或现有实调凭据。启动前 WSL 和 Windows 相关端口空闲。Windows 首次沙箱内 CIM 读取拒绝，权限变更后复核。WSL 原有一个同前缀临时目录，未触碰。
- 主稿 SHA-256 810002530920043BD48C42A34838C90287DD1E16DB2FFDE784E4C5E7278DDC21，入口 99065219B7D3D20D35420101A850C8E1FE4D130F61F2358AC5B527B9BDD7F653。按 §6.4.2、§7.5、§21.5、§21.9、§22.5、ACT01–07、INT03–07 与两条差异表核对。MW-01 只证明严格合同，MW-02 只复用核权和限定停止，MW-03 只复用有证据的投影、授权、文件和升级链。
- 原调用链为客户 HTTPS → app.accept_message → run.pick / run.admit_dm → 原 RunAgent → dmManifest.project → encodeResponses / DecodeResponses → 模型 Effect 与工具历史 → app.seal_send → sendMessage / finishSend → run.send_message → app.publish → 公开消息、分项结果和唯一工具回执。原请求未知时只查 run.send_receipt。私聊需当前授权 task.action，保留原附件、旧计划样例、任务交付与帧协议。决策工具按本轮来源和候选裁剪严格分支。普通文本帧与原生调用互斥，任务轮不再通过 need_tools 追问一次。完整调用项仍须核对正常终止事件。原文、模型文字、编辑器预测、私有参数片段不会被扫描成指令。
- 开发域区分 task.action、task.plan、task.work 和 task.totop。本次只在合成授权中启用，未给现有用户增加权限。受理时按真实所有者、房间、原消息及修订、当前授权、候选、原目标版本与实际消费者复核。服务端先处理停止，再依编号处理其余项，结果按原序返回。动作在 run.events 记 source=task_action 的 done 事实，键为原输入根、合同版本 1 和零基序号，摘要覆盖来源、完整规范参数和序号。直接按钮仍走原 app.manage_task。原调用精确重放只查已提交事实，改写回复或操作键内容冲突拒绝。已完成动作改变索引后重新核权读取历史回执。未增加执行队列或决策模型。
- 本地 start 仅使用已经授权且有现成消费者的目标。原 one_work 约束保留。每个已受理目标映射其原输入根，原 run.ensure_work 与异步受理共用 run.create_work 初始化。提交时只建立原 task_resume 和清单，首句先于 task.link，免发时保存策略凭证。提交后才可领取。聊天不等待算术进程。工作者样例仍由原 task_act、异步工具、审批、观察和交付链消费。只有策略核准标题进入公开清单。修改经 run.apply_task_input 和 app.review_plan_change 在原根升要求版本，重签旧审批后绑定新队列代次。停止经 app.lock_task_control 和 app.request_cancel 围住原范围并返回待核事实。直接暂停、恢复、批准和取消不走模型。
- 回复按实际受理处理。明确成功且无待核时使用经过结构校验的 reply。拒绝、等待、执行中、依赖失败等用分项事实生成回复，避免错误承诺。单输入、有效 on_completion 策略和成功受理才允许空回复。混合问题发生替换时仅核销有依据的来源，其余留在未答集合。重放不再生成消息、模型尝试或费用。
- 客户 API 和私有动作共用 app.raise_task。run.task_boosts 按任务和 wait_generation 唯一，保留原优先级、来源、顺序和消费或失效时间。等待批准时挂在该代次，原事件生成时补记优先级，确认运行消耗。暂停保留，终态或换代失效。原 run.pick 保留账户虚拟完成时间、租户上限、前台保留、老化和 Bot 占用，最高档按到达时间排列。加急不改原入队时间和授权，不插第二条执行事件。原队列负责唤醒与补扫。
- 本次无新依赖、锁文件、外部服务、第二个调度器或 Web 改动。保留 plan.go、frames.go、store.go、task_action.go 既有实现，复用原合同、帧屏障、低权池与计划证明。只替换 33 迁移内相关函数定义。原解码器的包内旧名已迁移完，无兼容别名。未删除历史表、迁移或尚有消费者的样例路径。

## 首败与修复过程

以下为开发期专库，失败轮次退出 1，未入持久库。目录指纹采集期间的 schema_drift 均为校验主动拒绝，清理并发迁移连接时见 57P01。每次改 SQL 都在新库采集后锁定实测清单，再跑新库验证，没有绕过校验。

1. 32 基线合跑 V2-08 保留项及 TestDM 通过，TestFrameInterruption、TestFrameRestart、TestFrameAct 首败。原等待与费用按全库计数，先前用户污染断言。按本例租户和 Bot 隔离，保留次数、重启、unknown、disputed 与可见事件要求。新增 unavailable 在实现前报 missing task decision 且没有真实拒绝回复。原解码器终止事件反例本来就通过，未将建议误报为缺陷。
2. history32 首次使用 bc13c37 客户时只见 ready，缺少多来源版本。调试期间核实版本要求，最终使用本树具备多来源能力的客户对原 32 库调用 TestPlanControls，旧迁移仍用校验过的原目录。未伪装旧程序通过协议门禁。33 初稿 CASE 条件少括号报 42601，首个成功动作分支中 origin 与列重名报 42702，均已定位修复。
3. 受理顺序反例先见 task.link 早于首句，改稿后的加急挂在已失效审批代次。把公开清单放在首句登记之后，改稿后先处理重签，再核对后续提升。按钮先取消再返回模型结果时旧索引曾导致 send_denied。仅对已核验的原请求恢复当时的候选快照，仍核验当前主体、来源、任务版本和终态，实测收到“任务已停止，未加急。”。
4. 两个独立截断实例保留两笔 unknown 时，后续用例正确遇到 model_capacity。保持原两槽上限、等待和未知账务，把新建、依赖加急和停止组合在同一个截断流，最后运行带未知效果的检查。离线解码先截断后完整。专库中先用合法原生流建立可停止的真实对象，截断后再重放成功项。另一次早期专项也已独立通过先截断新建再完整受理的顺序。未清除未知记录腾出名额。
5. 多问拒绝后保留未答项的新增反例触发 42702，聚合顺序名与公开序号局部变量冲突。改用明确的 ord，重新验证仅核销一项、下一轮补答。最终 SHA-256 见下表，目录指纹 e63e50d7a5b637272b7b90b97d437fa9756e37650c9707f1b0403efbd3902302。

## 复验步骤

下列命令按行串行执行。工作树根目录进 WSL Bash，专库仅回环 57362，测试 HTTPS 仅回环 8000。使用 tests/pg.sh 生成的一次性测试身份与自建证书。无旧授权继承。时间以 WSL 台北时钟为准，与 Windows 有约一分钟差异。

```bash
set -eo pipefail
export PATH="$HOME/.local/share/hisuda/v2-01/go/bin:$HOME/b16/pg/usr/lib/postgresql/18/bin:$PATH"
export LD_LIBRARY_PATH="$HOME/b16/pg/usr/lib/x86_64-linux-gnu" GOTOOLCHAIN=local GOPROXY=off GOFLAGS=-mod=readonly WEB_REAL=0
unset HISUDA_LIVE HISUDA_OPENAI_TEST_KEY PREDICTION_LIVE PREDICTION_CASE WEB_SESSION HISUDA_DEV_TOOLS HISUDA_WEB_ROOT HISUDA_FILE_VOLUME
export GIT_DIR=$(wslpath "$(sed -e 's/^gitdir: //' -e 's/\r$//' .git)") GIT_WORK_TREE=$PWD
test "$(go env GOVERSION)" = go1.27.5
test "$(git branch --show-current)" = codex/mw-04
bash tests/pg.sh plans go test -race -count=1 -v -run '^(TestTaskAction.*|TestDM|TestFrameInterruption|TestFrameRestart|TestFrameAct|TestPlanAmend|TestPlanControls|TestPlanConcurrent|TestPlanCapacity)$' ./...
bash tests/pg.sh history32 go test -race -count=1 -v -run '^(TestTaskActionReceipt|TestPlanControls|TestTaskStopScope)$' ./tests/live
bash tests/pg.sh history31 go test -race -count=1 -v -run '^(TestPlanControls|TestPlanConcurrent)$' ./tests/live
bash tests/pg.sh history30 go test -race -count=1 -v -run '^TestTaskContextBatch$' ./tests/live
bash tests/pg.sh go test -race -count=1 -v -run '^TestFrames$' ./tests/live
bash tests/pg.sh go test -race -count=1 -v -run '^TestT1003$' ./tests/live
bash tests/pg.sh go test -race -count=1 -v -run '^TestT1502$/^file_access$' ./tests/live
bash tests/pg.sh go test -race -count=1 -v -run '^TestWindowReentry$' ./tests/live
bash tests/pg.sh go test -race -count=1 -v -run '^TestT0703$' ./internal/runtime
go version
postgres --version
go mod verify
go build -mod=readonly ./...
go vet ./...
gofmt -l internal/runtime/{agent,context,runtime,tools}.go internal/runtime/providers/{openai,t04_02_test,task_action_test}.go internal/server/messages.go migrations/migrate.go tests/live/{t09_02,task_action}_test.go
bash -n tests/pg.sh
go test -race -count=1 -v -run '^(TestResponses.*|TestTaskAction.*|Test(Steering|FollowUp|Cancel)Contracts)$' ./internal/runtime ./internal/runtime/providers
git diff --check
git diff --cached --exit-code
```

## 最终结果与证据

Go 1.27.5 linux/amd64，PostgreSQL 18.7。每条 pg.sh 都在独立库中跑迁移并发、重复应用、身份和低权检查、TestT0601、漂移与未来版本拒绝。下表按上文命令顺序逐项取退出码。空库并发应用数 33 和 0。指定命令命中的测试无跳过，无匹配包未计为能力通过。

| WSL 开始时间 | 场景 | 退出码 | 观测 |
| --- | --- | --- | --- |
| 22:05:38 | plans 指定合跑 | 0 | 25→33，8 和 0。live 包 36.214 秒。TestTaskActionReceipt 16.56 秒，17 个直接子场景通过。TestTaskActionTerminal、五项 runtime 合同和一项 provider 合同通过 |
| 同上 | 原八项 | 0 | TestDM 1.76 秒、TestFrameInterruption 0.78、TestFrameRestart 12.85、TestFrameAct 0.43、TestPlanAmend 1.14、TestPlanControls 0.46、TestPlanConcurrent 0.43、TestPlanCapacity 0.77 |
| 22:06:24 | history32 | 0 | 32 上 TestPlanControls 0.45 秒，重复 0。并发 1 和 0，旧回执摘要不变。升级后控制 0.55、停止范围 7.12、动作回执 16.32 秒 |
| 22:06:58 | history31 | 0 | 并发 2 和 0，旧回执不变，控制 0.53 秒，并发控制 0.48 秒 |
| 22:07:09 | history30 | 0 | 并发 3 和 0，旧回执不变，TestTaskContextBatch 3.57 秒 |
| 22:07:19 | 空库 TestFrames | 0 | 2.07 秒，原帧协议与终态 |
| 22:07:26 | 空库 TestT1003 | 0 | 6.11 秒，原审批、重启与许可竞争 |
| 22:07:40 | 空库 TestT1502/file_access | 0 | 0.89 秒，专卷 196 字节，SHA-256 f9506b50…265e1 |
| 22:07:45 | 空库 TestWindowReentry | 0 | 24.48 秒，99 个压缩版本 |
| 22:08:18 | 空库 TestT0703 | 0 | 0.74 秒，权重 1 比 2 的 24 次中前者占 8。容量、老化、借用、截止和释放均过 |

22:06:06 前完成的 go mod verify、go build、go vet、gofmt -l、bash -n、离线竞态与 Git 两项检查退出码均 0。格式清单空，模块校验通过。离线 runtime 8 个、providers 5 个顶层用例通过，涵盖 Responses 原流和 Steering、FollowUp、Cancel。未启动付费外发，外部模型请求数 0，无上游请求 ID 或真实成本实证。

### ACT 与 INT 逐项边界

- ACT01、INT03–05。三问一次模型投影、一次公开答复，另有拒绝只核销一问后补答两问。询问、转述、否定、引用、暂停和指代不清用受控模型给出空动作，实际数据库无额外动作。两份独立待批工作先澄清再只停止第二份，保留第一份和原审批。直接暂停保留，恢复和审批沿原入口。未实测真实模型对自然语言、停顿或语音的识别率。
- ACT02。一次修改在原根将要求版本从 1 提至 2，撤销一份旧审批。重放仍仅一份 requirements_changed。跨 Bot 同一 start 入口校验候选后返回 delegate_unavailable，不创建对方工作或冒充已派发。引用其结果的加急为 dependency_failed。真实跨 Bot 认领仍属 V2-12。原控制事务和正式附件入口保留，未给新模型开放文件写权。
- ACT03–04。原输入根一份工作、加急一份，首个请求先进入公开顺序，再关联任务。实际承接者执行前必须经过原审批。加急缺权时保留普通工作，直接端返回 403。加入数值优先级的整组请求无动作、无消息。发出语义由受控主模型提供，服务端核对真实已登录客户来源和权限。
- ACT05–06。重复加急重读同一回执，另键同代次不刷新。既有审批等待不被绕过。队列用例在专库调节排队时间、优先级和公平账，真实 run.pick 在可回滚的试领中验证另一个账户先得名额、本账户先加急者先领、老化到顶的旧项优先、容量 0 拒领。并发停止后无活跃提升。已认领时返回 running，模拟认领者失租后原事件 attempts=2、claim_generation=2、只启动一次算术进程。真实运行中的工具在受控回调处暂留，直接加急不调整也不重启。撤销授权、过期和暂停分别验证。客户先取消再返回模型加急，实测只告知已停止。
- ACT07。受控错误承诺在真实拒绝时被替换，安静受理无首句，安静请求失败仍公开失败。截断流给出完整参数和已完成调用项，但无成功终止，PG 保留 unknown，工作数、停止代次和加急数不变，无新回复。正常原生流经同一解码器和真实数据库形成回执。不同低权连接分别用 run.send_receipt 与原 run.send_message 重放，回执全量摘要一致，篡改回复拒绝。关闭原服务及池后再连原库同样验证。原 TestFrameRestart 另有进程强制退出证据，未把断开连接写成 PG 进程重启。
- INT06–07。聊天与按钮交错、两次加急与取消并发均核对持久状态。MW-02 原 TestTaskStopScope 在 32 升级库复验巡检范围、异常依据、过期、撤权、迟到、已发效果及控件竞争，见原报告的夹具定义。巡检与客户竞争、聊天与客户竞争分开验证，未声称三个真实模型或设备同时运行。
- 费用与唯一派发。accepted 在等待阶段两份已结算模型预留，批准并交付后共三份，分别对应一次主决策、一次受限工作、一次交付。原代次的三次合法唤醒分别是初次领工、批准续行、观察后交付。站内两条 Bot 消息，仅一次独立算术进程。操作重放、加急、进度读取均未新增模型尝试。合成用量由受控模型返回，PG 的预留、账务、权限、幂等与状态更新是真实本地执行。

## 增量与停止

相对 MW-03 合成基线共 16 项，含本报告。下表的 15 个文件不含自引用。摘要算法为对仓内正斜线路径按 Ordinal 排序，各行使用路径、一个空格、文件大写 SHA-256，以 LF 拼接无尾换行后对 UTF-8 取 SHA-256。来源 39 项摘要 5CA2D87010FB9B4CF0A2E09091A22B6BD21FB91CB771C52EE86CCF97153DCC3C，15 项增量摘要 64B601C0518C1402D0FC017CEC72D7995A6DCA8EA85415FB3901B389C979398B。可对下表各文件以 git diff --no-index 对照 MW-03 同路径，33 SQL 和 task_action_test.go 的 live 用例为新增。未将外部蓝图或运行产物放入仓库。

| 路径 | SHA-256 |
| --- | --- |
| AGENTS.md | 7A3D7A607DFD7FBE9B5CAAB2450F603E7322C64C182562692ACEA3CEC92E5134 |
| README.md | D0EECBF1E19DFDDF4559A4AF10568FF73646BD75FE7F749A68631DB843D6E803 |
| internal/runtime/agent.go | 50696BB87066CFDD297486056E8B44F2E9B8313FAB107DBB7530E2B212CE9C1B |
| internal/runtime/context.go | 18E217EA6171FC1D1ECCD10D96F9B138D276DEDFBD795F8657D06BF0B18EAB0B |
| internal/runtime/runtime.go | B7DB14AD3AD1FB3EF016B40DE2F4ECED6CE2392F4DAB5DB6D7A8070913004444 |
| internal/runtime/tools.go | 92990082AF0013F82F2790D68D45F5603365436E3AF7748038FABB2A44569111 |
| internal/runtime/providers/openai.go | 3B6FA5D40875207A78FF53DC75A64DBFC3C47CEAACA7FD652CDD472851EAD99D |
| internal/runtime/providers/t04_02_test.go | 92EA2626CB3BBA3F63F7BE078CCF4388F2521546C261C1AFCA88D233A5B394B2 |
| internal/runtime/providers/task_action_test.go | CC5752FDADF18288848ACF1D99EF9F8D469E7910A520D83F95BED79692B0353B |
| internal/server/messages.go | F9E68EB23FF9775F8D4D7983579CEF2A211A8071574131B90090EF71C0AC9AAD |
| migrations/00033_task_action.sql | 23A0AA5DB3C313B29BA0DC7E10F0EBDD4CC55381155143E40641814E67E5552C |
| migrations/migrate.go | 5B4D776728D4C65655CD2AB347A2A304336691B4DAAF273B9FAE1874FA1493C5 |
| tests/live/t09_02_test.go | D4B193ED38BE27F13F300381F75B9833C3F6CF134CB828568AC13BF0593C50FB |
| tests/live/task_action_test.go | ED5B58D5AEAE28A6C453D9B521A724435BF527D221DD21BDB03EEF9FAEBAD9A1 |
| tests/pg.sh | B8F694240162E00E59A89106B818202ECE05495F8A86053D260D05EAEDBEE3B4 |

- 清理复核。33 份 SQL 与清单逐一一致。Windows 和 WSL 复核 8000、5173、57362、5432 没有相关监听，WSL 无 live.test，原有一个同前缀临时目录保留。来源 HEAD、39 项在途清单、原迁移 32 与空暂存保持不变。目标树对 HEAD 共 21 改和 24 未跟踪，含所有在途依赖。没有整树暂存、重置、提交、推送、部署或新建 CI。
- 工程结论为 MW-04 本地隔离范围通过。真实边界为 HTTPS、登录、Go、已有单一调度和执行链、PostgreSQL 权限与事务、清单和回执、实际子进程、专用附件卷。受控边界为主模型语义、流内容、费用用量、授权场景和部分并发时点。当前开发域的 work_hash 只允许原已核准的单目标算术样例，同一输入不能借新意图另开未授权工作。未接通的多目标执行者与跨 Bot 正式派发均不可用。无全链路、正式副模型、生产账单、真实换箱、短信、真机或整小时新增结论。未改 Web 或开放用户入口，无新增人工 UI 结论。资料空间和预览按钮保持暂停，历史 UI_REVIEW_PENDING 不变。
- 回退先冻结新领取及派发，保留已受理的原输入、事件、任务版本、加急代次、审核、Effect、公开与免发凭证。按原操作键逐一核对已发、未知和预留，先只读对账，不重发、不重复执行或扣费。只有一个派发者可恢复。已应用 33 后只能前向修正，不能改写 1–33 或向不识别新合同的程序回切。按 §25.1 G 保留依赖未提交的可复验增量。停在 MW-04，不进入 V2-10 或下一批。
