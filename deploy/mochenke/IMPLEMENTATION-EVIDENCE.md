# Mochenke 安全更新机制实施证据

记录时间：2026-12-09（Asia/Shanghai）

## 当前生产基线

- 生产站：`https://mochenke.cc`
- 运行镜像：`mochenke/sub2api:0.2.27-mochenke-r16-home-compact`
- 镜像 ID：`sha256:f34b5d1bb60b2bb152c6d8886aa8584532861294054b6538640f0f7e625b5057`
- 运行容器：`sub2api`，healthy
- 支付开关：`false`
- 商城首页浏览器验收：正常显示“墨尘AI”“一个平台，接入你需要的 AI 能力”和 53 个可选模型
- PostgreSQL、Redis、staging、New API：运行正常
- 本轮生产部署：未执行

磁盘低风险清理前：

- 根分区剩余：440,881,152 字节，约 420 MiB，使用率 96%

仅执行：

```text
apt-get clean
journalctl --vacuum-time=30d
```

结果：

- 实际释放：128,172,032 字节，约 122.2 MiB
- 清理后剩余：569,053,184 字节，约 543 MiB，使用率 94%
- 未删除 Docker 镜像、容器、卷、数据库、备份或业务日志

## 安全更新保护

已实现：

- 墨尘定制版本识别，后台在线更新、回退、重启接口均返回 `409 MANAGED_RELEASE_UPDATE_REQUIRED`
- `Dockerfile` 和候选镜像默认设置 `MOCHENKE_MANAGED_RELEASE=true`、`MOCHENKE_IN_APP_UPDATE=false`
- standby 实例默认跳过数据库迁移
- standby 实例启动时排队全部共享后台任务，不执行邮件、定时测试、价格同步、监控、告警、备份和财务任务
- 一次性令牌保护的后台任务提升接口
- 后台任务提升状态写入持久化文件，候选进程重启后不会退回未提升状态
- 内部发布接口绕过 SPA 前端回退中间件
- 管理员版本菜单明确显示“墨尘安全发布模式”，不再展示在线更新和在线回退入口

## 候选构建

Linux amd64 二进制：

- 文件：`backend/sub2api-0.2.27-mochenke-r17-safe-release-linux-amd64`
- 大小：128,004,256 字节
- SHA-256：

```text
3CB979053BF3D9F0714373D3F83F63C4A57C1C670EA0694B3EB183586DF5A2B6
```

本地候选镜像：

- 标签：`mochenke/sub2api:0.2.27-mochenke-r17-safe-release`
- 镜像 ID：

```text
sha256:85438ec3d39085c3d4b3200c3d7d81797037bce529a3eb8014143c7a10a23c93
```

- 平台：linux/amd64
- 大小：194,106,541 字节，约 185.1 MiB
- 入口：`/app/docker-entrypoint.sh`
- 默认命令：`/app/sub2api`
- 健康检查：`wget http://localhost:${SERVER_PORT:-8080}/health`

镜像内二进制 SHA-256 与本地文件完全一致。

## 自动化与模拟结果

Go 定向测试：

```text
ok internal/deployment
ok internal/service
ok internal/handler/admin
ok internal/server
ok internal/web
```

Go Vet：

```text
internal/deployment
internal/service
internal/handler/admin
internal/server
cmd/server
```

全部通过。

前端：

- Vitest：397 个测试文件、3,288 项测试全部通过
- TypeScript：`vue-tsc -b` 通过
- i18n 完整性：3 项通过
- Vite 生产构建：通过

发布控制器单元测试：

- 有效 manifest：通过
- 可变镜像标签拒绝：通过
- 破坏性或未证明兼容性的迁移拒绝：通过
- 无 SHA-256 的数据库备份拒绝：通过

真实 Docker 蓝绿模拟：

```text
PASS healthy candidate switched GREEN
PASS HTTP 500 candidate was rejected without changing traffic
PASS failed switched candidate automatically restored BLUE
SIMULATION PASSED
```

候选产品镜像隔离启动：

```text
PASS active image migrated a fresh database, served homepage, payment=false
PASS unpromoted standby shut down cleanly without shared workers
PASS standby skipped migrations, passed health checks, and promoted workers on demand
PASS promoted standby shut down cleanly
```

## 当前限制

- 本轮没有修改生产 Nginx、Compose、数据库或容器。
- 当前生产仍运行 r16，尚未进入安全基线版本。
- 首次切换前必须把候选镜像安全传到生产、创建新的加密数据库备份、完成 staging 证据，并取得部署批准。
- r16 本身尚不支持 standby 任务隔离，所以首次切换应作为一次性安全基线切换；完成后再更新才具备完整的双版本后台任务隔离能力。
