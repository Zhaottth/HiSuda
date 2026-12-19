# HS2-MW1 / MW-01 主模型三字段输出与离线验证

## 开工冻结

2026-12-16，Asia/Taipei。工作树 `C:\Users\ZhaoTerry\.codex\worktrees\v2-09\hisuda_v2_development`，分支 `codex/v2-09`，HEAD `bc13c37ad352f911e7e84eadbddac130dec9b77e`。已核对 `git worktree list`、`git status --short --branch -uall`、`git rev-parse HEAD`、`git diff --cached --name-status`、`git merge-base --is-ancestor 4b841c6 HEAD`，均退出 0。另两棵树分别为 v2-07 3667b2e、v2-08 4b841c6。暂存 0 项，在途已改 20 项、未跟踪 14 项。逐文件留取 SHA-256 用于本批结束时比对。

```text
 M internal/runtime/agent.go
 M internal/runtime/context.go
 M internal/runtime/model.go
 M internal/runtime/runtime.go
 M internal/runtime/store.go
 M internal/runtime/tools.go
 M internal/server/access.go
 M internal/server/dispatch.go
 M internal/server/messages.go
 M migrations/migrate.go
 M tests/e2e/t09_04.spec.ts
 M tests/live/t09_01_test.go
 M tests/pg.sh
 M web/playwright.config.ts
 M web/src/App.tsx
 M web/src/Library.tsx
 M web/src/Timeline.tsx
 M web/src/client.ts
 M web/src/types.ts
 M web/tsconfig.json
?? internal/runtime/providers/t13_01_test.go
?? internal/runtime/t13_01_test.go
?? internal/server/files.go
?? migrations/00026_context.sql
?? migrations/00027_files.sql
?? migrations/00028_file_access.sql
?? migrations/00029_share_fence.sql
?? migrations/00030_history_range.sql
?? tests/e2e/t15_02.spec.ts
?? tests/live/t13_01_test.go
?? tests/live/t15_01_test.go
?? tests/live/t15_02_test.go
?? web/src/Files.tsx
?? web/src/files.css
```

已读本树 AGENTS、README 交接与 V2-09 报告。T03.01、T04.01–02 有 README V2-02 证据，T09.01–03 有 V2-07 隔离开发域证据。V2-09 仍为 partial，保留 T13.01 未验项、核心短信 BLOCKED、T15.02 文件与窄屏触控 UI_REVIEW_PENDING、T09.04 未核费用及真机缺证。既有 00026–00030 迁移不动。历史实调授权不结转。

按 HS2-MW1 的 00、01 §25、03、06、07、14 #task-action、16 #action-tests、17 与 20 的适用范围核对，主稿 SHA-256 `810002530920043bd48c42a34838c90287dd1e16db2ffde784e4c5e7278ddc21` 与索引一致。主稿 §22.5、分册 14 和 Refactor_Diff_and_Removals.md 的 MW-01 行一致，旧稿哈希及历史检查器不改写本次决定。检索当前源码未见同名实现。已查 uniquePlanJSON、dmManifest.project、sendTool、validCall、ToolSpec、encodeResponses 及原调用限制。

本批只在 T03/T04/T09 的 Go Runtime 增加主模型私有协议和离线测试。白名单仅以下新文件。

- `docs/reports/HS2-MW-01.md`
- `internal/runtime/task_action_test.go`
- `internal/runtime/providers/task_action_test.go`
- `internal/runtime/task_action.go`

先写反例和供应商编码断言并观察首次失败，再实现严格编解码和单一 ToolSpec。按 ACT01–03、ACT07 区分结构证据与运行层缺口。仅使用 Windows amd64 本机 Go 1.27.5，GOTOOLCHAIN=local、GOPROXY=off、GOFLAGS=-mod=readonly，移除子进程 HISUDA_LIVE，不读密钥。计划运行两包 TestTaskAction、指定回归、全仓空匹配编译、gofmt 与差异检查。无生产注册、动作执行、数据库、Web、公开接口或原交接修改。完成报告后停在 MW-01，不暂存、不提交、不启动 V2-10 或后续工作单。

## 实际交付

**MW-01 离线协议通过，ACT01–03、ACT07 仅覆盖下表的结构部分。** 角色限同一 Go Runtime 的聊天主模型，工具名 `TaskAction`，版本 `1` 单列。`TaskAction@1` 仅标识内部合同。无新增决策模型、快慢分档、执行者或服务。副模型工作路径未接入。

