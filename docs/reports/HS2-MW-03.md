# HS2-MW1 · MW-03 连续追问、任务索引与上下文文件

## 开工冻结

Terry 2026-12-16 20:50 台北放行 MW-03，随后授权操作独立工作树。主稿 81000253…DC21、00 入口 99065219…F653 与 MW-02 相同。按 01 §25、03、04、06–08、13、14、16、17 和 Refactor_Diff_and_Removals 29、31、33、34、37 行。V2-09、MW-02 原先的未验项不据此转为通过。旧 Rust 目录、来源树、UI、外部账号、真实费用、短信、派发与 MW-04 均不动。

git worktree list、status --short --branch、rev-parse HEAD 核对源分支 codex/v2-09、codex/mw-02、新建 codex/mw-03 均 bc13c37ad352f911e7e84eadbddac130dec9b77e。按 MW-01 摘要法，前两树分别 41 项 E020B812C02B013669657308D71A8E0F1CD4B598B813177FD1354AB44D0304DE 和 31 项 F5DBAF91B95C8442BD68A9C0076A3AA38CC42A04E0724DD478574B7C34E0E1AB。新树装配 MW-02 报告列明的 V2-09 原 26 项及 V2-09、HS2-MW-01 两报告，再逐差异合并 MW-02 清单七项。无忽略文件、资料、Web 在途改动或构建物。Windows 与 WSL 相关端口空闲，WSL 已有 1 个临时目录保留。Go 1.27.5、PostgreSQL 18.7。

本批写入仅 docs/reports/HS2-MW-03.md、README.md、AGENTS.md、migrations/00032_task_context.sql、migrations/migrate.go、tests/pg.sh、tests/live/task_context_test.go、internal/runtime/{runtime,context,store,agent,frames,task_context}.go。先验 history30 → 31、任务控制、历史窗口、文件访问，再建三问、插话与重投反例。实现后跑指定五条竞态命令、空库、升级、重复迁移、关联回归、格式、构建、vet、差异及清理。只使用 WSL 合成身份、现有本地隔离专库和受控模型。未满足整体验收不提交。停在真实派发之前。

## 前置与范围细化

20:54:23 WSL history30 原 30 重复 0，升 31 并发 1、0，再跑 0，旧 task_control 的 payload_hash 保留。TestPlanControls、TestPlanConcurrent、TestTaskStopScope 均通过，退出 0。20:54:44 plans 以 TestHistoryRange、TestHistorySearch、TestT1301 合跑退出 1。前两项及 runtime 和 providers 的 T1301 通过，live 等待首答时查到 interrupted|answered，实际是其他包 TestHistoryRange 的开发 Run。20:55 独立空库 TestT1301 通过，plans 的 TestT1502/file_access 通过，均退出 0。开工阶段 pwsh 字符转换写入命令语法失败未落报告，修正后冻结。共享文件应用差异时首次 SHA 比对发现换行差异，核实仅 CRLF 后转 LF，31 项原字节全部匹配。

为保持指定合跑的有效断言，增补 tests/live/t13_01_test.go 按本例身份隔离统计。为验证多来源 SendMessage 及精确改口，同步增补 internal/runtime/tools.go。原 test helper、原工具能力和历史断言保留。

## 反例与回归调整

20:57:35 在 31 运行 plans 的 TestTaskContextBatch，退出 1。三问和第二条跨连接原键重投后，模型只见 1 条而非 3 条。中途插话保住了气泡，但下轮未见前缀、原问题和任务索引。32 草案回归时 TestDM 报 private history，旧断言把当条固定为 InputIDs[0]，与未答原文按原序前置冲突。增补 tests/live/t09_01_test.go，改为精确验证本轮所有合法来源及顺序，仍断言只见一条 user 投影、无私有答案和工具，保留失权及失败配对断言。

