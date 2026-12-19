# hisuda

本地开发使用 `main`，工程进度到 [V2-18](docs/reports/V2-18.md)，数据库迁移为 1–111。合并包含 [资料空间与文件预览](docs/reports/V2-09.md)、[个人群聊](#个人群聊开发分支)、[技能和脚本](docs/reports/V2-17.md) 以及云电脑更新。验收和外部服务授权以各批记录为准。

## 本地开发

在仓库根目录运行以下命令。`cmd/hisuda` 是唯一程序入口。Go 使用本机 1.27.5，前端依赖由 `web/package-lock.json` 锁定。

```powershell
$env:GOTOOLCHAIN = "local"
$env:GOPROXY = "off"
go version
go env GOOS GOARCH GOMOD
go mod verify
go build -mod=readonly ./cmd/hisuda
go run ./cmd/hisuda --help
.\hisuda.exe --version
go test -v -count=1 ./...
go vet ./...
npm --prefix web ci
npm --prefix web run build
```

帮助和版本返回 0，不读配置、密钥，不联网。参数无效时向标准错误输出用法，返回 2。V2-04 起由 go.mod 与 go.sum 锁定依赖。Windows 上运行 `go test -race -count=1 ./...` 另需启用 cgo 和兼容的 C 编译器。

完整 Go 测试需要空闲的回环端口 `8000`。已有预览运行时可在单独的网络命名空间内复验。需要 PostgreSQL 的用例通过 `tests/pg.sh` 运行，每次使用独立临时库，详见下方各批命令。

## 历史验收索引

旧分支名和进程号用于追溯当时的环境。复验时从 `main` 的仓库根目录开始，以本次临时环境为准。

> V2-18 交接见 [V2-18](#v2-18-云桌面与示范隔离复验) 和 [逐卡报告](docs/reports/V2-18.md)。仅限本地隔离验证，未获 G 或用户界面签收，外部放行关闭。

> V2-17 交接见 [V2-17](#v2-17-技能资源脚本与快照) 和 [逐卡报告](docs/reports/V2-17.md)。Goose 95。以下较早批次按当时进度保留。

> V2-13 交接见 [V2-13](#v2-13-权益与首次体验) 和 [逐卡报告](docs/reports/V2-13.md)。以下保留前批记录。上一批交接见 [V2-12](docs/reports/V2-12.md) 和 [复验说明](#v2-12-子代理委派与自动化)。Goose 56。V2-12 四卡指定用例及单私聊点名委派已在受限开发域复验。前序记录见 [V2-11](docs/reports/V2-11.md) 和 [复验说明](#v2-11-信息查询文档与群聊)。当时为 Goose 43。前批 [V2-10](docs/reports/V2-10.md) 的设备核心、无头执行和换箱文件保留。V2-09 界面已于 2026-12-16 22:12 获 Terry 确认。下文按批保留当时记录。

> **V2-01 至 V2-07 交付进度**：`V2-01`（T00.01–T02.01）`pass` · `V2-02`（T03.01–T04.02）`pass` · `V2-03`（T05.01–T05.03）`pass` · [V2-04](#v2-04-数据库与持久历史)（T06.01–03）`pass` · [V2-05](#v2-05-租约调度与恢复)（T07.01–04）开发域 `pass` · [V2-06](#v2-06-产品入口预算与身份)（T08.01、02、04、05）开发域 `pass` · **V2-07 验收 partial**（T09.01–03 已通过隔离开发域验收，T09.04 已实现，[浏览器界面已确认](docs/reports/V2-07.md#浏览器界面人工验收)，[付费私聊收信检查通过](docs/reports/V2-07.md#付费模型收信检查)，预测超时，真机触控按用户安排后移）。请勿从零重做已通过批次，详见 [AGENTS.md](AGENTS.md) 与下方各批记录。

## V2-01 本地交付

### T00.01 建立并编译单一 Go 程序

- 基线为空仓，提交以 `git log --diff-filter=A --format=%H -- go.mod` 定位。新增 go.mod、cmd/hisuda/main.go、cmd/hisuda/main_test.go 和本说明。无 schema、配置、迁移、业务协议或服务。
- Windows amd64，go1.27.5，go.exe SHA-256 为 `cd2b16395b939317e74e2237612ebd7a95cca6d423427f71905fb26341cdb109`，go.mod SHA-256（LF）为 `e09859a167de4fd762258f7e99e36b6ad1f57cbc8ea274843fbc050622ddce82`。
- 2026-12-15 20:11:30–20:11:45 +08:00，以上命令与 `go test -count=1 ./...` 均退出 0。TestT0001 七个子测试全部通过，无跳过。实跑 `hisuda.exe --bad` 和 `hisuda.exe chat --config` 均按预期退出 2。新临时目录只复制 go.mod 与 cmd，GOPROXY=off，连续两次删除输出后重建并运行帮助均成功，两次二进制 SHA-256 均为 `7954e826bec2e59f66755d2c7bd3b6fc0d88ccf8eef95ff5b6cd567feccb1cc7`。
- 业务外发 0 次，费用 0，无业务关联 ID。仓库核对使用 GitHub get_repo（仓库 ID 1497725928）及 git ls-remote（无引用），仅设置本地 origin。未部署，未创建 CI。回退时先撤销依赖本项的提交，再用 `git revert <T00.01提交>`。下一项 T01.01 依赖本项整卡通过。
- 整卡 pass。补充检查 go test -race -count=1 ./... 首次退出 1，因本机 CGO_ENABLED=0 且缺 C 编译器，未运行竞态测试。补验 pass。通过 GitHub API 查询 LLVM-MinGW 20261202，首次下载超时后分段续传，验证 UCRT x86_64 zip SHA-256 为 89853ceeae5863c9e69b13576d0da910b586aff5b250a3a4c2951cd71b497158。在临时目录解出提交 4d73be50375fd5dee35a5a90a52ebe18729dbf3e，CGO_ENABLED=1，CC 指向临时 clang 23.1.7，20:17:13–20:17:20 +08:00 同命令退出 0。未改系统配置。

### T01.01 单次问答 · pass

基线 `4d73be50375fd5dee35a5a90a52ebe18729dbf3e`，本项提交用 `git log --diff-filter=A --format=%H -- internal/runtime/model.go` 定位。改 cmd/hisuda/main.go、本说明，新增 internal/runtime 下 model.go、providers/openai.go 和 t01_01_test.go。沿用 T00.01 平台、工具链和 go.mod 摘要，无 schema 或迁移。

仅在获准的隔离开发环境设置进程变量 HISUDA_OPENAI_TEST_KEY，禁止把密钥放入命令行、配置或仓库。配置只接受以下固定三行，保存到仓库外的 dev.toml，示例中 `$cfg` 指向该路径。

```toml
[models]
config_version = "openai-astra-chat-low-v1"
key_ref = "env:HISUDA_OPENAI_TEST_KEY"
```

`'What is 9 times 8? Reply only with the number.' | go run ./cmd/hisuda chat --config $cfg` 读取一行 UTF-8（最多 1024 字节），只向 OpenAI Chat Completions 发送一次，模型 gpt-6.3-astra，low，最多 512 输出 token，拨号与 TLS 各 8 秒，总计 45 秒。无工具、重定向、自动重试或换模型。正文在 stdout，元数据与错误在 stderr。无用量时为 unknown。只限临时开发身份，未实现产品授权、持久 Effect、预算账本或对账。每次重跑都可能计费，先确认额度。

2026-12-15 +08:00。设置 `$env:HISUDA_LIVE='T01.01'` 才能运行本卡实测，结束后清除开关和测试密钥。未启用时的跳过不能验收。

| 时间 | 命令与断言 | 本地 request_id / 供应商 request_id | 结果 |
|---|---|---|---|
|20:21:26–32| `go test -v -count=1 -run '^TestT0101$' ./...` 实跑 TestT0101，17+25 得 42 | da37a5483c56167f3a960fe50c64c8a7 / req_612f5251d7d1481d9cab213c2de19825 | 0，5.744 秒，stop，20 入 4 出 |
|20:22:02–06| `.\hisuda.exe chat --config $cfg` 输入上述乘法题，得 72 | b882769c3d8104fda97af66c0ea4d15f / req_692371f23a8e4d8f8a6b8302a8195c57 | 0，stop，20 入 4 出 |

- 两次真实请求使用同一模型。按 [Astra 标准短文本单价](https://developers.openai.com/api/docs/models/gpt-6.3-astra) 每百万 token 输入 8 美元、输出 40 美元估算，每次 0.00032 美元，合计 0.00064 美元，未查账单。查阅官方 API 文档无模型外发。之前配置变更拦截及一次误写测试过滤器未匹配均不计验收。
- 20:18–20:22，`go build -mod=readonly ./cmd/hisuda`、`go vet ./...`、`go test -race -count=1 -run '^(TestT0001|TestDevBoundaries)$' ./...` 均退出 0。实测缺配置退出 2、拒绝非指定引用、无密钥、输入越界、预取消、期限已过、复制请求重复领取。401、429、拒答、空响应、连接超时未在供应商侧诱发。
- 回退先撤销后续依赖，再 `git revert <T01.01提交>` 并清除开发变量。外发不能撤回。下一项 T02.01 所需的一次真实问答已通过。

### T02.01 原生文本流 · pass

前置 T01.01 已实测，基线 `9807a634d8c1c5abc2a3ce77ca635ba4bddcaf98`。本项用 `git log --diff-filter=A --format=%H -- internal/runtime/t02_01_test.go` 定位。更新 cmd/hisuda/main.go、internal/runtime/model.go、internal/runtime/providers/openai.go 和本说明，增加 internal/runtime/t02_01_test.go 及同包解码测试 internal/runtime/providers/openai_test.go。沿用上项配置、平台和依赖摘要，无 schema 或迁移。

`hisuda chat --config PATH --stream` 请求原生 SSE 和尾帧用量。每个事件最多 64 KiB、总读取最多 1 MiB，按同一 completion ID 和唯一 choice 0 聚合，同步输出文本，拒绝工具片段。只在受信开发终端使用，不广播原始事件。正常完成要求 stop、[DONE] 和非空文本，length 为截断，无终结的 EOF 为中断，取消单列。缺少用量保留 unknown。保守判据为至少两次文本读取且跨度不少于 1 ms，否则报 stream_unverified，极短回答也可能触发。读取次数不能证明链路上完全无缓冲。

2026-12-15 +08:00，`$env:HISUDA_LIVE='T02.01'` 后执行 `go test -v -count=1 -run '^TestT0201$' ./...`。表中实测均退出 0、stop，返回用量已确认。测试逐一校验 1 至 60 和片段拼接，CLI 逐片输出 1 至 20。首末时间取各系统时钟，WSL 比 Windows 快约 1 分钟，延迟用本机单调时钟计算。

| 环境与时间 | 本地 request_id / 供应商 request_id | 非空片段 / 文本读取 | 首片 → 末片 | 输入 / 输出 token | 估算美元 |
|---|---|---|---|---|---|
| Windows TestT0201 20:25:17–23 | 3bd49d9959a1c6b76cc2c33757ca5cde / req_3b18cdc7c89348b58c9da39fc3384b96 | 119 / 60 | 20:25:22.1985862 → 20:25:23.1377053，首片 4.680 秒，总计 5.631 秒 | 27 / 122 | 0.005096 |
| Windows `.\hisuda.exe chat --config $cfg --stream` 20:26:29–35 | 3ea7123b51cc3447ea385b00d76e1a0c / req_a52a8b0d7667404ca8fca58d2e902c04 | 39 / 20 | 20:26:34.8486726 → 20:26:35.2055189 | 23 / 42 | 0.001864 |
| WSL TestT0201 约 20:32:28–33 | 5eef31952002ef95a75c33acef1985ae / req_c28357c034c7469eb6af901b1d864a0a | 119 / 59 | 20:32:31.419741830 → 20:32:32.660443517，首片 2.853 秒，总计 4.094 秒 | 27 / 122 | 0.005096 |

- 两端 `go mod verify`、`go build -mod=readonly -o <本机输出> ./cmd/hisuda`、`go vet ./...` 和 `go test -race -count=1 -run '^(TestT0001|TestDevBoundaries|TestStream.*)$' ./...` 均退出 0。预取消、实际关闭管道和 15 个解码边界用例通过。单次缓冲、拒绝、截断、异常索引、残缺事件、部分工具 JSON 等只验证了解码分支，未在真实代理或供应商侧诱发这些错误，也未实测在途撤销。未验公开发布、F03 全流程或生产账务。
- T01.01 回归使用安装后的 Windows 启动器，20:31:16–21，TestT0101 显式启用并通过，42，stop，4.482 秒，0399d5596e161910f03e5588df0ee4ef / req_9dbe1a6a669b4b8daf3a455b37a373eb，20 入 4 出，估算 0.00032 美元。
- 本批合计 6 次真实 OpenAI 请求，137 入、298 出。按上述标准价估算 0.013016 美元，未核账。T01.01 含环境复验共 0.00096 美元，T02.01 共 0.012056 美元。无其他业务外发。
- 回退用 `git revert <T02.01提交>`，重建两端二进制。下批从 V2-02 的 T03.01 开始，需重新核对实际前置。本批在此停止。

## 这台开发机的可复用环境

环境文件留在仓库外。Windows 当前用户目录 `%LOCALAPPDATA%\HiSuda\V2-01` 保存启动脚本、源码路径、单一配置、DPAPI 加密的 OpenAI 测试密钥、已核验的 LLVM-MinGW 和程序。按需注入子进程，退出恢复环境。原始授权文件由用户管理，未修改或纳入版本控制。仅此仓库设置 core.autocrlf=input，Windows 与 WSL 共用源码。

Ubuntu 24.04 WSL2 使用 `~/.local/bin/hisuda-dev` 和 `~/.local/share/hisuda/v2-01`，系统 GCC 13.3.0，Go 1.27.5 linux/amd64。通过 go.dev 下载清单核对分段下载的官方归档 SHA-256 为 `174b28eaedab04ef98bf14ee72d24122d14f66fcde618c76028b61d9f88fff91`，单连接下载超时未使用。无 Linux 明文密钥副本，无全局 PATH 修改或系统服务。

在 PowerShell 中可从任意目录运行。check 在 Windows 20:29:49–53 和 WSL（宿主机计时 20:30:50–20:31:04）各成功一次。check 会重建本地程序、校验依赖、运行 vet 和离线竞态测试，无模型请求。chat、stream、T01.01、T02.01 每次各有一次真实外发，仅在确认额度后单独运行。

```powershell
$dev = "$env:LOCALAPPDATA\HiSuda\V2-01\hisuda-dev.ps1"
& $dev check
& $dev check -WSL
# & $dev chat -Prompt '17 + 25 等于多少？'
# & $dev stream -Prompt '依次列出从 1 到 60 的整数'
# & $dev T01.01
# & $dev T02.01 -WSL
```

撤销环境时仅移除上述两个专用目录和 WSL 启动脚本，运行 `git config --local --unset core.autocrlf` 恢复继承。移除本地密钥副本不会撤销供应商密钥。

## V2-02 连续对话与工具往返

基线 `b0e669a392fad77f7c6510bf6371c7b6004fd309`，本地分支 `v2-02`。工作区与仓库均无 AGENTS.md。保留原未跟踪的 hisuda_v2/，对照外层新版 8,811 行原稿（SHA-256 `3d9ff6d88b3c4bb346f2ec6171cb6477bcc4e2241dde5a7d85c40ad5bcf4cfcb`）及新版索引核对，三卡与依赖一致。上一批 README 和源码已核查。定位本批各提交用 `git log --format="%H %s" --grep="^T0[34]\."`。

以下时间均为 2026-12-15 UTC+8，Windows amd64，Go 1.27.5，沿用 V2-01 的 go.mod 摘要、LLVM-MinGW、配置 openai-astra-chat-low-v1、测试身份与 gpt-6.3-astra low。无新模块、数据库、迁移、服务或 CI。外发仅限合成问题。用量来自供应商，金额沿用 V2-01 价卡按每百万输入 8、输出 40 美元估算，账单实扣未知。每个实测命令只对该子进程设置对应的 HISUDA_LIVE 和受限测试密钥。未开启时跳过的测试不计通过。

### T03.01 内存连续对话 · pass

- 已核验 T01.01 的真实问答。新增 internal/runtime/{agent,main,t03_01_test}.go、internal/runtime/providers/t03_01_test.go，改 internal/runtime/model.go、唯一入口 cmd/hisuda/main.go 的最小接线和 README。普通与流式调用共用 RunAgent。CLI 默认一行，`hisuda chat --config PATH --session` 逐行问答至 EOF，可加 `--stream`。本地限制为每行 1024 字节、每会话 8 个输入、请求消息编码 16 KiB。失败保留已接纳输入，不伪造回答、不自动重试。CLI 出错退出，进程结束不保存会话。
- 20:40:27–33，HISUDA_LIVE=T03.01，`go test -v -count=1 -run '^TestT0301$' ./...` 退出 0。首轮随机标签只回答 ACK，追问未重复标签，真实流准确复述三次。共 2 次，均 stop，246 入 34 出，估算 0.003328 美元。请求与供应商 ID 如下。

| 本地 request_id | 供应商 request_id | 输入 / 输出 | 观测 |
|---|---|---:|---|
| fda7c19adf1fcb43834808d19f228dc3 | req_f5acb42b898744239267b9960ec1bd27 | 108 / 4 | 2.442 秒 |
| cd5f25fb50f923556986b68e30961f55 | req_c69586b91bb94114b841f69aac4cf4ec | 138 / 30 | 2.352 秒，首片 20:40:32.558，27 片、13 次读取 |

- 同命令的适配器内存断言检查最终 JSON 类型。静态段 306 字节，SHA-256 `d624ab98d96faf86559d08c593924870b713154bb7de53ca180aef1f163c3f3c`，变更末条和时间时共用 410 字节，尾块标记偏移 340 / 415。快照、召回和时间只在当轮末尾出现。此时适配器尚未采集缓存子项，命中、节省率未知。
- 审查修复了输入管道异常关闭时可能发送残行的问题。20:40:51–20:41:04，`go build -mod=readonly -o <临时输出> ./cmd/hisuda`、帮助、`go vet ./...`、`go test -race -count=1 -run '^(TestT0001|TestDevBoundaries|TestStream.*|TestAgentBoundaries|TestContextWire)$' ./...` 均退出 0。复验断管、超限、历史隔离、模型失败和多行入口。首次构建提示默认模块缓存不可写，改用工作区临时缓存离线重建成功。
- 未验 F02 产品流程、持久恢复和正式计费。回退按依赖逆序 `git revert <本项提交>` 并重建，已发生的外发无法撤销。T04.01 的唯一前置已满足。

### T04.01 注册原生纯计算工具 · pass

- 前置 T03.01 已通过，基线 `4cf6810d71587420c6e37a0acd81595df8c6953c`。新增 internal/runtime/{tools,t04_01_test}.go，改 internal/runtime/{agent,model}.go 与 README。Agent 注册唯一工具 `multiply_integers` v1，输入与结果 schema 以 LF 连接的 SHA-256 为 `c23e3036fe1e48f7f4da14950bca21f595fc7cf42e4e1ca3cb8abad88c9fda58`。执行许可固定目录版本、调用身份和规范参数摘要。
- 完整参数示例 `{"a":-7,"b":6}`，结果为 Completed，product 为 -42。两个十进制整数均在 ±1,000,000 以内，最大乘积绝对值 10¹²，参数最多 256 字节，工具上限 100 ms 且受上级期限约束。严格拒绝额外键、重复键、非整数和非规范数字类型。只在进程内计算，无 Shell、网络、外部计费或重试。
- 20:43:18–23 和 20:43:37–38，`go test -v -count=1 -run '^TestT0401$' ./...` 退出 0，native/schema/permit/result 均实际运行。6 次真实计算，29 个拒绝或停止用例均未进入处理函数。另注入越界结果验证拒收。审查后锁定摘要，避免同版本 schema 漂移。`go vet ./...` 及 `go test -race -count=1 -run '^(TestT0401|TestAgentBoundaries|TestContextWire)$' ./...` 退出 0。
- 外发 0、费用 0，无供应商关联 ID。尚未验证模型选择工具和 F04 产品授权、恢复。撤销后续依赖后 `git revert <本项提交>`。T04.02 另需核对 T02.01 真实流。

### T04.02 模型调用、执行和续答 · pass

已核验 T02.01 的真实原生流证据与 T04.01 的计算结果，基线 `309d6618e0d5c8cfa6c782ca8e6b93d5e3b200b1`。修改 internal/runtime/{agent,tools}.go、internal/runtime/providers/{openai,t03_01_test}.go 和 README，增加 internal/runtime/t04_02_test.go 与 internal/runtime/providers/t04_02_test.go。普通问答继续使用 Chat Completions。按 [OpenAI 工具调用说明](https://developers.openai.com/api/docs/guides/function-calling) 和 §6.5，工具模式在同一供应商文件内用独立的 Responses 编解码，复用原有 ModelInterface、单次请求许可、传输和唯一 RunAgent。

**本机复现**　沿用上批仓库外的 dev.toml 和受限进程密钥。旧启动脚本的验收选项和二进制未更新，以下从仓库根直接运行。仅限本机测试身份，调用会计费。

```powershell
# 在已安全注入 HISUDA_OPENAI_TEST_KEY 的专用进程内
$cfg = Join-Path $env:LOCALAPPDATA 'HiSuda\V2-01\dev.toml'
$env:HISUDA_DEV_TOOLS = 'multiply_integers'
try {
    @('Use multiply_integers exactly once for 37409 times 2153 with no preamble. Reply with just the integer, no separators.', 'Repeat your last answer exactly. Do not use any tool this time.') |
        go run -mod=readonly ./cmd/hisuda chat --config $cfg --session
} finally {
    $env:HISUDA_DEV_TOOLS = $null
}
```

- 显式启用工具时配置版本追加 `+responses-multiply-v1`。每轮最多 1 个纯工具、2 次模型请求，共用 45 秒或更短的上级期限，每次输出上限 512 token。原生 SSE 在适配器内解码，CLI 加 `--stream` 可逐片读回答。严禁并行工具，首请求由模型选择，续答禁用新调用。无换模型或重试。工具模式请求体最多 32 KiB，参数流最多 4096 字节，完整参数仍须过 256 字节的执行边界。
- 请求、item、索引、参数增量、参数终结、item 终结和 response.completed 要一致。当前只接收可选的一项受限 reasoning 与单一调用或单条回答，其他组合报错。已接纳的调用按 session/request/call 配对一个结果。截断、错配或不完整的调用不进入历史。明确拒绝、已知失败和执行前取消都保留真实结果。store=false，显式重建请求。加密续接内容仅在紧接的续答请求使用。历史、日志和 CLI 不保留该内容。
- 审查后增加了终态夹带错误、模型不匹配和旧续接数据检查。两种协议都用实际发送前的编码函数测试前缀。工具路径共享 788 字节，SHA-256 `446f389c56cca6f13e96ec9a28bc39d595443ca67cad1bd7cf32981fd5855ee6`，尾块标记在 797。固定历史后单独改变时区、任务版本或召回，尾块之前保持逐字节相同。22 个参数流用例、7 个文本流用例、9 个循环分支及跨轮回放均通过。异常事件和取消为本地合同测试。未在供应商侧强制截断或撤权。

**真实调用**　下列每行均有 confirmed 用量。T04.02 设置 HISUDA_LIVE=T04.02 后运行 `go test -v -count=1 -run '^TestT0402$' ./...`，测试内单独启用工具。T03.01 回归使用上节的原命令。CLI 行使用上述示例。各组按表中顺序执行。

| 组别 | 本地 request_id | 供应商 request_id | 输入 / 输出 | 结果 |
|---|---|---|---:|---|
| A | d3c68af9644a4c1f6a412b56eea5d890 | req_7b2133a649884b9383ffe8e775aa0bc9 | 293 / 26 | tool_calls |
| A | 738ee544f7bdafbf53195c62bd8f6e76 | req_a953372111c94082960d2f6051145110 | 351 / 11 | stop |
| B | 49f44983d44647ee17600dee1f48947c | req_55378d5f09ad4b8c87e15235ffe1d65e | 112 / 4 | stop |
| B | 8276adf2a82f1df21be82f3cee1f521a | req_3ad3e12ed9dd4c32828f87ee6d5f9925 | 142 / 38 | stop |
| C | 9d3f43960ed0a0eece1aeeaf2c76aee2 | req_f2f881b37b954ea6870d59593dd5ef8b | 293 / 26 | tool_calls |
| C | b844360b5c0bd687c4e0f35c9923e422 | req_94dd3e536f7e42799ff443ba43f5007b | 351 / 11 | stream_unverified |
| D | c9e02e4d83298f9207b17d1ed4dfd866 | req_ac78aeb74eb948248208f7c0c9e69281 | 307 / 26 | tool_calls |
| D | b2afe258f0b8533eaa4214a519718c48 | req_743a6d6909b342d2bcfff51a998e537e | 365 / 66 | stop |
| E | f687dc31f9041a04eb2e511b0e625d17 | req_f2100358c812458288424093b75be472 | 266 / 26 | tool_calls |
| E | 01573ce325ce027d3a468d710468bc24 | req_108e2d7622a04bf2890cb07e5765aa0d | 322 / 7 | stop |
| E | 62b8bec91972eefc74c2dc025cd1d033 | req_e784e4a2c10443569634386c4a61fff5 | 350 / 7 | stop |

- A · 20:47:39–47，T04.02 首验 pass，退出 0，6.815 秒。`call_084d3a05b2f04f8286718495429d4a9a`，11 片参数，一对调用/结果。续答 7 片、2 次读取，状态、执行标志和乘积正确。
- B · 20:50:56–20:51:05，T03.01 回归 pass，退出 0。新随机标签跨轮复述正确，追问 35 片、18 次读取。Chat 最终编码静态摘要与首验一致。
- C · 20:51:04–10，T04.02 短答复验 fail，退出 1。`call_37d0ca18a3bc4f1889eb61c39152caf3`，11 片参数，续答 7 片只到达一次。拒绝把缓冲输出记成已验证的流，费用照计。运行时未降低两次读取和 1 ms 跨度判据。
- D · 20:51:34–40，T04.02 最终 pass，退出 0，4.311 秒。改用更长的可核对回答，`call_1aa3b6be49b14ffb96d2ef92fc5c8df2`，11 片参数，唯一配对，真实计算 78293 × 61037 = 4778769841。续答 20:51:38.867–39.408，62 片、7 次读取，逐项验证 Completed、true 和 12 个乘积。未使用预制调用。
- E · 20:51:51–58，CLI pass，退出 0。首问一次工具和一次续答，追问一次直接回答，两行均为 80541577。非流式显示下 CLI 没有记录 call_id 或缓存子项。
- 本批两次 T03.01 共 4 请求，500 入 76 出，估算 0.007040 美元。T04.02 含 CLI 和失败复验共 9 请求，2898 入 206 出，估算 0.031424 美元。共 **13 次 OpenAI 请求，3398 入、282 出，估算 0.038464 美元**。按 [Astra 标准短文本价格](https://developers.openai.com/api/docs/models/gpt-6.3-astra) 估算未复用基线。A–D 回执的 cached_tokens 均为 0，其他请求缓存明细及实际账单未核，实际节省率未知。另查询 OpenAI 公开协议和价卡，无其他业务外发。

### V2-02 回归与交接

- Windows 20:50:38–47、20:52:47–52，Ubuntu 24.04 WSL2 linux/amd64 Go 1.27.5 20:50:21–26、20:52:58–20:53:02（宿主机时钟）。GOTOOLCHAIN=local、GOPROXY=off、CGO_ENABLED=1。两端 `go mod verify`、`go build -mod=readonly -o <临时输出> ./cmd/hisuda`、`go run ./cmd/hisuda --help`、`go vet ./...`、`go test -count=1 ./...`、`go test -race -count=1 ./...` 退出 0。Windows 另跑 `go test -race -count=3 -shuffle=on -run '^(TestTool.*|TestResponses.*|TestT0401|TestContextWire|TestAgentBoundaries|TestT0001|TestDevBoundaries|TestStream.*)$' ./...` 通过。T04.01 按卡再次运行通过。离线命令不含真实模型验收，真实调用单列于上。最初编写 T04.02 测试时有一次未使用 import 编译失败，补齐测试后通过。
- 开发中外层原稿于 20:49:50 更新为 8,798 行，SHA-256 `0388121339d46d7339f55f85e9c1dfb38f7fb649806bb5eb1a5346760e8e8241`。已复核当前原稿 §25.1、§25.3、三卡、依赖行和 §27.3，要求不变。两份索引记录的摘要均早于此版。未修改蓝图、开发机脚本或既有密钥。
- 仅本地开发域。未验 T05 在途取消、插话与追加、T06 持久化、产品身份与账务、F02/F04 整体和 §27.9.1 跨批联合验收。WSL 本批只跑离线验证。短答在单次读取下仍可能被判为流未验证。
- 本地回退依次 `git revert <T04.02提交>`、`git revert 309d661`、`git revert 4cf6810`，清除开发开关并重新构建。未推送、部署或创建 CI。下一批 **V2-03** 从已具备 T04.02 前置的 T05.01 开始，依次 T05.02、T05.03。

## V2-03 取消、插话与追加

基线 `61199632d097b29ec56d5d40ef5873992fc37eae`（`main` 已快进至此，`v2-03` 另含根目录交接文档提交 `0b27b41`）。对照外层最新 8,798 行原稿（SHA-256 `0388121339d46d7339f55f85e9c1dfb38f7fb649806bb5eb1a5346760e8e8241`）核对 `T05.01–T05.03` 任务卡、依赖与 §6.3、§6.9、§6.10、§23.4–23.5。沿用本机 Windows amd64、Go 1.27.5、既有 `go.mod` 摘要、LLVM-MinGW、配置 `openai-astra-chat-low-v1` 及受限测试密钥；无新依赖、无数据库、无部署或 CI。定位本批各提交用 `git log --format="%H %s" --grep="^T05\."`。

### T05.01 取消正在进行的请求和工具 · pass

- 已核验前置 `T04.02〔all〕`。修改 `internal/runtime/{model,tools,agent}.go` 与本说明，新增 `internal/runtime/{t05_01_test,t05_01_tool_test}.go`。进程内新增 `CancellationScope`、`TerminationReason`（`user_canceled` / `timeout` / `revoked`）与 `TerminationError`（同时保留 `context.Canceled` / `context.DeadlineExceeded` 及底层供应商错误），统一贯穿 `RunAgent`、provider 请求、流式接收器与工具派发。
- 每次模型请求和工具派发前检查取消范围；在途工具超时或收到取消后若超出宽限仍无法证实外部已停，诚实返回 `ToolOutcome{Status:"Unknown", Executed:true}` 而非伪造成功或静默吞错；取消后立即停止转发后续增量且不再发下一模型请求。
- 2026-12-15 21:10:59–21:11:04 +08:00，`HISUDA_LIVE=T05.01`，`go test -v -count=1 -run '^TestT0501$' ./...` 退出 0，离线子测试与两项真实 OpenAI 用例均通过：
  - `live_user_cancel`：本地 `f43a7f8dc8d746a667af4bc6f5fcf7b4` / 供应商 `req_6da41cb9581a4e92a98ef84425037125`（`chatcmpl-EvMbuhUAreoCKIViS8VhkjcIxppaE`，`gpt-6.3-astra`），收到 2 片真实增量后由用户取消，耗时 4.064 秒，终态 `state=canceled termination=user_canceled usage=unknown`，取消后 0 新增增量、0 后续请求，历史仅留已接纳用户输入。
  - `live_timeout`：本地 `10c10464c1962baf3ad0f9f288a47328`（900 ms 期限，未到供应商首响即超时，无供应商 ID），耗时 0.901 秒，终态 `state=canceled termination=timeout usage=unknown`，与 `user_canceled` 可明确区分，0 后续请求。
- 以上 2 次实测均在流结束前中止，供应商未回传终帧用量，用量保留 `unknown`、实扣费用未核账（账单以供应商实际计费为准）。同期 `go vet ./...`、`go test -race -v -count=1 ./...` 退出 0。未验证跨进程取消、真实外部写工具核查及 F06 完整产品控制路径。回退用 `git revert <T05.01提交>`；下一项 `T05.02` 前置已满足。

### T05.02 在安全点处理插话 · pass

- 已核验前置 `T05.01〔all〕`（`2ef6585`）。仅修改 `internal/runtime/agent.go` 与本说明，新增 `internal/runtime/{t05_02_test,t05_02_internal_test}.go`。进程内实现 `SteeringQueue`、`QueuedInput`、`InputWatermarks`（分离已接收/已投影/已处理水位，不以高序号跳过未处理空洞）及 `TerminationSteered`。
- 规则落实 §6.9.1 / §6.9.2：同会话有效非重复插话可立即中止纯文本流并重答，已输出半截在历史与回执中显式标记 `Interrupted=true` / `state=interrupted`（空稿不留气泡，不进入下一轮已完成回复）；同键重复投递幂等去重且不打断当前流，同键异内容报 `input_id_conflict`。普通插话绝不强杀在途工具，工具完成后于安全边界采纳新输入并清除旧 continuation；尚未派发的工具调用在派发前边界记为 `KnownFailure(skipped, Executed:false)` 并合法配对后再由模型重评估；正常终态先完成时不回滚，新插话按序采纳一次；显式撤权（`Revoke()`）绕过安全点立即中止在途工具。
- 2026-12-15 21:16:03–21:16:09 +08:00，`HISUDA_LIVE=T05.02`，`go test -v -count=1 -run '^TestT0502$' ./...` 退出 0，6 项离线合同子测试与真实 OpenAI `live_plain_text_steer` 全部通过（耗时 6.06 秒）：
  - 请求 1（中止旧流）：本地 `918e29d06c131f8df7205b598dd4097f` / 供应商 `req_959aef2bf90c4ce58128b1879b923543`（`chatcmpl-EvMgo2NGzF53GJFhw21plpBufG6Wy`），收到 2 片增量后由插话立即中断，`state=interrupted termination=steered usage=unknown`，插话后 0 泄漏增量。
  - 请求 2（采纳插话重答）：本地 `2107b1989c699452c42b545d179ff21f` / 供应商 `req_bb6d4c0e08b6429e86268b596b8fe6eb`（`chatcmpl-EvMgr1Jukx6gU6HF4K076kH0JpC18`），`state=completed finish=stop`，45 片、19 次读取，准确输出 15 次 `PINEAPPLE`，用量 `130 入 / 48 出`（`cached_tokens=0`），按 Astra 短文本单价估算约 0.002960 美元（请求 1 中止用量 `unknown`，实际以供应商账单为准）。历史含原问、中断半截、插话与最终答复，水位 `received=2/projected=2/processed=2/pending=0`。
- 审查修复了无效输入时提前 drain 队列及未输出首片时碎片计数偏差两处边界。`go vet ./...` 与 `go test -race -count=1 ./...` 退出 0。未验证后台子代理保护（T11）、PG 交接/重启（T06–T07）及公开分帧发布联测（T09.02–03）。回退用 `git revert <T05.02提交>`；下一项 `T05.03` 前置已满足。

### T05.03 自然停点追加与最小 Agent 验收 · pass

- 已核验前置 `T05.02〔all〕`（`8fdefb6`）。修改 `internal/runtime/{agent,main}.go`（及跨平台复验发现同期限双计时器竞态后最小修复 `internal/runtime/model.go`）、`AGENTS.md` 与本说明，新增 `internal/runtime/t05_03_test.go`。
- 进程内实现 `FollowUpQueue`（与 `SteeringQueue` 共用单会话输入序号与去重/冲突账本），`RunAgent` 拆清内层工具/插话循环与自然停点外层 follow-up 续行：追加消息绝不打断纯文本流或跳过未派发工具；仅在自然完成且无待处理插话时按 FIFO 逐条取出并沿同一 `AgentState`/`RunID` 续行；显式取消、超时或撤权立即退出，绝不自动重启旧请求或取出队列中的 follow-up；总请求上限（8）或共享期限到达时将未执行的 follow-up 放回队首而不静默丢弃。`ChatWithContext` 支持带取消上下文的会话循环、多回答输出与 `termination=` 观测字段，取消后不继续读取后续行。
- **最新拆分蓝图回查（21:20 更新，SHA-256 `5f637f3bb4bf09de7b3c06d84b046378c7e38c4c13c65a0bfa8ad80b25fe5691`，8,864 行）**：对照 `hisuda_v2/00_START_HERE.md` V2-03 续开发说明、`02_Tasks_T00-T08.md`、`§10.3.1` 与 `§27.9.3` 逐项复核 `V2-01`（T00.01–T02.01）与 `V2-02`（T03.01–T04.02）：静态前缀与动态尾块分离（306 / 788 字节稳定摘要）、同配置下 `multiply_integers` 工具 schema 与参数顺序确定性编码、`tool_choice="auto"` 支持直接回答且不强制调用工具，均无实际代码缺口，未作多余改动。
- 2026-12-15 21:27:05–21:27:13 +08:00，`HISUDA_LIVE=T05.03`，`go test -v -count=1 -run '^TestT0503$' ./...` 退出 0，6 组离线合同测试与真实 OpenAI `live_followup_after_tool_stream` 全部通过（共 3 请求，7.27 秒，全部 `completed` 且 `confirmed`）：

| 请求 | 本地 request_id | 供应商 request_id | 输入 / 输出 | 观测 |
|---|---|---|---:|---|
| 1（工具调用） | 1842cf7bef482314f5923e54792e6f39 | req_4f5daecc890741dfbbcb4b7dca70b1ee | 282 / 25 | `tool_calls`，`call_8c9ff627154f433a94ab5110f97d01dc`，原生实算 `12345 × 678 = 8369910` |
| 2（流式续答） | 1cdaed622d709d1fc15e43af982cad98 | req_45030208479e44c6a4909edde4854577 | 338 / 43 | `stop`，首片期间入队 `live-fu-1` 未打断，39 片 / 7 次读取，10 次 `8369910` |
| 3（自然停点追加） | 942faa2d7c2458f36cbfa84b6b7afc76 | req_e198b2a905744e7694349e12ecc10790 | 412 / 28 | `stop`，同工具前缀下零强制调用直接流答，24 片 / 5 次读取，12 次 `PARIS` |

- `T05.03` 3 请求合计 `1032 入 / 96 出`（`cached_tokens=0`），按 Astra 短文本标准价估算约 0.012096 美元。历史 6 条（零 `Interrupted`），水位 `received=2/projected=2/processed=2/pending=0`。

### V2-03 回归、跨平台修复与交接

- **WSL2 跨平台实测捕获并修复的竞态问题**：首次在 Ubuntu 24.04 WSL2（高精度 Linux 计时器）运行全套测试时，`TestT0501/in_flight_timeout` 与 `TestT0503/request_limit_and_shared_deadline_bound_followups` 暴露出 `reqScope := scope.Child(deadline)` 与外层 `scope` 持有相同到期时间戳的两个独立 timer 竞态触发。最小修复：`NewCancellationScope` 仅在目标期限严格早于父期限时安装新 timer，且 `RunAgent` 令 `reqScope` 直接继承 `scope` 的单一期限 timer（`scope.Child(time.Time{})`）并统一包装 `TerminationError`。
- **修复后真实回归**：2026-12-15 21:29:47–21:29:52 +08:00，`HISUDA_LIVE=T05.01` 复跑 `TestT0501` 通过（4.48 秒）：`live_user_cancel` 本地 `11d2571db7a3803842795144ea087a37` / 供应商 `req_153c69ee49614429aab7cfabce0210e7`（`chatcmpl-EvMu6E0FfzKV3Yl03R03DnZlBDr9g`，2 片中止，3.532 秒，`usage=unknown`）；`live_timeout` 本地 `454242195e67e713fba5f34ca3b58929`（900.2 ms，`termination=timeout`，`usage=unknown`）。
- **双端离线全量回归**：Windows amd64 Go 1.27.5（21:28:58–21:29:03，LLVM-MinGW clang `CGO_ENABLED=1`）与 Ubuntu 24.04 WSL2 linux/amd64 Go 1.27.5（21:29:31–21:29:35，GCC 13.3.0 `CGO_ENABLED=1`），均在 `GOTOOLCHAIN=local`、`GOPROXY=off` 下执行 `go version`、`go mod verify`、`go build -mod=readonly -o <临时输出> ./cmd/hisuda`、`--help`、`--version`、`go vet ./...`、`go test -count=1 ./...` 及 `go test -race -count=3 -shuffle=on ./...`，全部退出 0。
- **本批外部调用与费用汇总**：共 **9 次真实 OpenAI 请求**（T05.01 初验 2 次 + T05.02 2 次 + T05.03 3 次 + T05.01 修后复验 2 次）。其中 4 次完成请求回传 `confirmed` 用量合计 **1,162 入 / 144 出**，按 Astra 短文本单价（输入 8 美元/百万、输出 40 美元/百万）估算 **0.015056 美元**（`cached_tokens=0`）；其余 5 次在流完成前中止或超时，用量均为 `unknown`，实际扣费以供应商账单为准。无其他外部调用。
- **未验证范围**：尚未接入 PostgreSQL 持久化（T06）、持久 Run/Event/Effect/租约与重启恢复（T07）、产品授权/预算/公开消息发布（T08–T09）、后台子代理保护（T11）及多端联测（§27.9.1/§27.9.3 其余项）；WSL2 本批仅运行离线构建与竞态测试。
- **回退与下一步**：本地按依赖逆序 `git revert <T05.03提交>`、`git revert 8fdefb6`、`git revert 2ef6585`（并视需要撤销 `0b27b41`）。最小 Go Agent 闭环（T00–T05）已全部实测通过，未推送、未部署、未创建 CI。下一批 **V2-04** 从 `T06.01` 开始，依次 `T06.01 → T06.02 → T06.03`（按最新索引在 `T06.02` 核对 Session 与房间字段）。

## V2-03 最新分册复核与并发回归

2026-12-15，时间均为 UTC+8。复核基线为 `v2-03` 的 `629a7085a7fc4f659ed83bb6097fb791b49c9372`。开始时已跟踪文件无改动，保留未跟踪的 `hisuda_v2/`。内外两份索引一致，原稿 SHA-256 与分册声明的 `5f637f3bb4bf09de7b3c06d84b046378c7e38c4c13c65a0bfa8ad80b25fe5691` 相符。按 00 的续开发指引、01 的 §25.1、§25.3–4、02 的九张卡及 §6.3、§6.9、§10.3.1、§27.9.1、§27.9.3 核对。

- 范围限定为本报告 `README.md`、`internal/runtime/agent.go` 和同目录 `t05_01_test.go`、`t05_02_test.go`、`t05_03_test.go`。只修复流终态与撤权、插话冲突及并发输入排序，按卡补回归。停在 V2-03，不接数据库、服务、产品发布或子代理。
- V2-01 与 V2-02 只读复核。前六卡的 CLI、受限请求、原生流、连续历史、工具与续答均有提交及上文验收记录。适配器实发前的编码测试复现 Chat 静态 306 字节、共享 410 字节，Responses 共享 788 字节，摘要与上文一致。动态时间、快照与召回只在本轮尾部。工具定义和参数顺序稳定，首请求 `auto`，工具结果续答 `none`。真实直接回答与工具往返分别见上文 V2-02 E 组及 V2-03 三请求记录。未改这两批。
- Windows amd64，Go 1.27.5、LLVM-MinGW clang 23.1.7，`GOTOOLCHAIN=local`、`GOPROXY=off`、`CGO_ENABLED=1`，沿用上文 go.mod 摘要与模型配置版本，无数据库版本。21:33:59–21:34:18，`go mod verify`、`go build -mod=readonly -o <临时输出> ./cmd/hisuda`、帮助、版本、`go vet ./...`、`go test -v -count=1 ./...`、`go test -race -count=3 -shuffle=on ./...` 均退出 0。七个需要实调的测试入口报告跳过。用 `go test -overlay` 在原提交上临时加入下列反例，分别复现失败。修复后按卡运行定向测试并复跑全套离线回归。本次不启用付费模型，原始实调与本次离线证据分列。

### T05.01 流终态与撤权

21:35:27 首败。已组装完整调用的流在返回时收到撤权，原实现把终态改成 canceled，随后协议检查返回 `invalid_response`，历史仅有输入。临时用例 `stream_seal_cannot_mask_revocation` 退出 1。改 `internal/runtime/agent.go` 保留适配器的终态，由已有循环在交付与派发时核对取消。补 `internal/runtime/t05_01_test.go`。撤权返回 `revoked`，调用与未执行结果配对一次，不再发下一请求。

21:37:27–43，`go test -v -count=1 -run '^(TestT0501|TestCancelContracts|TestToolCancelUnknown|TestT0501ToolInFlightCancelAndUnknown|TestToolLoop)$' ./...` 和 `go test -race -count=3 -run '^(TestCancelContracts|TestT0501ToolInFlightCancelAndUnknown|TestToolCancelUnknown|TestToolLoop)$' ./internal/runtime` 均退出 0。离线 pass，包括未确认停止为 Unknown、超时、取消和撤权。TestT0501 的实调部分 not_run。

### T05.02 插话与受理顺序

基线 `24aec07`。21:35:27 复现流已完成时插话使历史只剩一条、报 `invalid_response`，与 T05.01 同因。21:36:11–21，六条插话并发进入时还复现直接输入先受理却晚写入历史，首条序号为 2。两次临时用例均退出 1。前者由 T05.01 的终态修复覆盖。后者在 `internal/runtime/agent.go` 复用原有输入队列，使主输入和插话按受理顺序一起取出，删除重复的直接受理分支。在同目录 `t05_02_test.go` 断言正常答复保留、插话只处理一次、输入序号连续且无遗漏。

21:38:35–51，`go test -v -count=1 -run '^(TestT0502|TestT0502InFlightToolProtectedAndRevokeImmediate|TestSteeringContracts|TestAgentBoundaries|TestCancelContracts)$' ./...` 与 `go test -race -count=300 -failfast -run '^TestSteeringContracts$/^(stream_seal|direct_and_concurrent)' ./internal/runtime` 均退出 0。离线 pass，包括半截与空稿、重复投递、工具在途保护和撤权。TestT0502 的实调部分 not_run。

### T05.03 并发追加与最终回归

基线 `3bc85f6`。21:35:27–41，七条并发追加在受理和入队之间交错，原实现的第六个追加位置取到了序号 7。临时用例 `concurrent_followups_keep_acceptance_order` 退出 1。在 `internal/runtime/agent.go` 将追加队列原有互斥范围前移至分配序号之前，保证按受理顺序入队。新增同目录 `t05_03_test.go` 回归，检查同一会话按顺序取完七条追加及对应回复，队列最终为空。模型调用和工具执行均不持有该锁。

21:39:41–57，`go test -v -count=1 -run '^(TestT0503|TestFollowUpContracts|TestSteeringContracts)$' ./...` 与 `go test -race -count=200 -failfast -run '^TestFollowUpContracts$/^concurrent_followups' ./internal/runtime` 均退出 0。离线 pass，包括自然停点、插话优先、取消不续发、共享期限、请求上限与跨队列去重。TestT0503 的实调部分 not_run。

| 环境与时间（宿主机） | 复核命令与结果 |
|---|---|
| Windows 21:39:57–21:40:04 | `go mod verify`、`go build -mod=readonly -o <临时输出> ./cmd/hisuda`、帮助与版本、`go run ./cmd/hisuda --help`、`go vet ./...`、`go test -json -count=1 ./...`、`go test -race -count=3 -shuffle=on ./...` 全部退出 0。JSON 中 146 条测试及子测试 pass，7 条 skip，0 条 fail。改动的 Go 文件 `gofmt -l` 无输出 |
| Ubuntu 24.04 WSL2 linux/amd64，Go 1.27.5，GCC 13.3.0，21:40:49–55 | 同上，普通测试用 `go test -count=1 ./...`，另跑 `go test -race -count=200 -failfast -run '^(TestFollowUpContracts|TestSteeringContracts)$/^(concurrent_followups|stream_seal|direct_and_concurrent)' ./internal/runtime`，均退出 0。沙箱首查 WSL 访问被拒，获准使用本机环境后 21:40:19 首次构建命令因路径变量被外层提前展开而退出 127。已按路径、构建版本、摘要确认并移除本次误生成的未跟踪 Linux 二进制，改用 `wsl.exe -d Ubuntu-24.04 --exec /bin/sh -ec` 在临时目录输出 |
| Windows 21:41:12–23 | 按顺序对 0001、0101、0201、0301、0401、0402、0501、0502、0503 分别执行 `go test -v -count=1 -run '^TestT编号$' ./...`，再跑 `go test -count=1 ./...`，全部退出 0。T00.01、T04.01 通过，另七项 runtime 入口因未启用实调报告 skip。T03.01 的 providers 编码检查与 T05 三项离线子测试实际通过 |

本次核对九张卡均有原始交付，本批补四个并发反例。修后 `agent.go` Git 对象为 `433c10fef43de8539d64eb1f059430562b7a9b11`。本次模型与其他业务外发 0 次，费用 0，无新供应商关联 ID。新用例验证本地状态机，本次未重新验证外部模型、真实供应商侧竞态或跨批集成。既有实调证据见上文各卡，未改原验收记录。

回退本次修复时先用 `git log --oneline 629a708..HEAD` 核对三个本地提交，再按 T05.03、T05.02、T05.01 逆序逐个 `git revert` 并重建。未推送、部署或创建 CI。停在 V2-03。后续 V2-04 按原顺序从 T06.01 开始，T06.02 需同时满足 T05.03 与 T06.01。

## V2-04 数据库与持久历史

开工冻结于 e989b61，codex/v2-04。沿用上批 8864 行蓝图和摘要。按 01 §25.1、25.3–4、02 三卡、06 §6.3–6、08 §10.1–3、13 §21、16 §26–27 执行。共用 README.md 和 AGENTS.md，其余白名单如下。

- T06.01 仅 go.mod、go.sum、cmd/hisuda/main.go、internal/runtime/{model,store,t01_01_test,t06_01_test}.go、migrations/{migrate.go,00001_baseline.sql,README.md}、deploy/{dev.toml,bootstrap.sql}、tests/sql/t06_01.sql、tests/pg.sh。单一配置需替换原三行解析。以 6013ac0 隔离还原作参考，验证空库、重复、竞锁、漂移与真实低权登录。
- T06.02 仅 migrations/{00002_session_history.sql,migrate.go}、cmd/hisuda/main.go、internal/runtime/{main,store,agent,t06_02_test}.go。验证跨进程持久化、房间、幂等、授权、工具与真实两轮。
- T06.03 仅 internal/runtime/{store,agent,context,t06_03_test}.go，验证受理后杀进程、空洞与工具配对，回归后停止。不接 T07。实调总上限两次，不重试。

### T06.01 基线与迁移 · pass

2026-12-15 21:56–22:03 +08:00。T00.01 预检退出 0。按用户明确范围无备份删除 WSL b16 的 38 个、r3base 的 59 个关闭的旧测试集群及同级 485 个旧库专用凭据。删除前检查路径、属主、链接、挂载、PG18 状态与唯一集群 ID，事后复查全部目标消失。此操作不可回退。旧工程未改。原结构参考与逐类差异见 [迁移记录](migrations/README.md)。

Windows 与 Ubuntu 24.04 WSL，Go 1.27.5，PG 18.7。go.sum SHA-256 97a48d3248397765c70c6650855df6c204aea1c8cc35cec4df0a9163ce3304a0。pgx 5.13.0、Goose 3.30.2、go-toml 2.4.3 均 MIT，分别提供连接池与事务、迁移、严格 TOML。仅下载依赖及元数据，首次 WSL 缓存缺两份 info，在 Windows 补齐 go mod download 再以本地 file 代理同步。首次采集基线目录指纹时空占位摘要触发 schema_drift，固定实测摘要后另建空库通过。无业务外发及费用。

两端 go mod verify、go build -mod=readonly -o 临时文件 ./cmd/hisuda、go vet ./...、go test -count=1 ./...、go test -race -count=1 ./... 退出 0，离线不计模型和库验收。WSL bash tests/pg.sh 与 bash tests/pg.sh rollback 退出 0。实际 go run ./cmd/hisuda migrate --config deploy/dev.toml 重跑 0 变化，争锁 1/0，错误目标、未知非空库、漂移和版本 999 拒绝。缺 CREATE 返回 42501 且无 app 或正版本。两低权登录各执行 psql -X -v ON_ERROR_STOP=1 -f tests/sql/t06_01.sql，TestT0601 真连接验证作用域清理，跨租户写被 FK 拒绝。增量争锁随下一张真实迁移验证。回退限逆序 revert 代码及重建空测试库，不回改制品。T05.03 历史实证及离线复验满足 T06.02 前置。

T06.02 白名单补充 internal/runtime/providers/{openai,openai_test}.go，仅验证和修复终态解码后的撤权覆盖问题。T06.03 补 cmd/hisuda/main.go 和 internal/runtime/main.go，用于显式恢复入口，禁止把空文本当作新输入。两卡允许 tests/pg.sh 补隔离回归。依据为 §6.3、§6.6 的结果配对和受理后恢复。

### T06.02 Session 与历史 · pass

基线 18be170，2026-12-15 22:03–22:09 +08:00，schema 2，Go 与依赖同前。实际变更为白名单内 00002、迁移摘要、CLI、Runtime main/store/agent、T06.02 测试及 OpenAI 收尾和测试。数据库配置存在时必须成功核对本机开发主体与唯一 Main，不能断库回退内存。开发库仅有一个受控合成身份，在事务内建立 Main、默认 DM、成员，并激活 Bot。当前写者由独占连接锁和 writer_epoch 约束，连接关闭释放，不伪造 Run。持久输入、模型采用集合、完整工具调用、唯一结果及终态落库。通过 `chat --config deploy/dev.toml --input-id=ID` 指定重放键，标准输入一行，重复只确认原键。原纯模型配置仍用于内存验收。

- WSL `bash tests/pg.sh go test -v -count=1 -run '^TestT0602$' ./...` 和同入口 -race 退出 0。验证 Main、房间并发唯一、不同房间、空房间与错租户拒绝、重复写者、同键重放与冲突、清空内存重读和真实 7×6 工具。模型协议为受控样本。另用 18be170 构建的 migrate 建 v1，再同时启动两个当前 migrate，退出 0，应用 1 与 0。无需旧工程 SQL。跨账户成员及产品入口留 T12.04 等原任务。
- 22:07:20–25，隔离库、HISUDA_LIVE=T06.02，关闭工具，两次独立 CLI 各读一行合成输入。第一次 ACK 后退出，第二次问题未带随机标签，准确返回原标签。脚本退出 0。gpt-6.3-astra，stop，confirmed。01fac8d1375ca772ac70ea23677bded4 / req_a53cab861f9147d182dd614cc882ed2b 107 入 4 出，约 3 秒。931e384120423ab30c230dabf3da41b3 / req_c40817dfab3d405f92e91bd2934b2ada 131 入 11 出，约 2 秒。沿用前批估算价共 0.002504 美元，实扣未知。无重试，无剩余实调授权。另一次缺密钥负测按预期退出 1，无外发。
- 审查中 TestRevokeAfterDecode 首次退出 1，终态后撤权把 completed 改成 canceled。调整收尾后保留已解码证据，RunAgent 派发和交付仍核撤权。该反例和 TestResponsesToolStream 退出 0。合并工具结果落库路径后双平台构建、vet、普通与竞态回归通过。后续修复未重跑付费实调。仅验证开发域，外部副作用恢复未验。按逆序 revert 和新建隔离测试库回退，模型费用不可撤回。下一项 T06.03。

### T06.03 恢复输入与工具因果 · pass

2026-12-15 22:09–22:15 +08:00（WSL 时钟），基线 7b650a1。Go 1.27.5，依赖同 T06.01，schema 2，00002 SHA-256 为 9524228c4ddc6739e22d25bf52a283feaffeb018fc4b66eccfe1c8f3ecd8a178。修改 cmd/hisuda/main.go、internal/runtime/{agent,main,store}.go、tests/pg.sh、README.md、AGENTS.md，新增 internal/runtime/{context,t06_03_test}.go。T06.02 已通过。未改变已应用迁移。

- 依历史序号读取完整授权事实，检查摘要、父链、请求、结果及水位。按实际采用顺序重建上下文，受理序号单独保留。没有当前权限、恢复来源不全或工具权限不足时停止。新一轮插话和追加不继承旧动态尾块。
- `hisuda chat --config deploy/dev.toml --resume` 显式继续安全的未完输入，不读新的一行，不补造历史。无待处理输入返回 nothing_pending。已记录请求开始而结果不明时返回 request_outcome_unknown，缺工具结果返回 tool_result_missing，均不自动重发。开发域仍执行 8 条输入、16 KiB 上下文等原有边界。未支持长期压缩、外部操作对账或生产切换。
- 真进程在提交确认信号后被父进程强制结束。受理后可继续，采用 1、3 后连续处理水位仍为 1，追加 2 只处理一次。已配对的原生乘法结果重启后可续答，缺结果则阻止执行。篡改水位、摘要和父链、撤权、旧写者及断库均拒绝。测试在一次性库内注入受控故障，使用真实 PG 和原生工具，模型采用本地协议样本。首轮定向退出 0，增加断连及孤立结果反例后再验退出 0。本卡无模型调用与费用。

### V2-04 最终回归与交接

在 WSL Ubuntu 24.04 非 root 项目根目录复现。PG 18.7 二进制 SHA-256 为 df805747fc4c776f9d0161a331fb1d8cd9f1349bed0b0cf5c4c924e20a1fbd2c。默认系统 psql 是 16，直接使用 18 客户端搭配系统 libpq 曾报 PQsendPipelineSync 未定义，以下路径配套后版本与执行均已核实。这里只复用机器上的 PostgreSQL 工具，不加载旧服务或 SQL。

```bash
export PATH="$HOME/.local/share/hisuda/v2-01/go/bin:$HOME/b16/pg/usr/lib/postgresql/18/bin:$PATH"
export LD_LIBRARY_PATH="$HOME/b16/pg/usr/lib/x86_64-linux-gnu"
export GOTOOLCHAIN=local GOPROXY=off
bash tests/pg.sh rollback
bash tests/pg.sh go test -v -count=1 -run '^TestT0603$' ./...
bash tests/pg.sh upgrade go test -race -count=1 -v -run '^TestT060[23]$' ./internal/runtime
```

以上均退出 0。测试脚本自建回环 SCRAM 集群，默认执行 T06.01，两端真实低权登录，结束后停止清理。upgrade 模式用 git archive 18be170 构建 v1 基准，v1 → v2 两个进程竞争得到 0/1，空库竞争得到 0/2。最终检查确认无待处理输入不会启动推理。回滚测试拒绝无权限 DDL。数据库测试只限由脚本建立的隔离实例。

Windows amd64 与 WSL linux/amd64 最终均执行 `go mod verify`、`go build -mod=readonly -o <临时文件> ./cmd/hisuda`、`go run ./cmd/hisuda --help`、`go vet ./...`、`go test -json -count=1 ./...`、`go test -race -count=3 -shuffle=on ./...`，退出 0。两端各 148 个测试及子测试通过，10 个跳过，0 个失败。三张 PG 卡已在隔离库另验，7 个原模型入口未启用。T06.02 两次真实外发证据独立列于上文。Windows 本机 PG 未验。无用户界面改动。

以 `git log --oneline e989b61..HEAD` 定位三项本地提交。代码回退按 T06.03、T06.02、T06.01 逆序逐个 git revert 并重建隔离库，已发生外发和授权删除不可撤销。不推送、不部署、不建 CI。停在 V2-04。下一批 **V2-05**，T07.01 在核实 T06.03 后接入 RootScope、Event、Run 和租约，T07.02 与 T07.03 各依赖 T07.01，T07.04 依赖 T07.02。

## V2-05 租约、调度与恢复

基线 692d626，codex/v2-05。沿用 V2-04 蓝图、go.sum、开发身份、Go 1.27.5、WSL PG18.7 与模型配置。限定 runtime、对应迁移及测试，必要接线限现有 Agent、恢复、配置、传输、CLI、PG 脚本和受影响回归。实际路径见各卡 git show --stat。回退按 T07 逆序 revert 并重建隔离库，不降级写旧库。

### T07.01 · pass

开工用 bash tests/pg.sh go test -v -count=1 -run '^TestT0603$' ./... 复验通过。schema 3，替换临时连接锁，独立短事务领取，按 §21.9 在同一准入事务取得 Bot 和 Session、生成 Run、记录输入及确认 Event，续租不改变历史头。修复 SQL 名称歧义、旧测试对连接失效的假设，历史升级回归显式开启原生乘法权限。WSL 同命令 TestT0701 及 history 模式加 -race，upgrade 模式 -race 的 TestT060[23]，Windows go test ./... 均退出 0。旧持有者拒写、双进程单写、未完成输入续接、丢失领取恢复、v2 历史不变、漂移及未知版本拒绝。无模型外发，子代理未验。下一项 T07.02。

### T07.02 · pass（开发域模型及原生工具）

基线 cafc102，schema 4。以实际请求和调用 ID 建立稳定键，先提交意图，登记代次与采用历史后发出，回执与对应历史同事务。WSL 用上一节命令 TestT0702，普通及 -race 退出 0。受控传输样本与真库、原生乘法验证准备后重开、派发事务失败回滚、回执丢失、过期接管、终态重读、旧代次不得覆盖和同键异参拒绝。T0602、03 回归通过。仅支持同步开发适配器。未知不重发，异步供应商协议、账务与正式产品授权未验。

真实验证使用 bash tests/pg.sh live T07.02 go test -v -count=1 -run '^TestT0702$' ./...，子进程从安全管道接收密钥，退出 0。gpt-6.3-astra，8f522a89cc3f96e3aa7d21ab79ab0367 / req_2be586c45bc34d3dafeda10791e763aa，3.588 秒，96 入 4 出，按[标准价](https://developers.openai.com/api/docs/models/gpt-6.3-astra)估算 0.000928 美元，实扣未知。清除凭据后重放一次，25.75 ms，单一回执。后续放行已记录中断的插话新请求，重跑故障用例，未重复付费。下一项 T07.03。

### T07.03 · pass（开发域调度原语）

基线 a406197，schema 5，deploy/dev.toml 加 dispatch。统一领取按租户虚拟时刻、老化、期限与原始等待排序，执行与模型池分开核算。独立扫描按批 16 条跳过行锁。当前开发 CLI 短等后返回排队原因，恢复仍用 --resume。修复不可借后台占满首批候选、旧归档误读新配置。首测第二租户只有 15 个可用前台请求，增加到 20 个后固定检验 24 次中的 16 次。

WSL 同入口 TestT0703 普通与 -race 退出 0。100/40 条积压，权重 1/2，24 次得到 8/16（约 334 ms，含测试进程开销），验证槽 0/1/2/5、老化、期限、长步拒借、等待让位、同一进程慢请求不挡独立目标。history 模式 TestT0701、upgrade 模式 T0602–03 加 -race 退出 0。

实调入口同 T07.02，替换卡号及测试名。22:40 +08:00，两个同租户不同 Bot 的 CLI 在同一 PG 真正重叠，两次均 stop，23 片，95 入 26 出，各 0.001800 美元估算。96b7cd5d847406c0425f44cfbdac5695 / req_d6705fdd233e40698c2140d246b2af1d，3.294 秒。86a85ad3399d47fc3389373d38946557 / req_24325e9edb0f48a4baefb224a2805183，6.343 秒。随后增加独立扫描、模型零容量等待及同进程回归，未重复付费。客户 DM、真实子代理与设备待原批次。下一项 T07.04。

### T07.04 · pass（开发域控制与恢复）

基线 770b758，schema 6–8。CLI 在 stderr 返回可定位的 root_id 与 run_id。Ctrl+C 停止当前激活，其他进程可用以下两个互斥的入口。以同一受限配置和运行身份执行，不要求模型密钥。ID 使用原输出的 UUID。

```text
hisuda cancel --config deploy/dev.toml --run ID
hisuda cancel --config deploy/dev.toml --root ID
hisuda chat --config deploy/dev.toml --resume
```

取消先更新数据库，按目标使旧代次失效，再通过 NOTIFY 和周期复查通知持有者。控制连接与普通派发分开。Root 取消重放不重复加代次。尚未证明上游终结时回报 stop_requested outcome_unknown。已取消的未处理输入仍留历史，恢复投影不会自动重启。迟到工具证据在进程仍存活的有界窗口内补记，失联且无可信回执继续保留 unknown。恢复只对具备真实模型回执且证明未派发的工具补唯一 skipped 配对，不虚构旧历史。

**实调记录**　2026-12-15 22:45 +08:00，schema 6，WSL 的 live T07.04 定向命令退出 0，两个合成输入均在真实流开始后停止。重启子进程移除密钥。

| 场景 | 请求及观察 | 恢复结果 |
|---|---|---|
| 跨进程根取消 | a735db1909d3d7e75e6888deb589b822 / req_d08c5fa8362d49979cd6b32c95848514，10 片，3.223 秒，停止受理 19.48 ms | 本地 user_canceled，nothing_pending，原 Effect unknown |
| 强制结束 Go 主程序 | 08a396099d86791921d339f826bead2e，2.182 秒，未获得供应商 ID。隔离库将旧租约推进到期 | request_outcome_unknown，原 Effect unknown，未再次发送 |

审查修复多 Bot 选择、工具取消宽限期后的回执丢失、准备阶段崩溃及恢复时重复占槽风险。schema 7–8 追加恢复与容量约束后，重新执行本地和真库回归，未再调用付费模型。真实 SIGINT 由 WSL 测试进程接收，验证 Run 取消且根代次保持不变。独立目标仍能续租，错误 Bot 被拒绝，跨进程重复取消和迟到观察测试均通过。

### V2-05 工程报告与交接

2026-12-15 +08:00。按 `git log --reverse --format="%h %ai %s" 692d626..HEAD` 查看四卡提交与时间。T07.01 cafc102、T07.02 a406197、T07.03 770b758，T07.04 为本节所在提交。go.sum 与 V2-04 一致。最终开发配置 SHA-256 为 b36d3284bd1a9fa2a3d5d591d959202e9c1f76f65e979eb1af89f3089ec3ee26，模型版本 openai-astra-chat-low-v1。实际改动按提交用 git show --name-only 查询。

**最终复验**　沿用 V2-04 的 Windows 和 WSL 离线设置。两端 go mod verify、go build -mod=readonly ./...、go run -mod=readonly ./cmd/hisuda --help、go vet ./...、go test -count=1 ./...（Windows JSON，WSL verbose）和 go test -race -count=3 -shuffle=on ./... 全部退出 0。各 151 项通过，14 项跳过，0 失败。7 个原模型入口未开，7 个 PG 入口在下列专用测试中单独取证。Windows 原生 PostgreSQL 未验。

WSL PG 18.7 配套 libpq，在非 root 下逐条执行，22:49–22:50 +08:00 最终均退出 0。仅统计目标测试真正执行的输出。每次使用一次性 SCRAM 集群，空库或增量迁移竞争、重复应用、低权登录、漂移和未知版本拒绝均由脚本检查。

```bash
bash tests/pg.sh rollback
bash tests/pg.sh upgrade go test -v -race -count=1 -run '^TestT060[23]$' ./...
bash tests/pg.sh history go test -v -race -count=1 -run '^TestT0701$' ./...
bash tests/pg.sh go test -v -race -count=1 -run '^TestT0702$' ./...
bash tests/pg.sh go test -v -race -count=1 -run '^TestT0703$' ./...
bash tests/pg.sh go test -v -race -count=1 -run '^TestT0704$' ./...
```

**外发与限制**　5 次真实模型请求，无自动重试。3 次确认 286 入、56 出，估算合计 0.004528 美元。另 2 次中止的用量、费用和上游终态未知，不能据此断言实际总额。未查询账单。实调分卡在对应开发版本执行，后续修复只重跑本地回归。未测产品 DM、公开重放、真实子代理或 Box，未开启生产、用户预算和身份通路。原生乘法以本机结果单列。仅使用隔离合成数据，未部署、推送或创建 CI。

**回退与下一批**　停止领取和外发，保存原操作证据。按 git log 所列 T07.04 到 T07.01 逆序逐项 git revert，以对应配置重建空测试库，禁止回改 SQL 或让旧程序写入新库。已发生的外部调用不可撤销。下一批 V2-06 按 T08.01（T05.03）→ T08.02（T08.01、T07.02）→ T08.04（T08.01、T07.01）→ T08.05（T08.04、T07.04、T07.03）推进。

## V2-06 产品入口、预算与身份

基线 codex/v2-05 的 6b48f46，另开 codex/v2-06。唯一未跟踪目录 hisuda_v2 保留在本机。源稿 SHA-256 与 AGENTS.md 一致。Go 1.27.5，go.sum SHA-256 为 97a48d3248397765c70c6650855df6c204aea1c8cc35cec4df0a9163ce3304a0。沿用 V2-04 离线和 PG 环境，2026-12-15 23:01 +08:00 核查回环 8000 与 57362 空闲。只在新建隔离库工作。实调仅授权本批合成输入最多三次，每次上限 512 输出 token。模型 openai-astra-chat-low-v1，禁止隐式重试。停在 T08.05，T08.03 留 V2-15。每项只提交通过的改动和本报告。

### T08.01 开发入口

T05.03 真实证据及并发补验见 V2-03。冻结 cmd/hisuda/main.go、internal/server/{api,wire}.go、internal/runtime/protocol.go、tests/live/t08_01_test.go、README.md。先测 TLS、版本、鉴权、幂等、满载控制、断流及重启，再单独启用真实流与取消。无数据库，不开放客户推理。

**结果 pass**。23:01–23:07 +08:00。hisuda serve --config PATH 使用 T01.01 仅模型配置，另传 HISUDA_TLS_CERT、HISUDA_TLS_KEY 路径及独立随机 32 字节的十六进制 HISUDA_DEV_TOKEN。只监听 https://localhost:8000 的 IPv4 回环。受信终端携带 Bearer，GET /health 取得 epoch，写操作用 application/json 和 Idempotency-Key 为 epoch 点号加唯一后缀。POST /dev/invoke 带 version=1 和 text，返回 NDJSON。POST /dev/control 带 version=1、action=cancel 和 target 为原键。调用两槽，普通请求八槽，控制不等普通槽。终态同键只读摘要，进程最多保存 1024 个调用，重启拒绝旧键，未承诺持久受理。Ctrl+C 关闭。无客户接口、迁移或工具权限。

WSL go test -race -count=1 -run 'TestT0801|TestDeveloperCapacity|TestFollowUpContracts' ./...、go vet ./...、Windows 普通入口退出 0。增加普通请求压满后单跑 TestDeveloperCapacity -race 退出 0。受控慢传输加实际 HTTPS、RunAgent 验证控制、断流与去重。WSL 仅子进程启用 HISUDA_LIVE=T08.01 和受限密钥，go test -v -count=1 -run '^TestT0801$' ./... 首次失败，23f51d6347d1a760247d7ee60dc480e7 约 8.24 秒无供应商回执，计入未知。无凭据探测直连建连超时，经已有 HTTPS_PROXY TLS 成功。用户批准总上限改为四次。仅测试子进程补传该代理，重新启动新隔离实例，未重放原键。命令退出 0，进程 76099 强制结束后 76107 只接受新 epoch。实测 gpt-6.3-astra。

- 1dbccf9fb68ac3ddee68e825bd92169e / req_f0793f66244e443aa51547b93992dc31，首片 2.460 秒，3.702 秒，119 片，98 入 122 出，按 V2-05 开发单价估算 0.005664 美元。
- 75fdc69cfc5c2ae46a8c59ba7c05f0fd / req_78b1d763a34b4e75ae134882311eeeab，首片 4.564 秒，4 片，控制约 1.59 ms，本地停止，上游费用与终态未知。同键重读无新增调用。至此用三次。未查账单。

回退先停止服务再 revert 本卡。下一项 T08.02 还需 T07.02。

### T08.02 模型预算与唯一结算

基线 31aebce，前置 T08.01 和 T07.02 已核。复用 00001 现有八张账务表、00004 的 UUID 请求和 00008 派发函数。冻结 migrations/{00009_billing.sql,migrate.go,README.md}、internal/server/{billing,catalog}.go、internal/runtime/{runtime,model,store}.go、internal/runtime/providers/openai.go、cmd/hisuda/main.go、tests/live/t08_02_test.go、tests/pg.sh、README.md。旧缺参故障样本须改用真实密封请求，限定 internal/runtime/t07_02_test.go 和 t06_02_test.go。先测空库、v8 升级、重复、超限、竞抢、未知、重放和复式平衡，再测最后一次真实模型。

**独立接口连通性核验**。用户另授权四个地址各一次合成短问答，上限各 512 输出 token。23:08 +08:00 PowerShell HttpClient 禁重定向，按授权文件直接 POST chat/completions。无重试，未加入应用或 T08.03 门禁。Kimi 的文件只指定服务，先用同账户 GET /models 返回清单选 kimi-k3。未查询各供应商账单，费用未知。

| 模型 | 请求 / 脱敏回执 | 时间与结果 |
|---|---|---|
| gemini-4-hydrogen medium | f8ccb3a0394e4a85985b6cd223a8a191 / CFgha4f-LZqg9tMP_umSuQM | HTTP 200，4966 ms，正确，50 入 3 出 |
| hy4-flash | a1565b1d3e8c481f8bf83ec9147d48d3 / 5e3ad100-1429-4af5-9a12-141f5d7fd370 | HTTP 200，2162 ms，正确，35 入 32 出 |
| kimi-k3 | 6c12f0be8fdf4f05be566331444c5f84 / chatcmpl-0e7a947b13d6656a884177ee5 | HTTP 200，3627 ms，正确，99 入 46 出 |
| qwen3.8-27b | fb1c99aeec414b9283803c8ade0984d4 | 直连本地授权地址 5021 ms 无 HTTP 响应，blocked，未取得用量 |

为复用现有 siblingSQL 和真实租约入口、避免在外部测试暴露内部租约句柄，补入 internal/runtime/t08_02_test.go 验两个 Bot 同付款方并发与根限额。

补入 internal/runtime/t07_04_test.go。T07.04 的未派发工具断点手写模型回执只留 finish，丢失已取得的协议计量，导致未知占用正确阻止后续请求。补全证据字段，保留原 4096 根限制、取消和唯一配对断言。缺回执场景另由 TestT0802 验证。

**结果 pass，限开发服务身份**。23:08–23:15 +08:00，Goose 9。实际文件见本卡 git show --stat。固定价卡在 00009 的 dev 权益快照，输入、输出分别按 8、40 开发微单位，缓存包含在输入内。原请求和密钥指纹密封，传输逐次复核。Runtime 先保存模型 Effect，再在同一短事务经 app.reserve_model、步数、派发、历史采纳，提交后才可外发。原计量与结算随回执提交。未知保留 disputed 占用。已取得迟到证据可用 hisuda reconcile --config deploy/dev.toml --request 32位原请求号，使用 API 低权身份，只核原操作。没有供应商查询或自动重派合同。模型专用内存演示仍独立限制在 T08.01 本机开发域，客户与持久推理不使用它。

- WSL bash tests/pg.sh [模式] go test -race -v -count=1 -run '^测试名$' ./...。TestT0802、TestBudgetRace、previous 模式 TestRootLimits 退出 0。两个不同 Bot 抢最后周占用仅一笔通过，102 tokens 对应 880 微单位。根费用、token、步骤耗尽拒绝且无半笔预留。丢回执保留占用，受控迟到证据追加第二修订，重复核查只扣 296。空库、v1 upgrade、v2 history、v8 previous、漂移及重跑均验证。TestT060[23]、TestT0701、02、03、04 分库 -race 通过，含强杀、旧持有者、失联未知、原键与 SIGINT。Windows go test -count=1 ./...、go vet ./... 退出 0。
- 初版重复 root_holds 触发 42P07，移除重复索引。清单首测按实际结构摘要封存后重测。密钥变更分支首编译返回值数量有误已修。工具配置真实版本包含 +responses-multiply-v1，首轮 T07.02 遭 HS005，改按密封工具定义严格区分两个已有版本。T07.04 见上。未改旧迁移、未放宽限额。
- WSL 私有管道 bash tests/pg.sh live T08.02 go test -v -count=1 -run '^TestT0802$' ./... 退出 0。最后一次授权，gpt-6.3-astra，2.313 秒，1ac44644b363826b489b82fc5e5e4340 / req_35bdeed503b742a7b7b4852a320be6ce，Effect 01a27a45-838b-72ea-8fc8-28725aa93e41，stop，96 入 4 出，928 开发微单位，按前批单价估算 0.000928 美元。未核账单。未验生产客户、商户支付、Task、child 或设备。回退停止派发、保存证据、revert 本卡并重建隔离库，不降级写入。T08.04 已具备 T08.01 和 T07.01。

### T08.04 客户身份与默认私聊

基线 cafc343。T08.01、T07.01 交付和本批复验均在上文。冻结 internal/server/{identity,access,secrets,bots,api,wire}.go、migrations/{00010_identity.sql,migrate.go,README.md}、go.mod、go.sum、tests/live/{t08_04_test,t08_01_test}.go、README.md。沿用进程、测试 TLS 和数据库配置，复用基线表。仅密码方式，验隔离账户、凭据、挑战单次、撤权、越权、并发唯一 Main/DM 与幂等。未开通短信或客户推理。

**结果 pass，限测试客户密码通路**。23:15–23:19 +08:00，Goose 10。使用 Go 官方扩展 x/crypto 的 Argon2id 和其 CPU 依赖 x/sys，版本沿用原 go mod graph 已选择的 v0.58.0、v0.50.0。BSD 许可。两端仅预取这两个模块时指定 proxy.golang.org，摘要一致，验证阶段 GOPROXY=off。go.sum SHA-256 为 282c7bfb206c2d33bb5376c99c0e90cba0023ef212495d34ef4585be7e731d5b。实际路径见 git show --stat。未新建身份表或第二套授权。

测试库运行 hisuda serve --config deploy/dev.toml，使用 API 低权密码和 T08.01 证书，禁止同时注入开发令牌、模型、迁移与 Runtime 凭据。只接受 localhost:8000 TLS，写操作要求同源 Origin、JSON、version=1 和唯一幂等键。GET /health 读通道状态。POST /api/auth/challenges 带 email、channel=password 和 purpose=register 或 login。两分钟内将 challenge、原 email、purpose、password 和 agreement 送 /api/auth/password。注册须明确接受 dev-1。邮箱只作登录名，未核实邮箱所有权。密码独立盐 Argon2id，64 MiB、三轮、并行度一，最多并行两个。Cookie 仅 HTTPS、HttpOnly、SameSite Strict，不带 Domain，半小时失效，无刷新。POST /api/auth/logout 撤销。GET 或 POST /api/bots，创建携 name。凭据表无服务直读，不向客户发放模型或设备权限。接口演示以 tests/live/t08_04_test.go 为准。未接员工、短信、OAuth、BYOK、生产替换或 UI。

WSL bash tests/pg.sh go test -race -v -count=1 -run '^TestT0804$' ./... 和 previous 升级模式退出 0。实际 TLS 子进程 87031、87786，两次登录约 83、89 ms。挑战错用途、错地址、错密码、重放、重复绑定、撤销后旧 Cookie、伪造身份、跨站及跨租户拒绝。并发同键一份 Bot、Main、DM 和双成员，异参冲突，另一账户独立。零 Run、Effect 和模型凭据。撤权后旧回执不可读。Windows go mod verify、go vet ./...、go test -count=1 ./... 退出 0。外发与费用 0。回退停服务并撤销测试会话，逆序 revert 后重建隔离库。下一项 T08.05 的 T07.03、T07.04 已复验。

### T08.05 产品事务与 product Effect

基线 5b3c050。T08.04 和 T07.03、T07.04 均已核验。冻结 internal/server/{dispatch,resources,access,api,bots}.go、migrations/{00011_product.sql,migrate.go,README.md}、tests/live/t08_05_test.go、tests/pg.sh、README.md、AGENTS.md。只扩展 run.pick，普通改名直写回执。产品测试限显式 grant 和私有测试目录的无费用定长回执文件，测试真实创建、进程强杀后只查原件、晚证据、撤权、满载时直接取消及权限分区。回归通过后停批，不做公开聊天。

**结果 pass，限无计费的受控产品操作**。23:20–23:29 +08:00。PATCH /api/bots/{id} 带 version、name、expected_revision，按当前授权先查原请求再核版本，改名与回执同事务。没有 domain Run、模型、账务或设备动作。产品事件复用 run.pick。登录角色决定分区，交接事务重核租户、会话、授权修订、Bot 和租约，确认事件与转移派发代次同提交。

仅限一次性测试库，使用空的 0700 私有目录作为 HISUDA_PROBE_DIR，管理员显式授予合成账户 bot.probe，见 tests/live/t08_05_test.go。POST /api/bots/{id}/probe 带 version 和 expected_revision，202 仅证明持久受理。按返回的 status_url 查询，或 POST 其 /cancel 子路径带 version=1。只在服务端指定目录以原 Effect UUID 排他创建 64 字节摘要文件。进程重启后仍用原目录。完成证据不足只查文件，缺失、冲突或超时保留 unknown，有界核查最多一小时后需人工核实。默认禁用。无任意路径、文件上传或业务文件接口。

首次 TestT0805 退出 0。审查后修正运行分区的占用过滤、过期投影刷新、监听成功前启动领取、控制和普通读取容量隔离。单独测试未授予操作、同键改名重放、版本冲突、异租户、排队中授权版本变化、旧代次证据、文件冲突和取消未知。测试通过实际 API 身份验证任意指定领取与直接改写 Effect 均拒绝。注入确认失败后强杀子进程。复测在提交延迟期间直接强杀，阻止成功回执持久化。服务重新读取原文件，文件身份和修改时间未变。五个受控 runtime 领取占满名额时取消约 14.34 ms。1.2 秒慢提交期间读取状态与 Bot、登出共 16.30 ms，前后均核实故障锁仍在。最终专项 99151 → 99195，正常 Effect 01a27a52-2c04-7382-8a90-63b595374911，恢复 01a27a52-2cd6-717f-832b-a9226855ea3f，冲突 01a27a52-419d-70bc-92f5-b66a4658df1a。未访问第三方，无费用。

### V2-06 工程报告与交接

2026-12-15，Go 1.27.5，两端 amd64，WSL Ubuntu 24.04 PG18.7，配置 SHA-256 b36d3284bd1a9fa2a3d5d591d959202e9c1f76f65e979eb1af89f3089ec3ee26。制品与结构摘要均在 migrations/migrate.go。分卡实际差异运行 git log --reverse --stat 6b48f46..HEAD 查看。T08.01 为 31aebce，T08.02 为 cafc343，T08.04 为 5b3c050，T08.05 为本节所在提交。无前端或历史仓库改动。

**复现**。使用 V2-04 记录的非 root WSL PATH、libpq 和 Go 离线设置。空出 8000 与 57362，每条命令独立集群，禁止将专项并入同一测试库。以下命令最终退出 0，断言已实际执行。Windows 原生 PG 未验。

```bash
bash tests/pg.sh rollback
bash tests/pg.sh upgrade go test -race -count=1 -v -run '^TestT060[23]$' ./...
bash tests/pg.sh history go test -race -count=1 -v -run '^TestT0701$' ./...
bash tests/pg.sh previous go test -race -count=1 -v -run '^TestT0702$' ./...
bash tests/pg.sh go test -race -count=1 -v -run '^TestT0703$' ./...
bash tests/pg.sh go test -race -count=1 -v -run '^TestT0704$' ./...
bash tests/pg.sh billing go test -race -count=1 -v -run '^TestT0802$' ./...
bash tests/pg.sh go test -race -count=1 -v -run '^TestBudgetRace$' ./...
bash tests/pg.sh go test -race -count=1 -v -run '^TestRootLimits$' ./...
bash tests/pg.sh go test -race -count=1 -v -run '^TestT0804$' ./...
bash tests/pg.sh identity go test -race -count=1 -v -run '^TestT0805$' ./...
```

空库、1/2/8/9/10 到 11 的迁移竞争分别只应用所缺版本，另一进程零应用。v2 历史摘要不变，重复迁移、低权、错误库、漂移及未知版本拒绝通过。23:26–23:30 +08:00（WSL 时钟约快一分钟），Windows LLVM-MinGW 和 WSL GCC 均运行 go mod verify、go build -mod=readonly ./...、go run -mod=readonly ./cmd/hisuda --help、go vet ./...、go test -count=1 -json ./...、go test -race -count=3 -shuffle=on ./...，均退出 0。普通回归各 153 pass、19 skip、0 fail，跳过为七个早期模型和十二个数据库入口，未折算通过。19 项中数据库测试由以上专库执行，TestT0801 的普通模式仅验离线部分。最后调整产品工作连接后两端重新构建、验模块、vet、普通及三轮竞态回归，并在 WSL 重测 T08.04、05，均退出 0。原生实调只在对应卡执行一次验收流程，未随回归重新外发。

**费用与边界**。OpenAI 共四次尝试，两次 confirmed 合计 194 入、126 出，按前批价格估算 0.006592 美元。直连超时和流中取消两次未知。四个额外接口各一次，三次正确、Qwen 无响应，分项见上。全部测试授权已用完，无自动重试。未核供应商账单，不推算实际总额。没有启用 SDK、客户推理、公开消息、正式权益、支付、Host、生产或 UI，独立接口探测不替代后续集成。

**回退**。先停止 serve 与领取，保存账务、原回执、未知操作及受控目录。按 T08.05、04、02、01 逆序逐项 git revert，重建相应版本隔离库。不得回改已应用迁移或让旧程序写新库。已发生外发不可撤销。本地提交后停在 V2-06。下一批 **V2-07**，T09.01 需核 T08.05 和 T08.02，随后按 T09.02 → T09.03 → T09.04 推进。真实推理须另获授权。未推送、部署或创建 CI。

## V2-07 · 公开聊天

见 [分卡工程报告](docs/reports/V2-07.md)。T09.01 从 Goose 12 起在独占 hisuda_test 启用。默认关闭。沿用 T08.04 客户 TLS 服务，明确设置 HISUDA_DM_MODE=publish_complete 和原 API、Runtime 两种低权密码、受限模型引用。不能同时装配开发令牌或迁移口令。仅对已有明确额度的合成测试账号按 tests/live/t09_01_test.go 的 grantDM 在隔离库限时授权。普通注册不具备推理权。

已登录后 POST /api/rooms/{default_dm_id}/messages，带同源 Origin、Idempotency-Key 及 JSON 的 version=1、body，当前开发合同最多 1024 UTF-8 字节。202 后可 GET 回执的 status_url。重发前核实原键，不以新键重试未知。WSL 按 V2-04 环境执行 bash tests/pg.sh product go test -race -v -count=1 -run '^TestDM$' ./tests/live。真实外发必须另行限次授权。

T09.02 从 Goose 13 可显式设 HISUDA_DM_MODE=publish_frames，默认仍关闭。GET 消息集合取快照，使用其 cursor 作 Last-Event-ID 订阅同房间 /events，按 message_revision 替换原消息。PUT /read 带 version=1、last_read_seq 与对应 cursor。中断时只补读。额外 Act 必须具备 dm.act 许可和新预留。按报告用 messages 模式复现非付费专项。

### T09.03 · 本地 Web 私聊与人工验收

工程与非付费自动化见 [V2-07 报告](docs/reports/V2-07.md)。2026-12-16 用户已确认桌面与手机界面，T09.03 为 UI_APPROVED。电脑点标题或右上“⋯”打开同一右栏，手机点居中的搭档头像或名称进入同一份详情。手机顶栏右侧保留听筒与自动朗读的可用性说明。查找只访问当前已授权公开消息。修改头像走“头像与颜色 → 上传”，只传确认过的静态裁剪图。手机输入框为空时的拍照只在本机预览，依设备由系统提供相机或文件选择器。语音与电话按 T19 另验。

- 手机底栏四个入口为聊天、自定义、资料空间、设置。桌面从左下角设置进入自定义。会话列表右键或长按可移至分组，首次实际分配后才显示组标题和未分组。主搭档保留唯一主位。聊天样式保持 2026-12-16 定稿，桌面和手机图在本地蓝图第 12 册的 `#chat-baseline`。
- 从「自定义 → 项目」新建项目，选择图标，移入现有聊天，点行打开原私聊。删除项目需确认，聊天退回未分组，保留消息和资料空间中的文件。项目置顶只影响项目列表。分组、项目和资料仅在本页使用，刷新或退出后清空。主搭档、头像和动效是账号偏好。
- 项目下的「数据源 → 添加数据源」支持照片、文本、从资料空间多选，或从系统文件选择器选设备和已挂载的云盘文件。资料空间共 24 份，UTF-8 TXT、CSV、MD 上限 32 KiB，JPG、PNG、WebP 上限 4 MiB 及 1200 万像素，聊天草稿仍为 1 KiB。项目只引用同一份资料，不自动上传、外发或交给模型。未接入第三方账户直连、协作共享或跨端存储。传话往来与逐通复盘见本地分册 `#peer-relay`、`#call-review`，分别按 T12、T19 验证。
- 客户 HTTPS 服务设置 HISUDA_WEB_ROOT 为本次构建的 web/dist 绝对路径。只提供首页和受限静态资源，不监听额外端口。页面经同源登录，GET /api/account 读成员偏好，PATCH 同路径传 version=1、expected_revision 和 primary_bot_id、reduce_motion、composer_prediction_enabled、composer_feedback_enabled 其中一项。PATCH /api/bots/{id}/avatar 传 version=1、expected_revision、style 和 photo。photo 必须为标准 Base64 的 192 像素正方形 JPEG，空字符串显式重置。GET /api/bots/{id}/avatar/{digest} 只读当前授权版本。写操作带 Origin 及 Idempotency-Key。
- 发消息可加同房间 reply_to_id。快照每页 64 条，后续页成对传 Snapshot-Cursor 与 After-Seq。水位变化时重新取快照。断线只恢复订阅。不要跨用户保存正文、草稿或临时登录信息。
- 在 Windows 仓库根目录安装及构建。WSL 按 V2-04 预置 Go、PG18 和动态库路径，确保 8000 及 57362 空闲。使用已安装的 Chrome。以下仅供合成数据和受控协议验证，不启用真实模型。

```powershell
npm --prefix web ci --prefer-offline --no-audit --no-fund --fetch-retries=0
npm --prefix web run build
```

在 WSL 仓库根执行以下命令，保持进程运行至浏览器用例结束。

```bash
WEB_SESSION=e2e bash tests/pg.sh frames go test -timeout=0 -v -count=1 -run '^TestWebSession$' ./tests/live
```

在另一个 Windows PowerShell 中输入 Browser ready 行的 dir 值。临时账号只在本次专库有效，禁止打印 browser.json 或写入工作树。Chrome 仅针对本次短期证书的公钥开启本地信任。

```powershell
$dir = Read-Host '本次 WSL 专库目录'
if ($dir -notmatch '^/tmp/hisuda-test\.[A-Za-z0-9]+$') { throw '目录无效' }
try {
    $env:WEB_ACCESS = wsl.exe -e cat "$dir/browser.json"
    $env:WEB_TEST_SPKI = ($env:WEB_ACCESS | ConvertFrom-Json).pin
    $env:NODE_PATH = (Resolve-Path 'web/node_modules').Path
    $env:WEB_REAL = '0'
    npm --prefix web run test:e2e -- --grep '@T09.03'
} finally {
    Remove-Item Env:WEB_ACCESS, Env:WEB_TEST_SPKI, Env:WEB_REAL, Env:NODE_PATH -ErrorAction SilentlyContinue
}
```

用例结束后核实 Browser ready 的 PID。在 WSL 中只向该 live.test 发送 TERM，让它核对消息及结算数量后退出，待 pg.sh 验证漂移、清理专库。人工预览改用 WEB_SESSION=preview，只使用该模式专属的临时登录，禁止借此追加付费请求。预览保留读取和资料编辑，发送时按当前授权拒绝并保留文本。不要在普通浏览器忽略证书告警。

### T09.04 · 下一句建议

在「设置 → 聊天」中可以分别开关「下一句建议」与「建议使用统计」。两者初始都关闭。在已获授权的本人私聊里，收到本轮正式答复后，空白输入框最多出现一个追问。电脑按 Tab 或点击「Tab 接受」，手机点输入框上方的短问题。接受仅填入草稿，按原发送键才发送。Esc、×、输入、离开末条或切换会话会丢弃未接受的建议。对方无回复、建议为空、超时或预算不足时，仍可照常聊天。

只在隔离 hisuda_test 中按 grantPrediction 为已具有私聊许可的测试主体加授 composer.predict、composer-v1 与预测子限额。一般账号和只读预览没有该许可。真实请求须有独立授权。[首轮四次实调](docs/reports/V2-07.md#t0904-实调与费用)中两次主答结算，两次预测费用待核。后续主答收到内容但未完成发布，独立预测超时。另用一条带分段要求的付费私聊验证收信，首段 4.50 秒，6.33 秒收齐，刷新后仍可见。三次预测费用均待核，实调授权不结转。详见[收信检查与费用](docs/reports/V2-07.md#付费模型收信检查)。

**非付费验证**在构建 Web 后按上节配置 WSL 路径。每次只运行一个专库或 HTTPS 测试。

```bash
bash tests/pg.sh chat go test -race -count=1 -v -run '^Test(T0904|PredictionText)$' ./...
WEB_SESSION=prediction bash tests/pg.sh chat go test -timeout=0 -v -count=1 -run '^TestT0904$' ./tests/live
```

第二条命令等待浏览器。使用上节 PowerShell 步骤，把筛选项换成 `--grep '@T09.04'`，保持 WEB_REAL 为 0，清除 PREDICTION_LIVE 和 PREDICTION_CASE。测试账号登录、PG、授权、Web 和 TLS 均真实，模型由受控协议提供。浏览器结束后，仍按上节流程停止对应的 live.test，并核对 Go 进程退出码。没有取得真实手机和真实自然候选的成功证据前，保持整卡 partial。

## V2-08 · 持久任务

详见 [分卡工程报告](docs/reports/V2-08.md)。T10.01 仅在隔离开发域，用显式授予 task.work 且绑定 work_hash 的合成目标和注入的异步工具服务，未给普通注册账号开通后台执行。按 V2-04 的 WSL 环境执行 `bash tests/pg.sh predictions go test -race -v -count=1 -run '^TestT1001$' ./...`。受控进程需要 Python 3，模型协议默认离线。

T10.02 用 `bash tests/pg.sh waiting go test -race -v -count=1 -run '^TestT1002$' ./...` 复验最新输入、改要求及撤源。

T10.03 用 `bash tests/pg.sh reentry go test -race -count=1 -v -run '^TestT1003$' ./...`。开发权限 task.approve 并配置 approval_seconds 时，GET `/api/approvals/{id}` 核实动作，POST `/api/approvals/{id}/decision` 提交 version=1、expected_revision、decision（approve、deny 或已到期时 renew）和原幂等键。

### T10.04 · 任务框，UI_APPROVED

沿用同一个私聊和受控执行授权。清单由原消息旁的“任务”展开。查看进度只取快照，直接在聊天中说出新要求，目标有歧义时可用原有的引用回复指明任务。按新要求重新确认未派发的计算。开发域受控用例的追加文本为“现在进度如何？核对新要求后用英文回复结果。”。这条合成用例只验证协议及真实执行边界，不能当作自由对话能力实证。普通账号不自动获得 task.plan、task.work 或计费授权。

先在 Windows 运行 `npm --prefix web ci --offline --no-audit --no-fund` 与 `npm --prefix web run build`。WSL 使用同一工作树。各进程串行占用专库与 8000。

```bash
bash tests/pg.sh approvals go test -race -count=1 -v -run '^Test(T1004|Plan.*)$' ./...
WEB_SESSION=tasks bash tests/pg.sh approvals go test -timeout=0 -v -count=1 -run '^TestT1004$' ./tests/live
```

第二条命令等待浏览器。按 T09.03 的 PowerShell 步骤使用该进程的 browser.json 和证书指纹，保持 WEB_REAL=0，筛选 `npm --prefix web run test:e2e -- --grep '@T10.04'`。完成后核实监听 PID，向对应 live.test 发 TERM，等待 Go 结算检查与专库清理。人工预览使用 WEB_SESSION=task-preview，不自动点击批准或停止。隔离的 10 分钟测试授权从建号后授予时计算。过期后按原命令启动新的隔离会话，禁止延长旧批准。

GET `/api/tasks/{id}/progress` 的可选 Snapshot-Cursor 使用 progress_cursor，事件订阅用同一任务的 Last-Event-ID。消息流只发来源关联，任务流按自身序号推进。暂停、继续、停止均带当前任务版本，继续还要原暂停版本。Terry 于 2026-12-16 确认去掉独立追加按钮后的任务框。验收限所展示的界面，手机真机仍待验证。ChatGPT 私有站点仅回放脱敏测试记录。详见 [V2-08 工程报告](docs/reports/V2-08.md)。

## V2-09 上下文、短信与文件

[工程交接和实证](docs/reports/V2-09.md)。已快进至 4b841c6。T13.01 在本地工作树进行，整小时联测与账单未验，保持 partial。T22.04#core_sms 缺短信服务与测试手机，未启用。

以下命令起于 V2-09 的迁移 26–30。请按前述设置 WSL 工具路径，在 `main` 根目录复验。每行测试各用新专库。

```bash
unset GIT_DIR GIT_WORK_TREE
unset HISUDA_LIVE HISUDA_OPENAI_TEST_KEY
bash tests/pg.sh go test -race -v -count=1 -run '^TestT1301$' ./...
bash tests/pg.sh plans go test -race -v -count=1 -run '^TestHistory(Range|Search)$' ./internal/runtime ./tests/live
bash tests/pg.sh go test -race -v -count=1 -run '^TestT1501$' ./...
bash tests/pg.sh plans go test -race -v -count=1 -run '^TestT1502$/^file_access$' ./...
WEB_SESSION=files bash tests/pg.sh go test -timeout=0 -v -count=1 -run '^TestT1502$' ./tests/live
```

最后一行会等待浏览器，先在 Windows 执行 `npm --prefix web run build`，使用 T09.03 的隔离证书和账号步骤，WEB_REAL=0，筛选 `npm --prefix web run test:e2e -- --grep '@T15.02'`。人工预览用 WEB_SESSION=file-preview。只对本轮 live.test 核实身份和监听后发 TERM。不要打印临时账号、导出 Cookie 或修改系统证书。原 10 分钟授权不延长。

客户服务仅在指定独享私有绝对目录 HISUDA_FILE_VOLUME 并具备明确授权时开放账户文件。当前测试上限为 16 MiB，服务端单文件最多 64 MiB，图片最多 12 MiB。账户文件在资料空间的全部页，本页资料仍仅在本页。私聊分享、撤销和版本删除均需确认。公开分页查词使用 POST /api/rooms/{room_id}/messages/search，正文为 version=1 和 term，续页提交原 Snapshot-Cursor 及扫描到的 through 作为 After-Seq。旧游标返回 410 后重新获取。查询不更新已读或启动推理。

## HS2-MW1 · MW-02 任务停止范围（隔离验证）

[独立部分报告与清单](docs/reports/HS2-MW-02.md) 适用于 `codex/mw-02`。此树只带入 V2-09 与 MW-01 所需的后端和测试基线。未开始 V2-09 的界面复验，未开放模型派发，整批仍待验。

- 原 `POST /api/tasks/{id}/cancel` 必须带 Idempotency-Key、version=1 和 expected_revision。仅 resume 带 pause_revision。不要传 scope、cascade、控制来源或巡检凭据。受权顶层 work 控制整根，子任务控制自己的子树，叶子只影响自身。暂停和恢复沿用原入口。
- 受理回执沿用 revision、scope 和 outstanding，停止详情见 `stop_receipt` 的 version、status、cancel_epoch、unresolved。accepted 表示阻断推进。外发结果按原键另核，不推断退款或撤回。原键重放返回原回执。另一控制已生效或交付已完成时，新键只读终态并记录观察。巡检另需专门许可，测试只由专库夹具登记，未接入客户端或模型。
- 在本隔离工作树根目录按前述 WSL 路径装配 Go 1.27.5、PG 18.7 及 Git 工作树变量。清除实调、预测实调和 WEB_SESSION，串行运行。每条命令独立启停临时专库与回环测试服务，不需要 Web 预览。

```bash
export GOTOOLCHAIN=local GOPROXY=off GOFLAGS=-mod=readonly WEB_REAL=0
unset HISUDA_LIVE HISUDA_OPENAI_TEST_KEY HISUDA_DEV_TOOLS WEB_SESSION PREDICTION_LIVE PREDICTION_CASE
bash tests/pg.sh go test -race -count=1 -v -run '^Test(T1004|Plan.*|TaskStopScope)$' ./...
bash tests/pg.sh plans go test -race -count=1 -v -run '^(TestPlanControls|TestPlanConcurrent|TestTaskStopScope)$' ./...
bash tests/pg.sh history30 go test -race -count=1 -v -run '^(TestPlanControls|TestPlanConcurrent|TestTaskStopScope)$' ./...
git diff --check
```

plans 继续从 4b841c6 的 Goose 25 升级。history30 从本树未改的前 30 个 SQL 和校验过的原 release 清单重建 30，运行原版 TestPlanControls，升级后核对原回执。回退先停新增调用，保留既有控件、迁移与审计，待核效果禁止重发。

## HS2-MW1 · MW-03 连续追问与受限上下文

在 `main` 根目录使用 [本批报告](docs/reports/HS2-MW-03.md) 的 WSL 环境，按下列顺序串行运行。只用专库及受控模型。来自 MW-02 的 history30 及新增 history31 均从 bc13c37 取旧客户源码，用实测校验的原迁移清单建立测试库和旧回执。升级后复核回执、并发迁移和重复应用。

```bash
bash tests/pg.sh plans go test -race -v -count=1 -run '^(TestTaskContextBatch|TestTaskContextFile|TestHistoryRange|TestHistorySearch|TestT1301)$' ./...
bash tests/pg.sh go test -race -v -count=1 -run '^TestWindowReentry$' ./tests/live
bash tests/pg.sh go test -race -v -count=1 -run '^TestWindowRevoked$' ./tests/live
bash tests/pg.sh go test -race -v -count=1 -run '^TestWindowShortPairs$' ./tests/live
bash tests/pg.sh plans go test -race -v -count=1 -run '^TestT1502$/^file_access$' ./...
bash tests/pg.sh history30 go test -race -v -count=1 -run '^TestTaskContextBatch$' ./tests/live
bash tests/pg.sh history31 go test -race -v -count=1 -run '^(TestPlanControls|TestPlanConcurrent|TestTaskStopScope)$' ./tests/live
```

- 原 HTTPS 消息接口、幂等键和房间序号不变。Goose 32 由当前 DMs.Process 带 TurnVersion=2 领取。按同一 Bot、会话、本人、房间、授权与受众代次核对来源。普通多问按 answered 列出已完整答复的输入 ID，单次修改另用 amend_source。帧 seal 同样支持 answered。未获正式发布或动作回执的来源保留，旧模型私有文本不作公开答案。
- task_index 是模型的受权动态数据。内部 context.jsonl 复用中间文件、正式附件版本和原文范围。低权 ReadTaskContext 必须绑定运行中的任务租约及 files.task，受权策略 handoff_read_tokens 未配置或为零时关闭。第一次只返回目录，续读限同一版本和当前批准片段，按 UTF-8 字节保守估计。更换连接重新核验，失效后先查当前授权目录。仅开发专库显式配置测试上限。
- 只在隔离树验证，未接主副模型真实派发。回退先停领取，核实未知效果并保留来源、回答、已提交动作、文件目录和账务。旧进程无法按原参数领取新版 DM。禁止回写历史迁移或重发。

## HS2-MW1 · MW-04 一次决策与任务受理

在 `main` 根目录按 [MW-04 报告](docs/reports/HS2-MW-04.md) 设置 WSL 离线环境。使用本机 Go 1.27.5 与 PG18 隔离专库，按顺序执行。history32 核验原 32 份迁移和清单，在原库上由支持多来源合同的客户写入控制回执，再并发升级至 33，比较回执摘要。

```bash
bash tests/pg.sh plans go test -race -count=1 -v -run '^(TestTaskAction.*|TestDM|TestFrameInterruption|TestFrameRestart|TestFrameAct|TestPlanAmend|TestPlanControls|TestPlanConcurrent|TestPlanCapacity)$' ./...
bash tests/pg.sh history32 go test -race -count=1 -v -run '^(TestTaskActionReceipt|TestPlanControls|TestTaskStopScope)$' ./tests/live
git diff --check
```

- 开发域以当前客户授权 task.action 开启原生 TaskAction@1。通过一次主模型请求接收 task_description、actions 和 reply。纯聊天仍可公开分段。动作回执不符时仅公开服务端核实的结果。免发依据取受信授权快照中的 reply_policy=on_completion，失败仍通知。原附件交付、审批、改稿与控件路径保留。
- 本地新工作仍须命中 task.work 的 work_hash、task.plan、已授权的步骤与现有异步执行器。仅用于既有算术实证。其他 Bot 候选取同一授权里的 delegate_bots 和当前归属，尚无真实消费者时明确返回不可用。没有外发、实调或生产开关变更。
- 客户加急调用 `POST /api/tasks/{id}/totop`，沿用登录、同源、Idempotency-Key 与 `{"version":1,"expected_revision":1}`，示例版本应替换为实际任务修订。需 task.plan、task.totop 和当前工作权限。回执含 task_id、revision、queue_generation、adjusted、status 和 waiting_reason。加急只影响当前代次。领取后不继承。原控件与聊天共用服务端操作。
- 回退先冻结新领和派发，保留原回执和待核费用，核对后只允许前向修正。未提交，未变更 Web，V2-09 人工待验不变。

## V2-10 设备身份与沙箱执行

在 `main` 根目录按 MW-04 的 WSL 环境设置工具路径。固定本机 Go 1.27.5、PG 18.7、GOTOOLCHAIN=local、GOPROXY=off、GOFLAGS=-mod=readonly。每行独占一个专库。不要设置实调开关，下面的检查不使用外部模型。完整命令和缺项见 [工程报告](docs/reports/V2-10.md)。

```bash
bash tests/pg.sh go test -v -count=1 -run '^TestT1703$/^device_core$' ./...
bash tests/pg.sh history33 go test -race -v -count=1 -run '^TestT1703$/^device_core$' ./...
bash tests/pg.sh go test -race -v -count=1 -run '^TestT1601$/^(config|mtls|restart|server_cli)$' ./...
```

设备登记仅面向专库明确授予 device.manage 的受控开发端。沿用客户 HTTPS 登录、Origin、写入幂等键及 version=1。GET /api/devices 查本人设备。POST 同路径传 capabilities，限 view 和 control。另一登录会话须属于同一用户。在 /api/devices/{id}/tickets 提交 purpose 和当前 control_epoch，分别核对 device.view 或 device.control。登记会话在 /redeem 提交同一用途、代次和一次性 ticket。短票 30 秒到期，观看不取得控制。控制方归还或撤销时在 /control 传 control_epoch 和 action（handback 或 revoke）。控制权变化后旧代次失效。只验设备登记、签票与兑换，未接屏幕、输入或 Skydive。〔本行后半据 V2-10 代码与测试补写〕

同一个构建产物通过 `hisuda host --config deploy/host.toml` 在独立受限身份下运行。该开发配置只允许回环，端口 0 由系统分配，启动行给出实际地址与本次 boot_id。Host 专属 HISUDA_HOST_CERT、HISUDA_HOST_KEY、HISUDA_HOST_SERVER_CA、HISUDA_HOST_CUBE_CA 分别指向本次身份的证书、私钥、Server 信任根和 Cube 网关信任根。与 Server 分开保管，禁止复用旧身份。按 tests/live/t16_01_test.go 核对双向 TLS、作用域、过期与重启后旧许可拒绝。〔本行后半据 V2-10 代码与测试补写〕

Server 侧单独运行 `hisuda serve --config PATH --check-host`，使用 HISUDA_PROBE_CERT、HISUDA_PROBE_KEY、HISUDA_PROBE_HOST_CA 所指的专用证书、Ed25519 私钥和信任根。PATH 为独立 TOML，字段含 tenant、resource、policy_epoch、generation、dispatch_generation、address、boot_id、effect_id 和 operation_key。address 使用本次实际 IP 与端口，代次和范围与 Host 保持一致。配置上限 4096 字节，拒绝未知字段。探针只查健康状态，不开放客户监听或创建用户任务。同键重放被拒，未知结果先查证。实际节点限制见 [V2-10 报告](docs/reports/V2-10.md)。〔本行后半据 V2-10 代码与测试补写〕

### 本机 WSL2 专用测试节点

只供本机 Ubuntu-24.04 的 hs210 环境使用。前提为已验的 v0.9.0 包、专用 XFS、KVM、TLS 网关和无头模板 `hisuda-headless-4141e08`。不需要额外虚拟机。证书有效期见本机证书，过期即停。不要加载原 probe.env 或旧管理授权。先在工作树根目录的 PowerShell 启动一次性会话。

```powershell
wsl.exe -d Ubuntu-24.04 -u root -- bash tests/hs210-session.sh start
```

**启动异常**　本机多次发生 Cubelet 初启挂载命名空间失败，未解决。启动非零先停测试，保留当次 /run 会话。仅当确认启动前库存为零、未发任何变更请求、Cubelet 未在运行、专属挂载和依赖服务正常、失败仅限 Cubelet 启动时，可用同一会话单独执行 `wsl.exe -d Ubuntu-24.04 -u root -- systemctl start hs210.target`，再运行 `wsl.exe -d Ubuntu-24.04 -u root -- /opt/hisuda-v210/check-inventory` 并核对模板。禁止遇到业务超时套用此方法重建实例。

核实 NODES_SCANNED 1/1、SANDBOX_COUNT 0、指定模板 READY。回到工作树根目录的普通 WSL 会话，沿用 MW-04 报告本机工具链路径，逐行独占运行。env 只给路径和端点，切勿输出文件内容。无节点时不能用无匹配、跳过或单独文件服务测试作通过证据。

```bash
(
  set -euo pipefail
  export GOTOOLCHAIN=local GOPROXY=off GOFLAGS=-mod=readonly
  unset HISUDA_LIVE HISUDA_OPENAI_TEST_KEY PREDICTION_LIVE PREDICTION_CASE WEB_SESSION HISUDA_DEV_TOOLS HISUDA_WEB_ROOT HISUDA_FILE_VOLUME
  unset GIT_DIR GIT_WORK_TREE
  test "$(git branch --show-current)" = main
  test "$(go env GOVERSION)" = go1.27.5
  source <(bash tests/hs210-session.sh env)
  bash tests/pg.sh go test -race -v -count=1 -run '^TestT0805$' ./tests/live
  bash tests/pg.sh history33 go test -v -count=1 -run '^TestT1703$/^device_core$' ./...
  bash tests/pg.sh go test -v -count=1 -run '^TestT1601$' ./...
  bash tests/pg.sh reentry go test -race -v -count=1 -run '^TestT1003$' ./tests/live
  bash tests/pg.sh go test -v -count=1 -run '^TestT1602$' ./...
  bash tests/pg.sh go test -v -count=1 -run '^TestT1604$' ./...
  bash tests/pg.sh plans go test -v -count=1 -run '^TestT1502$/^file_access$' ./...
  bash tests/pg.sh go test -v -count=1 -run '^TestT1605$/^box_exec_files$' ./...
  git diff --check
)
```

完成后在工作树根目录 PowerShell 运行 `wsl.exe -d Ubuntu-24.04 -u root -- bash tests/hs210-session.sh stop`。脚本先确认零实例，再停专属单元、检查 34430–34432 和 XFS、删除本轮临时身份。库存异常时先按原操作查证，禁止盲重建或抹除状态。

### 设备和 Box 的受限调用

原只读 Host 不配 `HISUDA_HOST_BOX_DIR`。本机专库由测试装配单租户节点，给 Host 独立私有目录、`HISUDA_HOST_BOX_MANAGEMENT`、`HISUDA_HOST_BOX_DATA`、`HISUDA_HOST_BOX_TEMPLATE` 和两项临时凭据文件路径 `HISUDA_HOST_BOX_KEY`、`HISUDA_HOST_BOX_INIT`。管理端口 34431，数据端口 34432，健康端口 34430。Host 的租户、策略、启动代次和证书须与签发方相符。普通客户 Server 仅装配签发身份、`HISUDA_BOX_ENDPOINT`、`HISUDA_BOX_BOOT`、`HISUDA_BOX_MODE=headless` 和私有 `HISUDA_FILE_VOLUME`。关闭入口不影响历史文件读取。Host 状态与本次独立身份须一起保留到查证和回收完毕。

客户使用原 HTTPS 会话、Origin 和 Idempotency-Key。在 `POST /api/boxes` 提交版本 1、bot_id 和 action，获 202 后只按 `GET /api/boxes/{effect_id}` 查结果。open 只接受 1000 毫核、1024 MiB 的无头规格。其余动作需 box_id 与 generation。connect、probe、destroy 控制生命周期。shell、pty、input、resize、poll、kill 操作原句柄。mount 按 version_id、sha256、相对 path 和可选 task_id 装入只读副本，save 走原卷上传、扫描和提交，单次 1 MiB。按工作区内的授权隔离 Bot，文件失效后不再发放该代读写权。未知效果保留占用，不能用新键重试。回退以 `HISUDA_BOX_MODE=drain` 禁新执行，保留原操作核实、poll、kill、destroy。详见 [V2-10](docs/reports/V2-10.md)。

## V2-11 信息查询、文档与群聊

在 `main` 根目录复验，固定 Go 1.27.5、GOTOOLCHAIN=local、GOPROXY=off。按上节配置 WSL2 路径、Git 变量及隔离 PG，每次只用一个新专库。测试不需要外部模型授权。按 [逐卡证据和限制](docs/reports/V2-11.md) 检查子项及退出码。

```bash
# 仅允许无凭据公开只读访问时使用。第二个开关指定本机已有的回环 CONNECT 出口。
HISUDA_TEST_PUBLIC_READ=1 HISUDA_TEST_LOCAL_CONNECT=1 bash tests/pg.sh go test -v -count=1 -run '^TestT2201$' ./...
# 单独按上节为办公件启动和核验新节点会话。仅子进程使用本轮授权路径。
(
  set -euo pipefail
  source <(bash tests/hs210-session.sh env)
  bash tests/pg.sh go test -v -count=1 -run '^TestT2202$' ./...
)
# 核对零实例并按上节停止专用节点。以下两项无需节点。
bash tests/pg.sh go test -v -count=1 -run '^TestT1201$' ./...
bash tests/pg.sh go test -v -count=1 -run '^TestT1202$' ./...
git diff --check
```

公开读只支持白名单站点，跳过 public_read 时不能算通过。行情及比价当前仅测样本。办公件限内置模板和已授权的无头 Box，下载后打开验证独立记录。没有接到真实副模型的部分保持关闭。

仅在开发专库用显式授权复验。Bot 生命周期走 POST `/api/bots/{id}/lifecycle`，操作包含 version、expected_revision 和 action。主位允许 PATCH `/api/account` 显式清空。个人群通过 POST `/api/groups` 提交 version、title、bots，最多六名且受已有 Bot 配额约束。消息沿用 `/api/rooms/{id}/messages`，mentions 可给成员 ID 数组，反应走同房间 reactions 的显式 active。写入均带原身份、Origin 和 Idempotency-Key。第二名真人与外来 Bot 禁止加入。用户没有新的界面验收项。

回退先停新增工作入口、收回新群发言权限，查询已受理任务与未知效果。保留原会话、正式文件和旧消息读取，禁止按猜测重发、重做或重扣费。数据库只向前迁移至 43。

## V2-12 子代理、委派与自动化

只在 `main` 和隔离 hisuda_test 库复验。见 [分卡证据和阻塞](docs/reports/V2-12.md)。Windows 和 WSL 的 HTTPS 用例共用 localhost 8000，串行执行。沿用上文 WSL2 的 Go 1.27.5、PG 18.7 与 Git 工作树设置。在工作树根目录逐行运行，脚本每次创建独立专库，不使用 live 模式。

```bash
export GOTOOLCHAIN=local GOPROXY=off GOFLAGS=-mod=readonly
HISUDA_TEST_PUBLIC_READ=1 HISUDA_TEST_LOCAL_CONNECT=1 bash tests/pg.sh go test -v -count=1 -run '^TestT1101$' ./...
bash tests/pg.sh go test -v -count=1 -run '^TestT1102$' ./...
bash tests/pg.sh go test -v -count=1 -run '^TestT1203$' ./...
bash tests/pg.sh go test -v -count=1 -run '^TestT1801$' ./...
bash tests/pg.sh go test -race -v -count=1 -run '^TestChildNoReceipt$' ./...
bash tests/pg.sh go test -race -v -count=1 -run '^TestChildExpiredReceipt$' ./...
bash tests/pg.sh go test -race -v -count=1 -run '^TestChildDeadline$' ./...
bash tests/pg.sh history53 go test -race -v -count=1 -run '^TestT1203$' ./...
bash tests/pg.sh history54 go test -v -count=1 -run '^TestChat(Experience|TextBoundary)$' ./tests/live
bash tests/pg.sh history55 go test -race -v -count=1 -run '^Test(RecipientDM|ChatExperience|ChatTextBoundary)$' ./tests/live
bash tests/pg.sh go test -race -v -count=1 -run '^(TestTaskAction.*|TestTaskStopScope|TestTaskContext.*|TestPlanAmend|TestPlanCapacity|TestPlanControls)$' ./...
bash tests/pg.sh go test -race -v -count=1 -run '^(TestT1201|TestT1202)$' ./...
bash tests/pg.sh go test -race -v -count=1 -run '^TestChildStopRace$' ./tests/live
bash tests/pg.sh go test -v -count=1 -run '^TestChildObservation$' ./tests/live
bash tests/pg.sh go test -v -count=1 -run '^TestChildBurst$' ./tests/live
git diff --check
```

逐项看目标包的 RUN、PASS、SKIP。Goose 56 已通过四条指定命令，授权限隔离开发库，外部放行仍受限。未知调用保留争议额度，三个回执测试及并发停止测试分别建库。TestChildDeadline 等待真实的 45 秒模型期限，响应由本地受控模型提供。

- 聊天主模型沿 TaskAction 直接派本 Bot 或指定受权目标。须新授权 task.action、task.work、task.plan、task.child 和 files.task，并核对输入摘要、交付证据、读取预算及前台预留。详见 tests/live/t11_01_test.go 的专库设置。工作者沿 run.pick 用独立会话读取受权 context.jsonl，按绑定原文的 work_delivery 选择原文、纯文本、结论或已授权文件加摘要。公开读限独立授权的 page，专库复验用不带身份的 127.0.0.1 回环 CONNECT 10808，需 Xvfb、xauth、xmessage、xwininfo。截图只捕获专用测试显示器。分项另需 task.parts 及绑定原文的 work_parts.goal、count，限 2–8 份独立工作。新根可按专用授权 work_tokens 设置共享总量，最多 32768，默认 4096，不增加费用上限。没有给聊天模型挂工作工具。
- 同根含首位在内，默认活跃上限 3，首启上限 8。root_workers、root_starts、bot_workers、account_workers 可收紧。work_parts.nested 表示首位等待孙代，replace_empty 只替换可证明为空的失败分项。SteerChild 仅送修订索引。巡检需 task.inspect，child.stall_timeout_seconds 默认 900 秒。停止另需 task.inspect.stop、匹配的 inspection_stop.failure_key 和至少两次连续失败证据。用户、控件与巡检共用 app.request_cancel。
- 连续文字派活须在隔离库新授 task.chat_text，chat_room 绑定主 Bot 本人私聊。该范围与逐条 work_hash、共享文件、工具取证互斥。可另授 dm.history 读本会话授权内已发布问答，work_tokens 限制根预算。私聊里确认方案时，本 Bot 工作侧获得主模型本次简述和本轮原文。跨 Bot 只发获准分工及本条原文，结果回到原会话。chat_parts 仅在 task.parts 和预先批准的 goal 同时满足时按指定 count 分配。测试参见 tests/live/t12_03_test.go。
- 同一账户私聊的 start 携带 target_bot_id 时，服务端按本次 task.delegate、task.accept、delegate_goal 和 delegate_bots 核权。仅当新授的单私聊文字范围不含固定 delegate_goal 时允许主模型提出新的单跳目标。逐跳检查 delegate_route 中的 bot、version、assignment、accept、available。最多三跳，原 Bot 和祖先不可重入。只有接收方可另用独立工作会话认领。普通来信需 peer.send 和 peer.receive，peer 绑定收件人、配置版本、原文、类型和优先级，只能由授权工作侧转交。ack 静默，明确授权的 receive_capability 问询仅回一次接收能力，不接受任务。见 tests/live/t12_03_test.go。只在测试库以新身份配置，禁止沿用旧授权。
- 本人单私聊另授 task.reply_dm 时，主模型在 start 里用 target_bot_id 点名，并选择 delivery。recipient_dm 表示由接收搭档从自己的默认私聊发给本人，origin 或历史省略值表示回原对话。两种方式各只交付一次。须同时在 chat_bots 与 delegate_bots 内，配置该搭档的一跳 delegate_route 或按 Bot ID 索引的 delegate_routes。禁止自报房间，撤权不改投。私聊单项文字可显式授 text_output=1536，要求 work_tokens 至少 8192，受原成本预留上限约束。长度不足不重试。
- 聊天里普通单项不显示任务框，保留审批、暂停恢复和异常提示。多项工作在首句后显示，分项取真实状态。免发和历史审批沿用原消息关联。本轮 UI 待用户预览。
- 规则使用同源客户 POST `/api/automations`，携带 Idempotency-Key、version=1、bot、input、timezone、schedule、sources、start、end、budget、count、misfire、overlap、mode。input 绑定已授权、已答且未执行动作的私聊原文。要求 automation.run、与版本匹配的工作授权及规则预算。支持 IANA 时区、每日 `m h * * *` 或 `@every 60s` 一类 1 分钟至 24 小时的整数秒间隔，纯渠道可留空。开始结束为 Unix 秒，最多 31 天、100 次、8 个不同来源，按 OR 命中。misfire 可取 skip、coalesce、catch_up，重叠可取 skip、queue、replace。off、observe、auto 分开核权。reproduction 必须带单项授权引用，目前缺隔离执行器，只留拒绝记录。
- 停用使用同源客户 POST `/api/automations/{id}/disable`，带版本、revision 及幂等键。独立签名端 POST `/api/webhooks/automation`，仅收 application/json 的 rule、revision、source、id、timestamp 和原始正文的 Ed25519 十六进制 X-Signature。不得夹带登录态。签名测试只用即时生成的测试身份和本次证书，未连接外部厂商。
- 仅专库管理者可在回退时执行 `UPDATE run.worker_gate SET draining=true WHERE singleton`。先冻结新领取，保留控制和查证通道，按事件、代次、原 Effect 和账务逐笔核对。在途未知不重放。不得降库、启用样例兜底或将工作交还主模型。

## V2-13 权益与首次体验

2026-12-17，`codex/v2-10` 的在途组合，Goose 59。详见 [逐卡证据、缺项与回退](docs/reports/V2-13.md)。仅 T20.01 的价格权益门有本地实现和命中测试，真实主副模型费用缺证，仍为 partial。T12.02 未整卡通过，T24.01 不开放。T24.02 另缺核心短信、T13.01 整卡、行情和正式文档交付。没有新的六选一页面或欢迎消息。保留 V2-12 的待验 UI。

在工作树根目录沿用上文的 WSL2 Git 变量和本机 Go 1.27.5、PG 18.7 路径。串行执行，每条都用新专库，不用 live、不启动外部节点。查看 `=== RUN` 和末级 `PASS`，脚本自检、旁包或空匹配均不得计为目标通过。

```bash
export GOTOOLCHAIN=local GOPROXY=off GOFLAGS=-mod=readonly
unset HISUDA_LIVE HISUDA_OPENAI_TEST_KEY WEB_SESSION PREDICTION_LIVE PREDICTION_CASE HISUDA_DEV_TOOLS HISUDA_WEB_ROOT HISUDA_FILE_VOLUME
bash tests/pg.sh go test -v -count=1 -run '^TestT2001$/^pricing_entitlements$' ./...
bash tests/pg.sh go test -v -count=1 -run '^TestT2401$' ./...
bash tests/pg.sh go test -v -count=1 -run '^TestT2402$' ./...
git diff --check
```

T20.01 的 20 个末级用例实际通过，两个 T24 命令均为零匹配。可用 `bash tests/pg.sh history56 go test -race -v -count=1 -run '^TestT2001$/^pricing_entitlements$' ./...` 核对旧回执。保留 1–59，运行时只使用完整迁移链，勿单独停在 57 或 58。

- 登录后在开发专库读 `GET /api/catalog/plans?region=TW`、`GET /api/billing/entitlements`、`GET /api/billing/quotas`。TW 仅是测试地区。缺少发布记录时目录为空，未绑定套餐或无计量基础时没有可用模式。原开发合同按原边界读取。不在页面查询时发放套餐、启动陪伴窗口或调用模型。
- `POST /api/skydive/sessions` 仅接拒绝预检。版本白名单默认关闭。未接通独立路由和设备，所有路径均不创建高级会话。普通观看票只证明开发设备授权。
- 原任务私有快照在存在暂存时返回 `changes`。`POST /api/tasks/{id}/changes` 由同一本人会话授权，携操作键及 `version=1`、`source_id`、`expected_revision=1`、`action=withdraw` 或 `apply`。采纳须恢复工作额度并重新核对原消息、授权、要求版本与未决效果。人工暂停或审批不自动解除。
- 回退先停止领取、派发及新增操作。原键核账，未知项继续冻结。只允许在原有效授权内切换到有证据且不扩权的历史权益快照。回退生成新授予记录，不改旧账，不降库，不重发、重做或重扣。不得复用之前的实调或设备授权。

### V2-12 与 V2-13 补测记录（Goose 62）

2026-12-17，沿用同一工作树。V2-12 的子代理、同账号委派和自动化保留原验收范围。主模型可在本人单私聊授权的单跳路线中读取可选分工和可用标记，仍由主模型选择。接单与副模型领取继续核对版本、预算和并发。个人群增加付款人通知、私聊先行和浏览器界面。UI_REVIEW_PENDING，见 [V2-12 续验](docs/reports/V2-12.md#goose-62-委派与群聊续验)。

以下在工作树根目录按上文设置 WSL2 和 Go。每行独立建库，串行运行。仅第一行开启无身份的固定公开源读取。测试前确认本机回环 CONNECT 可用，禁止带会话或用户资料。未启用该开关时不计页面实证。

```bash
HISUDA_TEST_PUBLIC_READ=1 HISUDA_TEST_LOCAL_CONNECT=1 bash tests/pg.sh go test -v -count=1 -run '^TestT1101$' ./...
bash tests/pg.sh go test -v -count=1 -run '^TestT1102$' ./...
bash tests/pg.sh go test -v -count=1 -run '^TestT1203$' ./...
bash tests/pg.sh go test -v -count=1 -run '^TestT1801$' ./...
bash tests/pg.sh go test -v -count=1 -run '^TestT1202$' ./...
bash tests/pg.sh history61 go test -race -v -count=1 -run '^TestT1202$' ./...
bash tests/pg.sh history59 go test -race -v -count=1 -run '^TestT2001$/^pricing_entitlements$' ./...
```

- 本人受权群入口在聊天列表顶部。群组图标仅在已获 group.chat 及所需个人权限后显示。GET `/api/groups` 查询本人可见群和最近 32 条本人通知。建群、发送、点赞沿用原站内 HTTPS 事务，授权外成员、他人和超限请求仍被拒绝。群聊不会用私聊陪伴额度。
- 浏览器自动化先在 Windows 运行 `npm --prefix web run build -- --emptyOutDir=false`。WSL2 执行 `WEB_REAL=0 WEB_SESSION=groups bash tests/pg.sh go test -v -count=1 -run '^TestT1202$/^browser$' ./tests/live`。按上文 T09.03 注入本轮隔离浏览器测试资料，运行 `npm --prefix web run test:e2e -- --grep '@T12.02'`。核实该轮 live.test 的 PID、工作目录和端口后发送 TERM，等待群内发布计数与专库自检。该模式仅验浏览器，不能替代六个服务端子项。
- 迁移仅追加至 62。不要停在 60，其通知表的强制行级策略由 61 补齐。费用仍为本机合成输入。首次体验两张卡仍未获依赖放行，报告见 [V2-13 续验](docs/reports/V2-13.md#goose-62-权益与前置复测)。

### 同级群聊与接收状态（Goose 63）

本轮替代 62 的独立群聊入口。列表上方的群图标仅用于建群。群与私聊同列，点开共用消息区。已授权的搭档可在本人单条私聊中根据明确指令提议建群。顺序不同的同一成员集合打开原群。已读须有本条输入的主模型成功回执，群内表示至少一位搭档已处理。证据及回退见 [T12.02 续验](docs/reports/V2-12.md#goose-63-同级群聊与接收状态)。

```sh
bash tests/pg.sh go test -v -count=1 -run '^TestT1202$' ./...
bash tests/pg.sh history62 go test -race -v -count=1 -run '^TestT1202$' ./...
WEB_REAL=0 WEB_SESSION=groups bash tests/pg.sh go test -v -count=1 -run '^TestT1202$/^browser$' ./tests/live
```

浏览器按上文使用 Windows 构建 `npm --prefix web run build -- --emptyOutDir=false` 和本轮临时身份，执行 `npm --prefix web run test:e2e -- --grep '@T12.02'`。最后核实本次进程后结束服务并检查群内计数。手工体验另用 `WEB_REAL=0 WEB_SESSION=groups-preview bash tests/pg.sh go test -timeout 35m -v -count=1 -run '^TestT1202$/^preview$' ./tests/live`，30 分钟内有效，不计入自动化结果。受控预览可在阿澄私聊输入“帮我和小舟建一个群，叫周末出发”。模型使用测试数据，其他措辞可能只收到普通回复。

### 群内提及与气泡表情（Goose 64）

现行预览方式取代上一节的 groups-preview。群内 @ 弹出成员菜单，右键或长按搭档消息贴表情，再点角标取消。Bot 也可以只贴表情。由主模型判断，发送和接收走原房间与消息 ID。详见 [64 复验及调用记录](docs/reports/V2-12.md#goose-64-群内提及与气泡表情)。

离线回归使用 `bash tests/pg.sh history63 go test -race -v -count=1 -run '^TestT1202$' ./...`。非付费浏览器测试沿用上节 groups 和 @T12.02，须同时检查实际发送内容和服务端计数。此模式仅按序提供自动化协议结果，不用于人工试聊。

OpenAI 交互窗口仅在本次明确授权下运行。用受限父管道将开发凭据只注入对应子进程。入口为 `WEB_REAL=1 WEB_SESSION=groups-live bash tests/pg.sh live T12.02 go test -timeout=35m -v -count=1 -run '^TestT1202$/^preview$' ./tests/live`。仅授权本轮新建的本机隔离账号，最长 30 分钟。人工发送会产生真实费用，结束后按原流程关闭本次服务与临时库。禁止沿用旧身份、自动重试待核请求或把测试输入当成交互回复。

### 私聊指示群发与头像反馈（Goose 66）

2026-12-17 本机预览使用迁移 1–66。新建个人测试身份，模型使用 OpenAI `gpt-6.3-astra`、`low`。内部工具、工作、摘要和巡检指令为英文，保留中文界面、用户原话与群名。旧迁移仅供历史校验。

- 新预览有阿澄、小舟和小满。与小舟私聊，说明要和阿澄一起建群、先等确认，再单独确认。可以让小舟到刚建的群问好，或者点明已有群的完整群名。只有 `group.post`、`group.chat` 等当前授权齐全、同一真人拥有且小舟在群内时才提供群发候选。仅合成测试账号启用这条授权。未开私聊历史时，不能从前文补成员。
- 入群后可输入 @ 选人。普通问候无需自动接力，需要讨论时仍受原轮次和消息上限约束。接收前显示“发送中”，只有发布回执确认后才显示“已发到群聊”。群发不额外生成私聊答复。
- 在搭档的消息上右键或长按贴表情，换选会替换，再选同一个可取消。头像短暂显示三点再做表情。减少动态时直接显示静态表情，照片保持静态。贴表情不触发推理。Bot 是否主动给消息点赞由当轮主模型决定。

本机 Go 1.27.5，`GOTOOLCHAIN=local`、`GOPROXY=off`。在根目录分别运行 `bash tests/pg.sh history65 go test -race -v -count=1 -run '^TestT1202$' ./...` 和 `npm --prefix web run build -- --emptyOutDir=false`。受控 Chrome 沿用上节隔离流程，选择 `@T12.02`。付费复验只在新授权下运行，详情见 [聊天复验记录](docs/reports/V2-12.md#goose-66-私聊指示群发与头像反馈)。

退回前先停新派发和计费，查清在途效果。关闭新增群发授权后不得自动改发私聊。保留回执、历史数据和已应用迁移，不重放消息。UI_REVIEW_PENDING。

### 群成员管理（Goose 67）

2026-12-17 预览反馈。新建授权的本人个人群支持以下操作。界面入口为群聊顶部的群名，桌面和窄屏相同。

- 选择“添加”纳入本账号可用搭档，选择“移出”后确认。成员变化会同步群头像和 @ 列表。保留 1 到 6 位搭档。
- 在群里可以直接说“@阿澄 把小舟也拉进来”或“@阿澄 把小舟移出本群”。一次明确指定一位名字唯一的搭档。主模型决定是否执行。管理工具没有移除整个群的权限。
- “移除群聊”需要本人再次确认。群归档后从列表移除，原记录留存于数据库，没有恢复入口。搭档和私聊保留。同一成员以后重新建群不会重开已归档历史。
- 群变更需要当前 `group.manage`、群聊等授权和本人白名单。群内仍在处理消息、工作或有未知效果时先核实状态。请求未确认先查原群，不自动重发。预览身份退出即回收。

用 `bash tests/pg.sh history66 go test -race -v -count=1 -run '^TestT1202$' ./...` 回归，构建与 Chrome 测试沿用前节流程。授权下的合成群实测与回退见 [群成员管理复验](docs/reports/V2-12.md#goose-67-群成员管理)。

## 私聊管理已有群（Goose 69）

使用本轮新建的个人测试账号，在群成员阿澄的私聊里发“把小舟拉到项目讨论群吧”。收到“已将小舟加入群聊「项目讨论」。”后打开原群，点顶部群名或输入 @ 查看成员。试问“先别把小舟移出项目讨论群，他还在群里吗？”应保持成员不变。明确说“把小舟移出项目讨论群吧”后再看原群。

一次写清一个现有群的完整名称和一位其他搭档的唯一名称。本人群、受托搭档已在群里、当前 `group.manage` 等授权和白名单有效时才提供管理动作。主模型判断是否执行。回执只在私聊显示，不转发私聊或自动另建群。整群移除仍需本人在群设置确认。结果不明先查成员和原始回执，勿重复发指令。

用 `bash tests/pg.sh history67 go test -race -v -count=1 -run '^TestT1202$' ./...` 从 67 升级回归。新库使用迁移 1–69。详见 [私聊管理复验](docs/reports/V2-12.md#goose-69-私聊管理已有群)。

## 群成员接续操作与群标识（Goose 72）

当前使用迁移 1–72。个人群里各搭档管理成员的权限相同，无需另找管理员。按发言顺序处理，前一位选择 Pass，下一位仍可操作。某位搭档完成变更或提出确认后，本轮结束。每次明确一个对象。仍需本账号当前群管理授权、名单和成员版本有效。移除整个群聊保留本人手动确认。

- 试发“谁把阿澄拉进来”，在加人回执后紧接着发“算了，给他踢出去”。主模型根据同群刚加入的搭档理解“他”。如果搭档明确问过是否移出，可以紧接着答“要的给他踢出去”。隔轮、跨群、引用消息或失效授权不会沿用这个对象。
- 去实际发言的搭档私聊，问“你刚跟我说的上句话是什么”“是在哪个群中说的”“请给我刚才那个群的完整群 ID”。群名用于展示，稳定的房间 ID 用于识别，包括同名群。可见范围只限本账号授权内的对话。历史中出现群 ID 不授予操作权。
- 用 `bash tests/pg.sh history69 go test -race -v -count=1 -run '^TestT1202$' ./...` 复验。见 [群聊复验记录](docs/reports/V2-12.md#goose-72-群成员接续操作与群标识)。

2026-12-18 个人群聊预览已验收通过（UI_APPROVED）。本次补充了成员变更和让位的英文指令，按用户确认直接通过。群聊回归 17/17，含首次拉人和移出当前发言者时只发一条回执。修正后使用受控模型与隔离库，未重新实调。见 [人工验收记录](docs/reports/V2-12.md#个人群聊预览人工验收)。

## 个人群聊开发分支

2026-12-18，基于 `bc13c37`，使用 Goose 1–72。**个人群聊预览已通过人工验收（UI_APPROVED）。** 该分支按授权包含构建和运行所需的待验依赖，保留各项原验收状态。下方历史记录截至基线。

- 私聊和个人群聊在同一会话列表。支持提及、消息接收状态、原消息表情和成员管理。主模型在单一 Go RunAgent 中判断意图，群名和稳定的群 ID 用于区分对话。
- 预览中出现过首次拉人被拒、移人时两位搭档答复矛盾。已调整主模型的英文工具指令，受权时执行，无法执行自身移除时静默让位。服务端核对授权和成员版本后发布回执。用户确认修改后直接验收，修改后以受控模型回归，未再次付费实调。
- T12.02 整卡及 T20.01 价格权益仍为 partial。T24.01、T24.02 仍为 blocked，首次体验六项交付未验。未验证真实多人渠道、设备画面、正式账单、核心短信或完整上下文。分支用于开发和复验，未部署。

### 分支复验

在独立导出的代码上使用 Go 1.27.5、`GOTOOLCHAIN=local`、`GOPROXY=off`、隔离 PostgreSQL 18.7 以及本机前端依赖。下列命令均退出 0。脚本自检不计入卡片结果。

| 验证命令 | 结果 |
| --- | --- |
| `go build -mod=readonly ./...`、`go vet ./...`、`go test -count=1 ./internal/runtime ./internal/runtime/providers` | Windows 与 Linux 通过 |
| `npm --prefix web run build` | 通过，lucide-react 的 use client 指令有打包警告 |
| `bash tests/pg.sh go test -race -v -count=1 -run '^TestT1202$' ./...` | 17/17，含成员变更、消息回执、授权撤销和接续操作 |
| `bash tests/pg.sh go test -v -count=1 -run '^TestT2001$/^pricing_entitlements$' ./...` | 23/23，含群额度、伪造、降级和撤权 |
| `WEB_SESSION=groups WEB_REAL=0 bash tests/pg.sh go test -v -count=1 -run '^TestT1202$/^browser$' ./tests/live`，配合隔离测试会话运行 `npm --prefix web run test:e2e -- --grep '@T12.02'` | Chrome 1/1，含窄屏、提及、表情和群设置，服务端发布数量检查通过 |

回退前停止新派发和计费，按原操作键核对未知结果及费用，保留历史迁移和回执。仅切回已验且不扩权的权益版本，禁止重复发送、执行或扣费。

## V2-14 技能目录与未通过的依赖（Goose 74）

2026-12-18 台北，停在 V2-14。[逐卡证据与回退](docs/reports/V2-14.md)。本批仅 T14.01 在本机开发域命中通过。T13.01 已有 Qwen 近 64K、动态前缀和真实缓存计量、OpenAI 五笔请求和开发结算。整小时恢复与供应商账单仍缺，T13.02、T13.03、T13.04、T18.02 阻塞。未启用长期资料、AutoDream、主动兴趣私聊或静默复现。普通交办的完成后回复、审批与原键查证保持原行为。前序个人群聊 UI_APPROVED 仍有效，无新 UI。

仅在受权专库使用完整的 1–74。沿用上文 V2-04 的 WSL2 Go 1.27.5 和 PG18.7 路径、V2-09 的 Git 工作树变量。每行单独使用新库。核对实际 RUN、PASS、SKIP。脚本自检 TestT0601 不计卡通过。四项缺测试的命令会返回 0，报告单列。

```bash
export GOTOOLCHAIN=local GOPROXY=off GOFLAGS=-mod=readonly
unset HISUDA_LIVE HISUDA_OPENAI_TEST_KEY WEB_SESSION WEB_REAL PREDICTION_LIVE PREDICTION_CASE HISUDA_DEV_TOOLS HISUDA_WEB_ROOT HISUDA_FILE_VOLUME HISUDA_TEST_PUBLIC_READ HISUDA_TEST_LOCAL_CONNECT
bash tests/pg.sh go test -v -count=1 -run '^TestT1302$' ./...
bash tests/pg.sh go test -v -count=1 -run '^TestT1303$' ./...
bash tests/pg.sh go test -v -count=1 -run '^TestT1401$' ./...
bash tests/pg.sh go test -v -count=1 -run '^TestT1304$' ./...
bash tests/pg.sh go test -v -count=1 -run '^TestT1802$' ./...
bash tests/pg.sh history72 go test -race -v -count=1 -run '^TestT1401$' ./...
bash tests/pg.sh history73 go test -race -v -count=1 -run '^TestT1401$' ./...
bash tests/pg.sh go test -race -v -count=1 -run '^TestApprovalUnknownReplay$' ./...
git diff --check
```

### T14.01 开发域合同

使用当前客户 Cookie、同源请求和原服务端授权。POST 需要 JSON、版本 `version=1` 和唯一 `Idempotency-Key`。服务端从授权取得当前 Bot。读取需 `skills.read`，写需 `skills.manage`，导出同时检查两者。普通注册不发放这些授权。

- GET `/api/skills` 返回当前可见短索引，`more` 表示截断。预算取 `skill_tokens`（默认 2048）、工作预算 `work_tokens` 的四分之一（缺省按 8192 计算）和 4096 中的最小值，按 JSON 字节保守计，最多 16 条。POST `/api/skills/discover` 带 `name` 可精确检索。先执行禁止名单 `skill_denied`，未指定版本时按 Bot、本人、受管公共包解析。同层冲突看 `ambiguous`，须指定 ID。项目未开放。
- POST `/api/skills` 带 `scope`（bot 或 user）、`name`、`description`、`license`、`body` 创建停用的说明。POST `/api/skills/{id}/versions` 带 `expected_revision` 和后三项追加不可变版本。POST `/api/skills/{id}/actions` 带 `action`、`expected_revision`、`number`。可用 enable、disable、rollback、delete、export、load_skill、read_skill_resource。最后一项另传 `path`，例如内置 review-notes 的 `references/checklist.txt`。正文上限 3072 字节。导出只含本人获准的说明与元数据。
- 工作侧沿既有单条私聊和精确输入授权，在原有工作权限上另需 `skills.read`、`information.read.skill`。受信授权将 `work_read.kind` 设为 `skill`，`target` 取已选版本的 `pin`，仅需资源时指定 `resource`。不得让模型或前端自行写授权。换版不改已绑定工作，停用、删除使旧 pin 失效。主模型不获得业务工具，子会话只读本次任务材料。
- POST `/api/skills/validate` 的 `package` 是 base64 ZIP，校验后丢弃。只验简短的 SKILL.md 单行 name、description、license 和正文，许可限 MIT、Apache-2.0、CC0-1.0、private。资源限 references 或 assets 下的 .md、.txt，拒绝链接、脚本和额外属性。最多 16 个文件，单件 16 KiB，压缩前后各限 64 KiB，展开比不超过 32。未导入、挂载或执行用户包。

回退先停新增事件、领取和付费派发。停用相关技能或撤销本次工作授权，保留原操作键、版本、删除代次、历史和账务。已过期审批不得消费，已发未知项只核原键，禁止重发、重做、重扣或回退数据库。只用已验且不扩权的版本。尚无可单独提交的前序完整基线。

### V2-14 的 T13.01 本机补证

用户明确选用本机已加载的 Qwen3.8 27B UD 时，按前述 WSL2 离线测试环境逐行分库运行。只通过回环端口 1234 接入 `qwen3.8-27b`，启用测试前核对已加载实例至少有 65536 上下文。关闭测试进程即退出，不切换产品模型。未设置变量时保留原有受控测试。不得同时开启 live 或把本轮线上许可用于后续复跑。

```bash
HISUDA_TEST_T1301_QWEN=loopback bash tests/pg.sh go test -v -count=1 -race -run '^TestT1301$' ./...
HISUDA_TEST_T1301_QWEN=loopback bash tests/pg.sh go test -v -count=1 -race -run '^TestT1301Local$' ./...
HISUDA_TEST_T1301_QWEN=archives bash tests/pg.sh go test -race -timeout=32m -v -count=1 -run '^TestWindowReentry$' ./tests/live
HISUDA_TEST_T1301_QWEN=loopback bash tests/pg.sh go test -race -timeout=32m -v -count=1 -run '^TestWindowReentry$' ./tests/live
```

第一项检查私聊授权、归档及模拟计费。第二项检查模型接口近 64K、动态块和前缀。第三项仅归档调用 Qwen。第四项把前台 200 条闲聊和一次更正也交给 Qwen，逐条核来源后才批准。用 `correction` 模式可单独定位更正与压缩。后三种重入模式均固定计划、算术提案和最终交付回执，核查 202 条原始输入、重启、审批和一次实际算术执行。专库本机模型回执统一带 `fixture-qwen-`，开发计价不能替代供应商账单。详见[本机与线上补证](docs/reports/V2-14.md#追加核证--t1301-本机-qwen-与-openai)。

## V2-15 模型、登录与多人隔离

### V2-15 补做隔离复验

2026-12-18，当前 Goose 77。T08.03 的首轮受限实测记录保留，本次不重做。以下三项**开发与隔离测试通过，待前置补齐后正式放行**。详细证据见 [补做记录](docs/reports/V2-15.md#v2-15-补做记录)。

在包含本批在途成果的工作树根目录使用上文 WSL2 的本机 Go 1.27.5 和 PostgreSQL 18.7 环境。每条命令建立独立测试库。只用合成数据、回环 HTTP 和模拟身份断言。复验不需要外部凭据。

```bash
export GOTOOLCHAIN=local GOPROXY=off GOFLAGS=-mod=readonly
unset HISUDA_LIVE HISUDA_OPENAI_TEST_KEY HISUDA_DEV_TOOLS HISUDA_TEST_T1301_QWEN WEB_SESSION WEB_REAL
bash tests/pg.sh go test -v -count=1 -run '^TestT2204$/^model_protocols$' ./...
bash tests/pg.sh go test -v -count=1 -run '^TestT2204$/^additional_identity_channels$' ./...
bash tests/pg.sh go test -v -count=1 -run '^TestT1204$' ./...
bash tests/pg.sh go test -race -count=1 -v -run '^Test(T2204|T1204)$' ./...
bash tests/pg.sh history74 true
git diff --check
```

- `providers.NewIsolatedProtocols` 只接受明确的回环地址和逐用途配置，沿用 ModelInterface 与原派发许可。Skydive 专用观测和额度不供普通请求使用，外部高级入口仍拒绝。
- `Database.TestChannels`、`Database.TestSharedRooms` 不接受 TOML 配置。隔离测试通过 `/api/auth/links/start`、`/api/auth/links/finish` 和 `/api/shared-rooms` 验证。原密码登录及已有撤权保留。共享房间只接收本次受权文本，成员变化后旧回复不得发布。原房主在 `GET /api/account/room-history/{room}?after=0` 分页读取切换前原文，单页至多 100 条。
- 尚缺 T13.01 长时实证、真实核心短信与第三方渠道、T12.02 整卡及外部验收。先停新派发，保留待核请求与预留，关闭未验入口。不得通过旧账号、其他模型或私人 Main 补发。此次无 UI 改动。

### V2-15 首轮记录（补做前，以下实调授权已结束）

2026-12-18，Goose 74。见 [本批报告](docs/reports/V2-15.md)。本轮仅 T08.03 的受限开发域通过。新增 `hisuda chat --config deploy/dev.toml --sdk --stream`。该入口发送真实请求，需要有效的开发库、独立授权及受限凭据。去掉 `--stream` 使用同步文本。未加 `--sdk` 的原命令与 `serve` 保留既有传输。新开关不能用于无数据库模式，不能带入开发用乘法工具，不会因失败切换供应商。仅验证一个开发价卡型号。主、副、巡检档案分别配置，未指定的角色不可借用其他档案。

本机已准备 Go 1.27.5、PG 18.7 与官方 openai-go/v3 v3.111.0 模块缓存。沿上文 WSL2 的 PATH、LD_LIBRARY_PATH 与 Git 环境，在工作树根目录执行。每条使用独立临时专库，下列命令均不调用付费模型。

```bash
export GOTOOLCHAIN=local GOPROXY=off GOFLAGS=-mod=readonly
unset HISUDA_LIVE HISUDA_OPENAI_TEST_KEY HISUDA_DEV_TOOLS HISUDA_TEST_T1301_QWEN WEB_SESSION WEB_REAL
go mod verify
bash tests/pg.sh go test -v -count=1 -run '^TestT0803$' ./...
bash tests/pg.sh go test -race -v -count=1 -run '^TestSDKSession$' ./internal/runtime/providers
bash tests/pg.sh go test -race -v -count=1 -run '^TestSDKRoles$' ./tests/live
bash tests/pg.sh go test -race -v -count=1 -run '^TestTaskActionReceipt$' ./tests/live
```

第一项专项验证 SDK 合同和预留后撤掉凭据的拒绝路径。第二项用受控 HTTP 回执核对三轮最终请求，第三项验证获准私聊、工作者会话和分账，第四项覆盖同时改稿与委派。真实调用仅在本批授权下执行过一次，费用与请求号见报告。复测须重新取得明确额度。不要把受控回执、指定命令无匹配或未配置的渠道计为通过。

切换传输前先停止新派发，保留在途操作、账本和回执。未知状态仅用原请求号核账，禁止改用另一条路径重发。T22.04 两门及 T12.04 继续关闭，保持个人群边界。

## V2-16 远端工具与第三方应用隔离复验

2026-12-18，Goose 87。见 [V2-16 报告](docs/reports/V2-16.md)。T14.02 两个真实受控 MCP 协议节点已验。T14.03、T14.04、T22.03 开发与隔离测试通过，待前置补齐后正式放行。仅测试档案允许本轮隔离回环，未配置时关闭。没有真实账户或发信、邀请、发消息、提交授权。前序文件 UI 待验状态不变。

本机 Go 1.27.5，预备已核校验和的模块缓存、PG 18.7 与仓库原有隔离测试环境。在 WSL 工作树根目录逐条运行。使用独立回环网络，无需提供外部密钥。确认目标名称实际 PASS，出现 SKIP、零匹配或包装脚本非零均不能算通过。

```bash
export GOTOOLCHAIN=local GOPROXY=off GOFLAGS=-mod=readonly
go mod verify
bash tests/pg.sh go test -v -count=1 -run '^TestT1402$' ./...
bash tests/pg.sh go test -v -count=1 -run '^TestT1403$' ./...
bash tests/pg.sh go test -v -count=1 -run '^TestT1404$' ./...
bash tests/pg.sh go test -v -count=1 -run '^TestT2203$' ./...
bash tests/pg.sh go test -race -v -count=1 -run '^Test(T1402|T1403|T1404|T2203)$' ./...
bash tests/pg.sh history77
git diff --check
```

主模型直接派活，只有工作侧使用获准业务工具。授权、交互、审稿和核查沿 `/api/apps/connections`。按连接查 `/api/apps/{id}/tools` 或探测 `/api/apps/{id}/test` 只重新发现。回退先置 `RemoteConfig.Stopped`，保持服务与原档案用于撤权、取消、状态和原键核查。不得重放未决写入。未开放生产、付费工具或 Box stdio。

## V2-17 技能资源脚本与快照

2026-12-18，Goose 95。四卡隔离执行记录、R17、回退与未验范围见 [V2-17 报告](docs/reports/V2-17.md)。沿用单 Go RunAgent。用户包和脚本开发与隔离测试通过，待前置补齐后正式放行。没有新增 UI 签收或外部授权。

- 用原上传流程提交 `application/vnd.hisuda.skill+zip`，扫描后向 `POST /api/skills/import` 提交 `version=1`、`scope`、`version_id` 和 `sha256`。更新补 `skill_id` 与 `expected_revision`。新版本需单独启用。引用按文档、版本和数据代次固定。原 `read_skill_resource` 仅开放文本相对路径，`export` 返回原 ZIP 的 Base64。`/validate` 仍为临时纯文本检查。
- `/api/boxes` 沿用已有 Bot、逻辑 Box、代次及幂等键。仅限开发专库授权的工作档案。`skill_trial` 与 `skill_run` 指定 `path` 为批准的 pin、`sha256` 为技能内容哈希，用户包还需 `version_id`。限定标准库 Python 3、`scripts/run.py` 和本轮授权。`stdio` 使用固定只读示例，`input` 为 1–32 个小写英文字母。隔离取消测试另给 `cancel_after_ms=600`。
- `hold` 绑定正在等待的 `task_id`。`pause`、`resume` 按实态确认。`snapshot` 产生 fs-only 引用，`clone`、`fork`、`restore` 以回执 `version_id` 和 `sha256` 指定检查点。个人域每次派生一个离线分支。`restart` 停写刷盘后冷替换，`force_restart` 不等写者完成，可能丢失未落盘内容。`reset` 清空实例，保留共享存储。没有跨节点恢复、完整内存副本或多实例并行授权。

按 [本机 WSL2 专用测试节点](#本机-wsl2-专用测试节点) 启动全新会话，确认单节点零库存和 `hisuda-headless-4141e08 READY`。仅在 `main` 仓库根目录执行。脚本对 PG 端口、HTTPS 服务和测试节点独占，逐条新建专库。每次核对目标 RUN/PASS、没有 SKIP 且脚本执行到末尾。原脚本的 `live` 模式不适用。

```bash
set -euo pipefail
export PATH="$HOME/.local/share/hisuda/v2-01/go/bin:$HOME/b16/pg/usr/lib/postgresql/18/bin:$PATH"
export LD_LIBRARY_PATH="$HOME/b16/pg/usr/lib/x86_64-linux-gnu" GOTOOLCHAIN=local GOPROXY=off GOFLAGS=-mod=readonly WEB_REAL=0
unset HISUDA_LIVE HISUDA_OPENAI_TEST_KEY PREDICTION_LIVE PREDICTION_CASE WEB_SESSION HISUDA_DEV_TOOLS HISUDA_WEB_ROOT HISUDA_FILE_VOLUME
unset GIT_DIR GIT_WORK_TREE
test "$(git branch --show-current)" = main
test "$(go env GOVERSION)" = go1.27.5
source <(bash tests/hs210-session.sh env)
bash tests/pg.sh go test -v -count=1 -run '^TestT1502$/^skill_resources$' ./...
bash tests/pg.sh go test -v -count=1 -run '^TestT1605$/^skill_scripts$' ./...
bash tests/pg.sh go test -v -count=1 -run '^TestT1605$/^stdio$' ./...
bash tests/pg.sh go test -v -count=1 -run '^TestT1603$' ./...
git diff --check
bash tests/pg.sh history87
```

结束前对照专库回执和节点库存。零实例不等于零快照。仅回收本轮无引用的隔离样本，保留恢复证据。按上文执行 `hs210-session.sh stop`。遇到中断先切 `HISUDA_BOX_MODE=drain` 关闭新派发，包括挂载、恢复和重建。先核实原 Effect 与 provider，再回收，不重试未知操作。管理面 resume 曾报 500 而实际已经恢复，不能据此重发。不要覆盖共享文件、清空 Host 日志、降库或沿用旧授权。

## V2-18 云桌面与示范隔离复验

停在 V2-18。沿用 V2-17 的工作树、指定私有 PG 18、Go 1.27.5、隔离 hs210 节点和一次性身份。先核对模板、1/1 容量和无在途实例。只由本轮专用启动会话提供操作凭据，不复制旧授权。不要把真实网站、密码、个人文件或付费模型接入靶场。

在工作树根目录用 Windows PowerShell 运行 `npm --prefix web run build`。Web 依赖沿用锁文件，新增 noVNC。Chrome 自动复验使用本机 Chrome、Node 和项目 Playwright，只向专库刚创建的临时身份开放。预览放在仓库外的 `%LOCALAPPDATA%\HiSuda\V2-18`，需用户签收。

在 README 前序配置的 Ubuntu 24.04 WSL 环境使用本机工具。需要 KVM、JWM、TigerVNC、xkbcomp、DejaVu、X11 开发库、gcc 和受控 ffmpeg。组装脚本在用户私有 `~/hs218` 下载并解包所需 Ubuntu 包，校验测试编码器的 SHA-256，不安装系统服务。实验模板仅限个人离线桌面，禁止分发或用于非受控媒体。两种测试模型由本机免密回环服务 127.0.0.1:1234 提供，工作模型 qwen4-35b-a3b 使用 chat/completions，Skydive 的 qwen3.8-27b 单独使用 responses。服务不可用时测试应失败，不借主模型通道。

```bash
export GOTOOLCHAIN=local GOPROXY=off GOFLAGS=-mod=readonly WEB_REAL=0
unset HISUDA_LIVE HISUDA_OPENAI_TEST_KEY PREDICTION_LIVE WEB_SESSION
test "$(go env GOVERSION)" = go1.27.5
source <(bash tests/hs210-session.sh env)
bash tests/desktop.sh
export HISUDA_TEST_DESKTOP="$HOME/hs218/desktop.tgz"
HISUDA_T1701_WEB=chrome bash tests/pg.sh go test -v -count=1 -run '^TestT1701$' ./...
bash tests/pg.sh go test -v -count=1 -run '^TestT1702$' ./...
bash tests/pg.sh go test -v -count=1 -run '^TestT1705$' ./...
bash tests/pg.sh go test -v -count=1 -run '^TestT1707$' ./...
# 独立新样本，不要对效果未知的原任务再次执行
HISUDA_T1707_BENCH=x11 bash tests/pg.sh go test -v -count=1 -run '^TestT1707$' ./...
HISUDA_T1707_TARGET=x11 bash tests/pg.sh go test -v -count=1 -run '^TestT1707$' ./...
npm --prefix web run build
git diff --check
```

最后两条在 Windows 工作树根目录执行。动态目标每个独立专库一轮，先预热一轮再五轮，按 Guest 单调时钟计时。原始数据、失败记录、依赖门、待验设备和关闭顺序见 [V2-18](docs/reports/V2-18.md)。只在清点到本轮实例、保留及未知效果均已处理后，按原流程停止本次 hs210 会话。禁止在共享实例或现网运行脚本。

### V2-18 私聊操作云电脑

1. 在获授权的私聊发送“打开 Chrome，点击搜索框并输入 hello”。主模型判断意图后直接派发，任务卡显示连接、查看、键鼠动作和核对结果。无需预先开机、手填任务号或打开 Skydive。
2. 在搭档详情查看「搭档的电脑」状态及缩略图。点击进入 noVNC 大窗，右上角可全屏。默认「仅观看」。点击「取得控制权」会中断机器人，切回「仅观看」归还。归还后旧动作不会重放。右上角可立即停止。中断后请先核对页面和任务回执。
3. 更多选项中可进入登录保护，人工控制时可录制示范。保护期间不取模型帧、不录制。不要使用真实密码或个人资料。Skydive 仅在独立授权任务和价卡均可用时手动开启，普通任务不消耗该会话。云电脑保持断网，输入 hello 后不提交搜索。
4. 本地测试默认不外调。正式通道关闭。工作视觉路由只识别环境指定的 `HISUDA_COMPUTER_MODEL=hy4-flash` 和独立注入的 `HISUDA_HUNYUAN_WORK_KEY`。主模型沿用仓库既有私聊配置。工作身份需要 `app.computer_grant` 中列出的独立授权、与工作凭据一致的 `computer_account` 指纹、个人云电脑权益及可用工作预算。已休眠实例还需具备生命周期权限。无权或工作接口缺失时不得改用 Skydive。混元主模型手测适配、通道和测试身份均未作为默认配置保留。

普通工作限定本次原始私聊、账户唯一设备、当前控制代次和最新帧，至多 15 次推理，最后一轮留给核对回报。每次获取新画面后再决定一步。旧帧只会被拒绝。输入效果未知时保留 pending，核对原请求前不重复派发。

沿用上节环境与专库。构建机还需 localedef、zh_CN 和 zh_TW 语言源、xterm 的 terminfo。脚本按固定 SHA-256 校验 Google Chrome Stable 159.0.8154.112 的官方 amd64 deb，在构建机解包。可提前缓存到 ~/hs218/chrome/google-chrome-stable_159.0.8154.112-1_amd64.deb。需 GTK 3、libX11-xcb、NSS、GLib 的已编译 schema 及 ldd 所需库。XTerm、Xfe、图标、语言包和中文字体来自 Ubuntu 包。Guest 以非特权用户和全新配置运行 Chrome，依赖用户命名空间，不关闭浏览器沙箱。旧 Host 的 72 MiB 限制不适用新版包。先重新构建，测试使用本批 Host 与同版本包。可设置 HISUDA_DESKTOP_OUT 另存，并把 HISUDA_TEST_DESKTOP 指向该文件。外层 Windows Chrome 通过 noVNC 访问 Guest。内层 Linux Chrome 可使用桌面显示的快捷键，测试检查真实 X11 的新标签页。普通云电脑界面随浏览器首选语言，自动启动的 Guest 使用账户 locale，支持简中、繁中和英文。断网时仅使用本地页面。

```bash
go test -v -count=1 -run '^TestComputer' ./internal/runtime
bash tests/pg.sh go test -v -count=1 -run '^TestComputerChild$' ./tests/live
bash tests/pg.sh go test -v -count=1 -run '^TestComputerTakeover$' ./tests/live
bash tests/pg.sh go test -v -count=1 -run '^TestComputerViewer$' ./tests/live
bash tests/pg.sh go test -v -count=1 -run '^TestDesktopApps$' ./...
HISUDA_TEST_DESKTOP_LANG=zh-TW bash tests/pg.sh go test -v -count=1 -run '^TestDesktopApps$' ./...
HISUDA_TEST_DESKTOP_LANG=en bash tests/pg.sh go test -v -count=1 -run '^TestDesktopApps$' ./...
bash tests/pg.sh go test -v -count=1 -run '^TestDesktopLinkedTask$' ./...
```

同一时刻只跑一个专库。四卡回归与新增检查结束后，按上节流程核对库存并停止节点。这些自动测试使用模拟的私聊与工作模型，无需腾讯凭据。TestComputerViewer 会在第一帧阻塞，验证接管中断。腾讯真实成功和失败样本见 [报告](docs/reports/V2-18.md) 及 [时序](docs/reports/V2-18-computer.jsonl)。旧临时授权不得复用。

### V2-18 Skydive 关键帧加速

先开授权的个人云电脑。在右上角更多菜单选择速度，确认只限当前离线桌面并开启加速，回到私聊发下一条桌面任务。授权等候 2 分钟，只绑定这条私聊、当前设备、代次、用户会话和授权版本。等候时不取模型帧。主模型仍需选择电脑任务，普通私聊不自动升级。执行时角标显示当前状态，菜单查看额度。连续视频与双向音频未开通。立即停止或取得控制权都会使原输入失效。见到预算不足或待核，请先核实当前结果。高风险批次整批拦截，只能拒绝或转人工，归还控制权不会续点。

一次最多 8 个独立低风险操作。可自动核验范围限受控 Linux Chrome 本地静态页面的原生控件。普通桌面工具仍走 `work`。开启批处理须专库权限、独立的 `desktop.sky`、价卡、白名单、`HISUDA_SKYDIVE=tencent:sky` 及单独的 `HISUDA_HUNYUAN_SKYDIVE_KEY` 引用。快速档另需 `HISUDA_SKYDIVE_FAST=isolated`，仅供隔离验证。不得在默认启动配置中打开。下列测试自行装配专库和模拟模型，使用真实 Guest 输入，无需外部凭据。旧 `local:sky` 仅用于独立观察回归。真实本地无思考试跑另见[报告](docs/reports/V2-18.md#关键帧批处理与本地模型)。

沿用前面的专库和 hs210 会话，逐条运行。测试包仅将新标签页指向独立 HTML。中断包另起一个只读观察进程，在实际勾选达到三项时发急停。两者均不得当普通桌面包发布。

```bash
export GOTOOLCHAIN=local GOPROXY=off
HISUDA_DESKTOP_OUT="$HOME/hs218/list.tgz" HISUDA_TEST_CHECKLIST=1 bash tests/desktop.sh
HISUDA_DESKTOP_OUT="$HOME/hs218/stop.tgz" HISUDA_TEST_CHECKLIST=1 HISUDA_TEST_STOP=3 bash tests/desktop.sh
run_skydive_check() {
  HISUDA_TEST_CHECKLIST=1 HISUDA_TEST_DESKTOP="$HOME/hs218/$1.tgz" bash tests/pg.sh go test -race -v -count=1 -run '^TestSkyBatch$' ./tests/live
}
HISUDA_TEST_IDLE=1 HISUDA_TEST_SKY_UI=1 run_skydive_check list
HISUDA_TEST_STOP=3 run_skydive_check stop
HISUDA_TEST_TAKE=1 run_skydive_check list
HISUDA_TEST_REVIEW=1 run_skydive_check list
HISUDA_TEST_SEGMENTS=2 run_skydive_check list
go test -race -count=1 ./internal/desktop ./internal/host ./internal/server ./internal/runtime/...
go vet ./...
```

测试用 `PROOF` 对照独立画面和 PG 结算。检查回执中每个按下、释放和核实时间，未发尾部时间必须为零。观察和执行重叠期间只投递最新变化帧。模型往返、首击至末击核实和会话总耗时分别统计。