| 新文件 | 本次内容 | SHA-256 |
| --- | --- | --- |
| `internal/runtime/task_action.go` | `taskActionScope.decode`、`encode` 共用候选与动作校验，`TaskActionTool()` 生成一份 ToolSpec | `94F3B71FA5A497FE885DE8C5BDED11BC243E3C8C51CB3C469385BDA5FC50D03A` |
| `internal/runtime/task_action_test.go` | 拒绝、往返、候选收窄、编码边界、工具摘要和短输入窗口 | `4E46B2B9B3843AA3EFD3BF3A6C8619B099DDCD5A3F53D9619EB9672B42F81A26` |
| `internal/runtime/providers/task_action_test.go` | 真实 `encodeResponses` 的请求、单工具和封闭参数分支检查 | `DC929E55DE85818CF43D1FA89BB7758D8D075ABADEB97EE91C7D2C0535BAEF95` |
| `docs/reports/HS2-MW-01.md` | 本报告，含开工清单与停止点 | 不做自引用 |

### 协议取舍

- 参数只含 `task_description`、`actions`、`reply`。复用 `uniquePlanJSON` 检查重复键与深度，再核尾部。用本机 Go 标准库的 `encoding/json/v2` 和 `jsontext` 区分缺失、空值和类型，拒绝非法 UTF-8、孤立代理项、大小写别名和未知字段。失败返回既有 ModelError 安全代码和零值，不返回部分动作。无新增依赖。
- 普通工具完整参数沿用 `validCall` 及 Responses 的 4096 字节上限。蓝图未给短字符串的具体数值，本批参照 00025 计划标题限制，简述和 goal 各至多 128 个 Unicode 码点。无动作时简述必须为空。仅调用方提供免发依据时允许空回复。文字不触发任何操作。
- 本轮受权任务、Bot、源片段候选由调用方传入，按精确引用匹配。新建省略 Bot 即本 Bot，改稿保留原任务并禁止改派。按 §22.5 的 `input_refs` 命名片段引用。本批把可选的分目标说明定义成 `goal` 与非空 `input_refs` 一组，保留片段顺序。指定目标与候选匹配仅证明结构可接受，真实权限、原消息版本和来源仍须由 Server 复核。
- 仅 `stop` 指向确切任务才能表达停止。`totop` 的命名目标和 `result_of` 互斥，后者从整个数组的 0 号动作计数，只可向前指向 start。引用改稿时按原任务查冲突。改稿可同时加急，停止与改稿、加急互斥。拒绝同组同 Bot、同目标说明和相同有序引用的重复新建。不同源片段可以交给同一 Bot。未判断语义等价或跨请求去重。
- `encodeResponses` 原有单工具、strict、禁止并行和 auto 选择保持原样。各参数分支只含必填键并关闭额外字段。工具定义未装入 `dmManifest.project`，原 `sendTool` 的正文、改稿及附件约束仍有生产调用者。保留 SendMessage、公开帧、历史和计划工具，不替换或删除旧路径。没有执行、发布或双写。auto 并不保证上游必定调用工具。

## 复现与首败

执行目录为上文的 Go 工作树。以下环境仅作用于验证子进程，未读取或注入密钥。

```powershell
$env:GOTOOLCHAIN = 'local'
$env:GOPROXY = 'off'
$env:GOFLAGS = '-mod=readonly'
$env:HISUDA_LIVE = $null
go version
go env GOTOOLCHAIN GOPROXY GOFLAGS GOMOD
go test -count=1 -v -run '^TestTaskAction' ./internal/runtime ./internal/runtime/providers
go test -count=1 -v -run '^(TestT1301|TestSteeringContracts|TestT0502InFlightToolProtectedAndRevokeImmediate)$' ./internal/runtime ./internal/runtime/providers
go test -count=1 -run '^$' ./...
go vet ./internal/runtime ./internal/runtime/providers
gofmt -l internal/runtime/task_action.go internal/runtime/task_action_test.go internal/runtime/providers/task_action_test.go
git diff --check
```

- 17:36:22，先写两个测试文件再跑专项，退出 1。taskActionScope、taskAction、taskOperation 和 runtime.TaskActionTool 尚未定义，两包编译失败，未执行断言。
- 17:37:31，补实现后首轮专项退出 1。Runtime 通过，TestTaskActionResponses 比对输入失败。先把消息解到 `[]any` 再序列化会按 map 键顺序输出，与原结构体字段顺序不同。改为保留请求中 input 的原始 JSON，逐字节对照原两条消息的编码。`go test -count=1 -v -run '^TestTaskActionResponses$' ./internal/runtime/providers` 退出 0。未修改适配器或放宽输入断言。17:38 两包专项和指定回归均为 0。
- 审查补测 `go test -count=1 -v -run '^TestTaskActionReject$/^repeated_(local_start|delegate)$' ./internal/runtime` 退出 1。两条完全相同的新建提议曾被接受。按 §22.5 对照本组前项后拒绝，保留同一接收方的独立目标。两条反例和不同片段正例均已进入最终专项。