21:12 原 TestT1003 重启后直调 run.pick 的夹具退出 1，旧版缺 TurnVersion 由新围栏按 42501 正确拒领。增补 tests/live/t10_03_test.go 这一个直接调用者，先检查原签名拒领，再按 2 领取并保留原许可竞争断言。

## 调用链与改动

- internal/server/messages.go 的 customers.messages 保留 HTTPS、会话、Origin、父消息、正文与原键回执。00014 的 app.accept_message 由 32 替换函数体，同事务追加 app.dm_inputs，沿用原消息、根、事件与序号。每条输入一个来源，记录当时获准的分享。app.turn_sources 固定一次请求可使用的集合。旧数据仅回填已有事实，不追认分享。
- internal/runtime/store.go 的 DMs.Process 仍通过 run.pick 共享调度。run.admit_dm 沿用原租约，app.bind_turn 在原事务按房间序号核对同 Bot、会话、本人、房间、权限和受众。已受理的额外事件同批完成交接，每条输入分别记历史。后续请求按缺口找回未答项。受控工作目标和已开始的工具不当成聊天重派。领取时最多看 16 个邻项，开发根 4096 的窗口内给输入预分配 1450 字节，逐条扣除封装余量。未纳入的 ready 保留原事件，最终按真实投影再核窗口和计费。单项超限仍有模型错误与持久输入，不承诺自动拆解任意超长单句。
- runtime.go 的 dmManifest.project 把完整 InputIDs、动态尾部和指纹交给 agent.go 的唯一 RunAgent。原始聊天、帧、总结和交付重入均有 task_index。索引只投影当前工作和可披露进度，按可见字段摘要核对版本，超过目录预算标记不完整。真实目标仍由 app.work_target 在同范围查全最多两个候选判断唯一性。读不到必要来源则本轮失败，不能猜目标。没有新增分类器、模型、业务工具或外发。保留已验的算术及计划工具回归，未接 MW-01 实际派发。
- context.go 保留 fitsWindow、contextWindow.apply、受权前缀和闭合配对。app.history_window 核对原工具回执或已封口的正式帧、每个来源修订和分享。按实际回答恢复原句。总结请求只带闭合历史和当次索引，不推进新输入采用。00030 的 run.read_range 有独立开发身份、64 条分页及历史链校验，未改为私聊读通道。多人不获私人 Main，原表仅支持本人加一位 Bot 的私聊。未实现多人房间。
- tools.go、frames.go 与 SQL 的 app.publish、app.frame_commit 共同核对多来源回答和改口目标。普通单问保留原 body、amend、attachment。多问已答 ID 必须为本轮子集，改口只应用一次。按输入 ID 去重，不按文本相同去重。迟到或撤权保留原效果和工具结果，不自动外发。公开帧仍由原流关闭事务判定，半截不核销。用户插话沿用 13 的中断通知和前缀，下一次合法领取带入可见前缀引用及最多 128 字符。接收、入模、回答和要求动作由 event_id、model_id、answer_id、action_id 分开取证。run.write_fact 不再把私有模型成功当成正式答复。
- internal/runtime/task_context.go 与 app.context_page、run.read_task_context 是受限读接口。实测范围为一位拥有工作权限和 files.task 的当前 Bot，通过真实 run.fence 验运行、代次、租约和登录。随任务与修订登记 app.files 中间文件，按需构建 app.file_versions，依据要求版本和授权原子切换目录。逻辑 JSONL 以 app.context_blocks 引用不可变来源范围，每块最多 96 字符，按行和整文件校验 SHA-256，未变块复用。目录与分块均在专库短事务内用授权原文生成，不复制正文到用户卷，不需要 Box。原文件上传、分享和下载仍走既有实体文件底座。没有新增公开接口或下载地址。
- 只返回短目录、当次需要的片段及续读位置。按策略、调用上限、剩余窗口、2048 取小，UTF-8 字节作保守估算。提交过且有明确引用的改口保留前后关系，未指明范围的补充不猜测替代对象。app.context_reads 分版本、Run、工作者、代次和块记读取，无真实工作模型采用证明，adopted_by 保持空。没有伪造已送达、已采用或派发。只覆盖内部逻辑文件，未验证独立对象卷加密、真实换箱、不同接收者的并行采用或外部委派。


