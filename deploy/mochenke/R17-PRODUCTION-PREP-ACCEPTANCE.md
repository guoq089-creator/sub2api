# 墨尘AI r17 生产部署前最终检查报告

检查时间：2026-12-09（Asia/Shanghai）

## 结论

r17 候选镜像已安全传输到生产 Docker 存储，镜像 ID 和后端二进制 SHA-256 与 staging 验收版本完全一致。

生产仍完全由 r16 提供服务。r17 候选容器未启动，生产流量未切换，未执行数据库迁移，未修改支付配置，未重启任何生产业务容器。

在管理员明确批准后，具备进入首次 r16 → r17 蓝绿切换的条件。

## 生产现状

- 网站：`https://mochenke.cc`
- 当前版本：`0.2.27-mochenke-r14-model-allowlist`
- 当前镜像：`mochenke/sub2api:0.2.27-mochenke-r16-home-compact`
- r16 镜像 ID：`sha256:f34b5d1bb60b2bb152c6d8886aa8584532861294054b6538640f0f7e625b5057`
- r16 容器：running、healthy，已持续运行约 7 小时
- `/health`：HTTP 200
- 支付开关：关闭
- PostgreSQL、Redis、staging、New API：正常
- 当前没有 r17 容器

## 磁盘

镜像载入前：

- 剩余：558,931,968 字节，约 533 MiB
- 使用率：95%

镜像载入后：

- 剩余：约 340 MiB
- 使用率：97%
- 高于部署门禁要求的 256 MiB

当前方案不需要扩容。后续不得在生产服务器构建镜像或清理现有 r12-r16、数据库、备份和回滚材料。

## 独立备份与恢复

最新加密备份：

- 文件：`sub2api-backup-20261209-022448.tar.gz.gpg`
- SHA-256：`6b3635902e39e7c7a4d7bb9d9fd61efa580b8b567ad03d238a68d3ed9a317307`
- 已同步至与生产服务器分离的本机独立存储
- 当前共保留 7 份加密备份
- 加密文件总大小：3,200,225 字节

恢复演练结果：

- 备份 SHA-256：通过
- 内部 manifest：通过
- 恢复至一次性 PostgreSQL：通过
- `schema_migrations`：308
- r16 在恢复库上启动：通过
- r17 迁移运行器和 standby 启动：通过
- 用户、余额、订单、卡密、API Key、支付 Provider、支付审计、设置记录前后不变

最新恢复证据 SHA-256：

```text
3013255d6f8a3438cfee80c5d490444a0d4a8b1061df23a3b3d2fb4af714d4bb
```

## 镜像传输与完整性

传输方式：

- 不在生产执行 BuildKit
- 不在生产存放长期 tar 文件
- 压缩镜像归档为 49,477,583 字节
- 分成 12 个 4 MiB 块传输
- 每个块单独 SHA-256 校验
- 合并后再次校验整个归档
- 归档校验通过后执行 `docker load`
- 临时分块和归档在载入成功后删除

镜像：

- 标签：`mochenke/sub2api:0.2.27-mochenke-r17-safe-release`
- 镜像 ID：`sha256:85438ec3d39085c3d4b3200c3d7d81797037bce529a3eb8014143c7a10a23c93`
- 平台：linux/amd64
- 大小：194,106,541 字节
- 入口：`/app/docker-entrypoint.sh`
- 默认命令：`/app/sub2api`
- 健康检查：存在

生产镜像内二进制：

```text
3cb979053bf3d9f0714373d3f83f63c4a57c1c670ea0694b3eb183586df5a2b6  /app/sub2api
```

该 SHA-256 与 staging 验收二进制完全一致。

镜像归档 SHA-256：

```text
6cc792a57b07fa8ea67cb7f1c24a19f98e8559f314a055fd81b504223055ab11
```

## 生产蓝绿配置

候选 Compose 文件：

```text
/root/mochenke-r17-deploy/docker-compose.r17-candidate.yml
```

只读解析验证结果：

- 只发布 `127.0.0.1:18082:8080`
- 容器名：`mochenke-r17-candidate`
- 网络：现有 `root_sub2api-network`
- 数据挂载：独立候选数据副本 `/root/mochenke-r17-deploy/candidate-data:/app/data:rw`
- 实例角色：`standby`
- 跳过数据库迁移：`true`
- 共享后台任务：`false`
- 在线更新：`false`
- 一次性任务提升：启用
- restart policy：`no`
- 不依赖重建 PostgreSQL 或 Redis

## Nginx 检查

当前生产 Nginx 仍是单实例：

```text
proxy_pass http://127.0.0.1:8080;
```

当前 Nginx 配置 SHA-256：

```text
6588721f87faaa0a41877b9c6f193f1142c0aae94afde3a329e450d32d369149
```

该哈希与部署前备份完全一致，证明本轮没有修改生产流量配置。

已准备：

- upstream 模板
- 可切换 Nginx 配置
- 自动恢复脚本
- 配置前备份

已通过隔离的 `nginx -t` 检查，未执行 reload，未切换 upstream。

## 数据库兼容性

- 生产 `schema_migrations`：308
- r17 相对 r16 没有新增 SQL 迁移
- 生产只读兼容探针：通过
- 最新生产快照恢复库上 r16/r17 兼容测试：通过
- 未在生产执行 `--migrate-only`
- 未修改生产表结构

## 后台任务隔离

staging 已验证：

- standby 启动时不执行迁移
- standby 不执行邮件、价格同步、定时测试、渠道探测、告警和财务任务
- 后台任务通过一次性令牌提升
- 提升状态持久化
- 未提升和已提升实例均能正常关闭

生产候选 Compose 已配置相同角色隔离参数，但候选尚未启动。

## 首次切换方案

1. 生成新的加密 PostgreSQL 备份并同步到独立存储。
2. 验证备份 SHA-256 和恢复能力。
3. 检查磁盘不低于 256 MiB。
4. 核对 r16、r17 镜像 ID 和 r17 二进制 SHA-256。
5. 运行数据库兼容探针。
6. 启动 r17 standby 到 `127.0.0.1:18082`。
7. 验证 r17 健康、首页、登录、模型广场和后台任务待启动状态。
8. 保持 r16 继续在 8080 服务。
9. 经管理员批准后，将 Nginx upstream 指向 18082。
10. 连续检查公网 `/health`、首页、登录和模型广场。
11. soak 通过后停止 r16 容器。
12. 提升 r17 后台任务。
13. 再次执行公网、数据库和容器健康检查。

## 自动回退方案

触发条件：

- r17 unhealthy、退出或崩溃
- `/health` 非 200
- 首页、登录或模型广场失败
- Nginx 配置检查失败
- 切换后公网请求异常

回退顺序：

1. 启动 r16 容器。
2. 等待 r16 healthy。
3. Nginx upstream 原子恢复至 8080。
4. 验证旧站公网核心接口。
5. 停止失败的 r17 容器。
6. 保留 r17 镜像、容器和日志。
7. 发送切换失败和自动回退邮件。

## 尚未执行

- 未启动 r17
- 未切换 Nginx
- 未 reload Nginx
- 未停止或重启 r16
- 未执行生产数据库迁移
- 未修改支付配置
- 未删除任何镜像、数据或回滚资源

## 最终判断

具备安全切换的技术条件，但必须等待管理员明确批准。

当前磁盘安全余量约 340 MiB，不属于宽裕状态。切换过程中必须保持监控，禁止生产构建、拉取镜像、执行 Docker prune 或任何额外大文件写入。
