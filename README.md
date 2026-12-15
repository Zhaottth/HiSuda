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
- 整卡 pass。补充检查 go test -race -count=1 ./... 首次退出 1，因本机 CGO_ENABLED=0 且缺 C 编译器，未运行竞态测试。临时 LLVM-MinGW 发行包下载中，补测另记。