## 修复记录

各异常均发生在一次性专库，保留 1–31 已用 SQL 与清单。未把草案应用到持久库。

- 生成初稿时 SQL 提取包含旧删除语句，迁移 42883。移除误带的 preferences 与旧签名删除语句，核对受理登记位置。原文投影里 JSON 操作符缺括号报 22P02，按语句定位修正。后续编排函数定界符误变为单个美元符，迁移报 42601，已修正。未填目录指纹时按预期拒绝 schema_drift，退出 1，并发连接在清理阶段有 57P01。以实测稳定指纹锁定后重新全量验证，未跳过漂移校验。
- TestWindowReentry 第一次复测在计划创建后报 42501。计划转算术时索引发生变化，此处原工具请求仅消费工作来源。排除该步骤未使用的聊天索引后，聊天、总结和交付仍精确核对动态投影。TestT1002/stale_source 曾将已过时的修改要求判成 cancelled。改成领取前先核主体和原始来源，入场后核任务要求，旧要求失效保留 failed，真实撤权仍取消。均曾退出 1。
- TestTaskContextFile 首次用例期望分两页，但 1200 字节可容整份 1048 字节，退出 1。缩小请求剩余窗口到 900，保留逐页及整份摘要断言。空游标、错代次、错引用、低预算、失效版本、过期、缺块及撤权按真实返回核验。
- 21:18:17 开始的首轮五条指定命令均 0。额外 TestFrameInterruption 于 21:19:56 退出 1，未声明 answered 的多输入帧没有可核销项，空集合聚合产生 NULL，触发 23502。仅有非空已核销集合时更新历史处理水位，空集合保留原值。未降低断言或延长超时。最终迁移 SHA-256 为 d7b4756b205a6e8f9651044ab4fbfa244869b6eb24a3326b03ba4d9819908aef，目录指纹 db457198d67724fcfa11ea3b51e87af75bebfe332e27c6d15ef98ba75e1a310f。

## 复验步骤

Windows 工作树 `C:\Users\ZhaoTerry\.codex\worktrees\mw-03\hisuda_v2_development`，在此目录进入 WSL Bash。先核对 127.0.0.1 的 57362、8000 及 5173、5432 无冲突。测试只使用原脚本专库与回环服务。前置在未增加 32 时分别运行 history30 的 TestPlanControls、TestPlanConcurrent、TestTaskStopScope，plans 的 TestHistoryRange、TestHistorySearch、TestT1301，plans 的 TestT1502/file_access，单独 TestT1301 及新反例 TestTaskContextBatch。命令形如以下对应行，均带 -race -v -count=1。

