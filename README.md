# hisuda

仅供本地开发。唯一命令入口是 `cmd/hisuda`。在仓库根目录用 PowerShell 运行，锁定本机 Go 1.27.5，不隐式下载工具链。

```powershell
$env:GOTOOLCHAIN = "local"
go version
go env GOOS GOARCH GOMOD
go mod verify
go build -mod=readonly ./cmd/hisuda
go run ./cmd/hisuda --help
.\hisuda.exe --version
go test -v -count=1 ./...
go vet ./...
```

帮助和版本返回 0，不读配置、密钥，不联网。参数无效时向标准错误输出用法，返回 2。仅依赖标准库，无 go.sum。Windows 上运行 `go test -race -count=1 ./...` 另需启用 cgo 和兼容的 C 编译器。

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
