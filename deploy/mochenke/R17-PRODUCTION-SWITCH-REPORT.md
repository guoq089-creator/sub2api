# 墨尘AI r17 首次生产安全切换报告

完成时间：2026-12-09（Asia/Shanghai）

## 最终结论

r17 已完成首次生产蓝绿切换并通过公网、页面、API、数据库和后台任务验收。

当前：

- 公网由 r17 提供服务
- r17 running、healthy、RestartCount 0
- r16 已停止，但容器、镜像和部署材料完整保留
- 支付开关关闭
- 数据库迁移数仍为 308
- 公网 10 点时段观测到 HTTP 5xx：0

## 切换前门禁

- r16 healthy，RestartCount 0
- r17 standby healthy，RestartCount 0
- 磁盘约 340 MiB
- 可用内存约 1,020 MiB
- r17 镜像 ID：

```text
sha256:85438ec3d39085c3d4b3200c3d7d81797037bce529a3eb8014143c7a10a23c93
```

- r17 二进制 SHA-256：

```text
3cb979053bf3d9f0714373d3f83f63c4a57c1c670ea0694b3eb183586df5a2b6
```

- 原 Nginx 配置备份存在且与切换前配置哈希一致
- 自动回退脚本语法和旧 upstream 恢复路径已验证
- 数据库兼容探针通过

## 新加密备份

切换前重新生成：

- 文件：`sub2api-backup-20261209-095954.tar.gz.gpg`
- 大小：508,066 字节
- SHA-256：`166e229ed672d5dd584ca3197fc1ba7007b18be35f064d2e51dbbc5783f9612c`
- 已复制到独立存储
- 加密与内部 manifest 校验通过

恢复验证：

- 一次性 PostgreSQL 恢复成功
- r16 在恢复库启动成功
- r17 迁移运行器和 standby 启动成功
- `schema_migrations`：308
- 用户：7
- 支付订单：3
- 卡密：628
- 设置：293
- 用户余额合计：`0.90969360`
- 核心数据前后不变

恢复证据 SHA-256：

```text
58721e74fb57768045e13d2cc0e3bf6aa4d5234da96f30f17dd203ba85213051
```

## 首次最终切换与自动回退

第一次完成 Nginx 切换后，12 轮公网检查和真实浏览器验收均通过。

随后执行最终步骤时发现：

- r17 后台任务状态目录权限不足
- 任务提升标记无法持久化
- 最终控制器按门禁判定失败

自动恢复动作：

1. 重新启动 r16
2. 等待 r16 healthy
3. Nginx upstream 自动恢复至 8080
4. 执行 12 轮公网检查
5. 失败 r17 停止
6. 发送切换失败和自动回退邮件

自动恢复后：

- 公网 `/health` 正常
- 12 轮检查通过
- 公网 HTTP 5xx：0
- 公网版本恢复为 r16

需要如实说明的限制：

- 当前运行镜像在任务标记写入失败时，会先提升进程内后台任务再返回失败。
- 因此第一次失败回退过程中，r16 与 r17 曾短暂同时拥有后台任务，约 77 秒。
- 随后 r17 被停止，只保留 r16。
- 核心数据计数和余额与切换前备份一致：

```text
users=7
payment_orders=3
redeem_codes=628
settings=293
user_balance_sum=0.90969360
```

已在源码中修复该顺序问题：后续版本将先持久化提升标记，写入失败时不会启动后台任务。相关 Go 测试已通过。

## 第二次正式切换

修复 r17 独立运行目录权限后：

- r17 重新启动为 standby
- 容器内确认 `/run/mochenke-release` 可写
- Nginx 再次切换至 18082
- 12 轮公网核心检查通过
- 公网 HTTP 5xx：0
- 真实 Chromium 验收通过首页、登录页和模型广场

随后执行最终步骤：

1. 停止 r16
2. r17 继续提供公网服务
3. 持久化后台任务提升标记
4. 启动 r17 后台任务
5. 更新 r17 restart policy 为 `unless-stopped`
6. 执行 6 轮公网验收
7. 发送切换成功邮件

## 当前生产状态

r17：

- 容器：`mochenke-r17-candidate`
- 镜像：`mochenke/sub2api:0.2.27-mochenke-r17-safe-release`
- 状态：running、healthy
- RestartCount：0
- restart policy：unless-stopped
- 后台任务提升标记：存在
- 后台任务：已启动
- 任务提升令牌：完成后已从磁盘移除

r16：

- 容器：`sub2api`
- 状态：exited
- 容器未删除
- 镜像未删除
- RestartCount：0

Nginx：

```text
upstream mochenke_active {
    server 127.0.0.1:18082;
}
```

公网：

- 站点：墨尘AI
- 版本：`0.2.27`
- 首页：200
- 登录：200
- 模型广场：200
- `/health`：200
- 支付开关：false
- 商城首页：`builtin:commercial-storefront-v1`

## 数据与后台任务

- 数据库迁移数切换前后均为 308
- 未执行生产数据库迁移
- 未修改用户、余额、订单、卡密和支付配置
- r17 后台任务已提升
- EmailQueue 已实际启动 3 个 worker
- 10 点时段公网 5xx 为 0
- 未使用真实 API Key，未发起真实上游请求，未产生扣费

## 回滚资源

以下镜像全部保留：

- r12：`sha256:d2f2d2e8f2aa7f96cd70f567db36e5cb167a50fd076fcc12f05dbf7c57883cd7`
- r13：`sha256:bb9f676fbf595332277d1f556edd04fd2e3cb63ed39c0457993bea434960454d`
- r14：`sha256:68afcc4ebc8b2577bc4d2efa81d5115739d6babfa48f9392393dbb8843fe1f44`
- r15：`sha256:a979c29037e164c1255590951f8c8d01e557252f5135836a29f1990a34b22dd5`
- r16：`sha256:f34b5d1bb60b2bb152c6d8886aa8584532861294054b6538640f0f7e625b5057`
- r17：`sha256:85438ec3d39085c3d4b3200c3d7d81797037bce529a3eb8014143c7a10a23c93`

## 生产切换邮件

真实 Resend SMTP 邮件：

- 正式切换开始：`01a25a41-a2fc-73b3-93e5-79534eb2e963`
- 切换失败：`01a25a44-0008-75b9-89df-0fdb35a9f852`
- 自动回退：`01a25a45-2ef1-7238-a37a-dde98d9df59e`
- 第二次切换成功：`01a25a48-6742-7bf5-90af-364bc4a14603`

所有 SMTP 响应均为 250。

最终脱敏投递日志：

- `release-output/email-delivery-20261209-final.jsonl`
- 共 14 条投递记录
- SHA-256：`4b232bf649160aed1e524497214a91d324e9e22a80a4f6e4a17b03bf38f982d4`

## 剩余风险

- 当前运行 r17 镜像不含“先写标记再启动 worker”的源码修复；本次通过权限和启动前可写检查避免了问题。下一次构建必须包含该修复。
- 不能承诺绝对零停机；本次持续检查未观察到 5xx。
- 当前仅验证公开 API 和鉴权路由，没有使用真实 API Key 或真实上游请求。
- 磁盘剩余约 315 MiB，仍不宽裕。
- 18081 仍被旧支付宝沙箱捕获脚本占用，本次使用 18082，没有停止该遗留进程。

## 最终状态

r17 首次生产安全切换完成。线上客户当前由 r17 提供服务，r16 停止但可立即恢复。后续版本必须继续使用 staging、standby、公网验收、自动回退和人工批准流程。