```bash
set -eu
export PATH="$HOME/.local/share/hisuda/v2-01/go/bin:$HOME/b16/pg/usr/lib/postgresql/18/bin:$PATH"
export LD_LIBRARY_PATH="$HOME/b16/pg/usr/lib/x86_64-linux-gnu" GOTOOLCHAIN=local GOPROXY=off GOFLAGS=-mod=readonly WEB_REAL=0
unset HISUDA_LIVE HISUDA_OPENAI_TEST_KEY PREDICTION_LIVE PREDICTION_CASE WEB_SESSION HISUDA_DEV_TOOLS HISUDA_WEB_ROOT HISUDA_FILE_VOLUME
export GIT_DIR=$(wslpath "$(sed -e 's/^gitdir: //' -e 's/\r$//' .git)") GIT_WORK_TREE=$PWD
test "$(go env GOVERSION)" = go1.27.5
test "$(git branch --show-current)" = codex/mw-03
go version
postgres --version
bash tests/pg.sh go test -race -v -count=1 -run '^(TestFrameInterruption)$' ./tests/live
bash tests/pg.sh plans go test -race -v -count=1 -run '^(TestTaskContextBatch|TestTaskContextFile|TestHistoryRange|TestHistorySearch|TestT1301)$' ./...
bash tests/pg.sh go test -race -v -count=1 -run '^TestWindowReentry$' ./tests/live
bash tests/pg.sh go test -race -v -count=1 -run '^TestWindowRevoked$' ./tests/live
bash tests/pg.sh go test -race -v -count=1 -run '^TestWindowShortPairs$' ./tests/live
bash tests/pg.sh plans go test -race -v -count=1 -run '^TestT1502$/^file_access$' ./...
bash tests/pg.sh history30 go test -race -v -count=1 -run '^TestTaskContextBatch$' ./tests/live
bash tests/pg.sh history31 go test -race -v -count=1 -run '^(TestPlanControls|TestPlanConcurrent|TestTaskStopScope)$' ./tests/live
bash tests/pg.sh go test -race -v -count=1 -run '^(TestDM)$' ./tests/live
bash tests/pg.sh go test -race -v -count=1 -run '^(TestFrameAct)$' ./tests/live
bash tests/pg.sh go test -race -v -count=1 -run '^(TestT1002)$' ./tests/live
bash tests/pg.sh go test -race -v -count=1 -run '^(TestPlanAmend)$' ./tests/live
bash tests/pg.sh go test -race -v -count=1 -run '^TestFrames$' ./tests/live
bash tests/pg.sh go test -race -v -count=1 -run '^TestFrameRestart$' ./tests/live
bash tests/pg.sh go test -race -v -count=1 -run '^TestT1001$' ./tests/live
bash tests/pg.sh go test -race -v -count=1 -run '^TestT1003$' ./tests/live
bash tests/pg.sh go test -race -v -count=1 -run '^TestTaskVolume$' ./tests/live
go test -race -count=1 -v -run '^(TestTaskAction.*|Test(Steering|FollowUp|Cancel)Contracts)$' ./internal/runtime ./internal/runtime/providers
go mod verify
go build -mod=readonly ./...
go vet ./...
gofmt -l migrations/migrate.go internal/runtime/{agent,context,frames,runtime,store,task_context,tools}.go tests/live/{t09_01,t10_03,t13_01,task_context}_test.go
bash -n tests/pg.sh
git diff --check
git diff --cached --exit-code --name-status
```


## 最终结果与证据

按上面命令顺序。台北时间 2026-12-16。秒数为 Go 输出的顶层用例时长，另标明包耗时的除外。每次专库先跑 TestT0601 和两角色低权 SQL，检查错误身份和未知库，随后并发迁移、重复应用、漂移和未来版本拒绝。

| 开始时间 | 范围 | 退出码 | 观察 |
| --- | --- | --- | --- |
| 21:22:02 | 空库 TestFrameInterruption | 0 | 并发 32 与 0，重复 0。修复后 0.98 秒，通过未显示、已显示、已 seal 三种插话，保留旧尝试用量 |
| 21:22:10 | plans 指定合跑 | 0 | 25 升 32，7 与 0。TestTaskContextBatch 3.38，TestTaskContextFile 0.90，TestHistorySearch 3.21，TestHistoryRange 0.19，TestT1301 在 runtime、providers、live 各 0.08、0.01、1.00。live 包 9.521 |
| 21:22:26 | TestWindowReentry | 0 | 29.49。202 条输入，99 个压缩版本。重启重新登录后仍读到改口，仅一次算术进程，要求版本 2 |
| 21:23:03 | TestWindowRevoked | 0 | 0.66。安装摘要时 42501，未写入旧摘要，未发第三答 |
| 21:23:08 | TestWindowShortPairs | 0 | 1.53。18 对短交流，原始输入保留 |
| 21:23:13 | plans TestT1502/file_access | 0 | 0.97。25 升 32，真实专卷 196 字节，摘要 f9506b50…65e1，覆盖版本、范围、分享及撤权 |
| 21:23:24 | history30 | 0 | 旧客户 TestPlanControls 0.40，30 重复 0，并发 2、0，升级回执摘要一致。TestTaskContextBatch 3.60 |
| 21:23:34 | history31 | 0 | 原清单验证、旧客户 TestPlanControls 0.40，31 重复 0，并发 0、1，回执不变。Controls 0.56，Concurrent 0.50，TaskStopScope 7.04。旧写者 HS002，竞争有 200 和 409，已完成工具只执行一次 |

