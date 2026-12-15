# PostgreSQL 18 基线

来源为 R3 6013ac0c6628edabc9c8f3cb9be2b5d7d684c23a 的迁移树 8e9f15dbf507bb64471312a4fa4b9ff2f709de5e。0001–0023、0025、0026 共 25 件。0024 和 0027 属于旧工作区未提交变更，未纳入。无旧数据桥接。只在独立参考集群按固定顺序逐件用单事务执行旧 DDL，未移植旧账本和数据。

以 `pg_dump -s -n app -n run --no-comments` 比较 PG18.7 两个空库。按对象类型、schema、名称拆分，排除 dump 会话 SET 与随机 restrict 行。00001 中两个 schema、34 表、95 普通约束、81 外键、33 个显式索引、34 个 RLS 开关原定义一致。另加开发租户唯一索引。保留四个保护 Main、不可变事实、成员修订、房间流的函数和九个触发器。排除旧领取与票据类型两个，旧执行、调度、产品写入、计费及其绑定函数 122 个、触发器 32 个。其租约、事件及账务合同必须在对应 Go 任务再审并验证，相关表对服务无写权。95 项策略保留 34 个属主策略，收紧两项开发读取。ACL 按当前最小职责重建（原 256 个对象授权块，现 10 个）。不导入账号或任何原业务记录。

发布文件为 LF UTF-8，制品与规范化目录 SHA-256 见 migrate.go。开发机以 SCRAM 新集群在 127.0.0.1 创建 hisuda_test，管理员仅执行 deploy/bootstrap.sql 和分角色配置随机密码。迁移子进程仅注入 HISUDA_MIGRATION_PASSWORD，运行身份按需分别使用 HISUDA_API_PASSWORD 和 HISUDA_RUNTIME_PASSWORD。先核实身份和目标，再在同一物理连接持互斥锁至关闭。DDL 按版本原子提交，空版本表或漂移时拒绝盲修。仅向前追加。

`bash tests/pg.sh` 在空闲端口 57362 建临时库运行迁移、重复、并发及低权检查，退出清理。`bash tests/pg.sh rollback` 专验缺权限。请在 Linux 非 root 使用 PG18、匹配 libpq、Go 1.27.5，GOTOOLCHAIN=local GOPROXY=off。首次按 go.sum 缓存依赖后离线运行。

00003_leases 在基线已有执行表上补根计数、短领取、准入、围栏、续期与释放。撤销旧连接写者。旧创建数非零时阻止自动推断。history 模式用 692d626 构建 v2 并经原低权路径写入含工具的历史，升级后逐序核对摘要。所有增量沿用迁移互斥、LF 制品及目录指纹。