### 实际运行结果

| 时间或命令 | 退出码 | 实际检查与跳过 |
| --- | --- | --- |
| go version、go env | 0 | go1.27.5 windows/amd64，local、off、-mod=readonly，GOMOD 位于指定工作树 |
| 17:39:42 最终 TestTaskAction 专项 | 0 | runtime 0.015 秒，TestTaskActionReject 84 个子例、TestTaskActionRoundTrip 14 个子例、TestTaskActionScope、TestTaskActionEncode、TestTaskActionTool。providers 0.013 秒，TestTaskActionResponses。6 个顶层测试，0 跳过 |
| 17:40:08 指定回归 | 0 | runtime 0.033 秒，TestT1301 最小窗口 2818、TestSteeringContracts 8 个子例、TestT0502InFlightToolProtectedAndRevokeImmediate 2 个子例。providers 0.012 秒，TestT1301 动态偏移 470、共同前缀 487、变更后 170。4 个顶层测试，0 跳过 |
| 17:40:09 全仓 `-run '^$'` | 0 | 6 包编译检查。4 包无匹配，2 包无测试文件，实际执行测试 0。未据此验收功能 |
| 两包 go vet，三个 Go 文件 gofmt -w 后逐个 gofmt -l | 0 | 无诊断，格式无差异。仅格式化本批新 Go 文件 |
| git diff --check、逐文件检查 | 0 | 已跟踪差异无空白错误。该命令不覆盖未跟踪文件，另读四个新文件并检查 UTF-8、无 BOM、LF、行尾空白和文件末尾换行 |

**离线实测**覆盖真实 Go 编解码、4096 字节边界、给定短输入下的 fitsWindow、真实适配器请求体和单工具约束。两问原序保留，额外工具被拒。代码引用检索仅命中本批三个 Go 文件。**受控样本**为手写的模型输出、候选引用、免发开关及既有回归的受控模型。没有让模型判断意图，没有发出网络请求、执行动作或触及数据库。外调 0 次，费用 0，无 request、Effect、任务版本、认领或交付回执。未测真实供应商 Schema 接受度、上下文容量全范围或计量。

## ACT 对照与未验范围

| 用例 | 已验证的协议层 | 仍缺的运行层证据 |
| --- | --- | --- |
| ACT01 | 纯聊、连续两问、引用“别干了”、问进度与澄清的空描述和空动作，明确停止一项，截断拒绝。请求只带一个函数，未追加分类输入 | 真实语义理解、连续未答项保留、仅公开 reply、运行时零误停与无额外调用 |
| ACT02 | 同组改稿和给获准 Bot 派活，原任务、分目标和片段顺序保留，撤去候选后编解码均拒绝 | 原键重放只升一次版本、认领一次、跨 Bot 权限及上下文原文和附件核对 |
| ACT03 | 新建后加急，验证 0 和非零位置。拒绝双目标、空目标、自引、前引、非 start、重复和冲突 | 真实受理顺序、前项失败或权限不足的分项回执、普通工作不重建、加急只生效一次 |
| ACT07 | 免发开关控制空 reply。提议及回复保持分离，非法结构无部分输出，单工具请求不包含其他执行入口 | Server 拒绝时纠正“已受理”、免发凭据、原生帧重放去重、私有结构不泄漏、只发布一次 |

## 差异复核、回退和停止

按 G 复核。HEAD 与分支未变，暂存区为空。开工 34 项的 Git 状态和文件 SHA-256 逐项相同。按开工清单顺序，每行取原 `git status --porcelain=v1 --untracked-files=all` 状态与路径、一个空格、文件大写 SHA-256 和 LF，合并后 UTF-8 摘要为 `D36043EDA05C5CEE698E7A54CB1DF8E363DE27279C1CEBF3C7722EF4E2D994BC`。新增仅上表四项，均未跟踪。未改依赖、锁文件、原交接或旧工程，未推送、部署、建 CI。

本批离线目标无剩余阻塞。运行层和原 V2-09 待验项保持原状态。回退前核对四个新增文件仍只含本批内容，若有后续编辑先保留，再仅移除本批新增内容。无数据库、注册或服务回退，不清理原在途文件。未执行破坏性回退。后续接线须另按任务核实受权候选、实际受理和发布回执等前置。本轮停在 MW-01，未提交，未进入下一批。