### INT 与 MW 对照

- INT01 由 TestTaskContextBatch/ordered 与 TestTaskContextFile 分验。三次 HTTPS 受理，第二次断开空闲连接按原键重投，返回同一回执。三条原文、ID 与顺序一致，三项正式回答关联同一发布。等待中实际任务只有第三条产生 requirements_changed。多问不会重复创建报告。controlledDM 预先给出缺少证据的说明和修改选择，未验证真实语义能力。
- INT02 由 partial_answer、interruption、split_and_compact、source_changed 和历史回归覆盖。只核销中间一项后，下一次为第一、第三和新增问题。可见半截保留 interrupted，插入两问后同轮能看到三条身份和原前缀。四条各约 930 字节长输入分段交换，压缩同样带索引。修改第二条修订后拒发，三项仍未答。另有原进程重启专项，未实测跨设备网络。
- MW02 由 ambiguous_or_stale_index 及原窗口和改口回归覆盖。两项在等批准，模型得到两个可见候选，未授予 amend。使原件失效后本轮失败且未入模，未另建。真实模型能否主动澄清未验。任务清单按短快照整份刷新，超限标明不完整；没有跨房间或真实群聊联测。
- INT11–12 由 TestTaskContextFile 覆盖原话与三次已提交补充、引用更正、真实表格文本版本、旧执行者和旧游标。索引版本 1 到 4，首次只读简报，指定源可读相应增量。断开原读取路径后从另一个低权池续读，同一文件哈希不变。错工作者、旧代、已释放租约 HS002，错文件与过时版本 HS010，错来源 42501，剩余 8 拒绝 HS005，过期 P0002，缺块 HS011，撤销分享 42501，旧交付 send_denied。已开始的算术仅一次，客户库列表无内部文件。仅在合成专库中注入失效与缺块。
- INT13 只取到本地观察。首版简报估算 234，内容两页实长 547 和 501 字节，逐块和全文件哈希一致。受控协议中的模型用量与缓存标记不是上游计量。未做同模型全文和按需的冷热缓存对照，未得到真实成本、正确率或漏答率，不推算节省或声称整项通过。


### 本次增量指纹

相对 V2-09 经核对的后端、两份报告和 MW-02 七项增量合成的基线共 17 项，含本报告，不做自引用。文件为 UTF-8 LF。固定 Go 1.27.5、GOTOOLCHAIN=local、GOPROXY=off、GOFLAGS=-mod=readonly，未增依赖或改锁文件。上游临时测试授权不结转。

