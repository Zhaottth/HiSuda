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