| 文件 | SHA-256 |
| --- | --- |
| AGENTS.md | `8D99833E805A56703844EC59CC9C799575334907F5BDD8985046C333CC8B39E5` |
| README.md | `29EEA3C8ED5194ACA012E575856D150B3E47D485870FD8BC31CB0726B1A6409C` |
| internal/runtime/agent.go | `B3DD00EE7601BB362CD6EBDEBFACA9CEFDAE482EECD80ADD72830F9505695609` |
| internal/runtime/context.go | `A0DB9CB3D0200E585F87C3D145236C75751FF44C6AA781A352883DFD2530F811` |
| internal/runtime/frames.go | `FB8C3D8B71FC43FE6600D739ADCCD06E9529258DE56C95E30AD54F877BC79C3D` |
| internal/runtime/runtime.go | `3AE7DAE6FB4201D224F4F723396D59A648155226C9B34CE883FA6F77E7D77FCF` |
| internal/runtime/store.go | `65690E8713E1F3B475443CF1AEC73BA32968249F8E77F1EC1C65FA7D5358BB8B` |
| internal/runtime/tools.go | `2CA46CC0E3D3408E221DD12DE82D62802C3DB88E44A622D7300B5866BE0F8B74` |
| migrations/migrate.go | `A100C7F0AF82843AF26EB4CBE5C104A523B130678531B26D53E1A8E2AAE19DC1` |
| tests/live/t09_01_test.go | `6B88C9CF8B8DD27A9CC5908C859BE942F35C280791002607E958E373F6744B88` |
| tests/live/t10_03_test.go | `D8C56BAFBDD872CC61F3FE0FDB4007946482F97145C1E24870768AB938D0554C` |
| tests/pg.sh | `4CD3F0B89B624B5EFD8D3541A46F900788CA03BD60E018DC6E05F95F40ED3844` |
| internal/runtime/task_context.go | `5FF1A916FDF730559446768164D8D5D4C712B39BC28453A79FF96B22E7C28300` |
| migrations/00032_task_context.sql | `D7B4756B205A6E8F9651044AB4FBFA244869B6EB24A3326B03BA4D9819908AEF` |
| tests/live/t13_01_test.go | `ED908E8B62FC35957C51AA41304803DE9696EF849B43417DD703C326EFE6EE8C` |
| tests/live/task_context_test.go | `9E0513737A8EBDE28A52B44F79CF6EDD87DFA93BD2A93574C840E5E71AF23D14` |


## 关联回归、交接与停止

- 最终 WSL 串行回归于 21:25:09 结束。上述 17 条 pg.sh 命令分别取管道退出码，全部为 0。除上表 8 条外，TestDM 1.52 秒，TestFrameAct 0.53，TestT1002 3.88，TestPlanAmend 1.12，TestFrames 1.98，TestFrameRestart 12.79，TestT1001 3.37，TestT1003 6.06，TestTaskVolume 0.54。中断重启保留可见前缀、unknown 与 disputed，未再次生成。撤权、错误代次、旧协议拒领均为预期负例。没有匹配专项跳过。无测试或无命中包不算功能证据。
- 同一版本离线 TaskAction 共六项，Steering、FollowUp、Cancel 各一项通过。21:23:43 再验 go mod verify、build、vet、gofmt、bash -n 与两条 Git 检查，均 0。32 份 SQL 逐一匹配清单。工作树对 HEAD 共 18 改、21 未跟踪，含继承改动。除本报告外 16 项增量按上表再次核对。两棵来源树 HEAD、摘要和空暂存保持开工状态。21:25:18 Windows 与 WSL 未见上述相关监听，WSL 无 live.test，原有 1 个临时目录保留。
- 工程结论为 MW-03 限定范围的本地开发和回归通过。真实执行包括 Go、HTTPS 登录、受理、低权 PostgreSQL、旧库升级、文件卷、受限 JSONL 读取、算术进程和服务重启。回复、工具选择、用量和部分异常均为受控条件，无付费请求 ID 或外部账单。V2-09 与 MW-02 历史状态保留。未开实调、短信、实体手机、整小时、真实费用或外部派发。无 Web 改动，无本轮新增 UI 人工验收，原 UI_REVIEW_PENDING 不变。
- 回退时停新领和新派发，保留原 run.events、历史、输入集合、分项回答、已提交动作、文件版本与读取证据。按原键核查所有在途及未知效果和预留，未确认不得重发、执行或扣费。旧 DM 客户缺 TurnVersion=2 在领取前 42501，不能消费新版。若已应用 32，仅用下一编号前向修正，不回写迁移，不向旧客户端降格来源。保留交接和差异供复核。依据 G，未提交整批或混入依赖的未提交部分，未推送、部署或新建 CI。停在 MW-03。
