# 墨尘AI r17 生产候选验收报告

检查时间：2026-12-09（Asia/Shanghai）

## 结论

r17 standby 候选已在生产服务器启动并通过首页、登录页、模型广场、公开 API、数据库兼容和后台任务隔离验收。

r16 仍持续向客户提供服务。生产流量没有切换，Nginx 没有 reload，数据库没有迁移，r16 没有停止或重启。

当前可以暂停，等待管理员单独批准正式流量切换。

## 启动前资源

- 磁盘剩余：约 340 MiB
- 可用内存：约 1,020 MiB
- 系统负载：0.40
- r16：running、healthy，RestartCount 0
- r17 镜像：IDSHA256 `85438ec3d39085c3d4b3200c3d7d81797037bce529a3eb8014143c7a10a23c93`
- r17 二进制 SHA-256：`3cb979053bf3d9f0714373d3f83f63c4a57c1c670ea0694b3eb183586df5a2b6`
- 数据库迁移数启动前：308

## 候选实例

- 容器：`mochenke-r17-candidate`
- 容器 ID：`3465e224eafe7306091202648fbe40886df6489cffb9e272f0e63a10ae4b8cb3`
- 镜像：`mochenke/sub2api:0.2.27-mochenke-r17-safe-release`
- 状态：running、healthy
- RestartCount：0
- 端口：仅 `127.0.0.1:18082:8080`
- 容器角色：`standby`
- 数据库迁移：跳过
- 共享后台任务：关闭
- 在线更新：关闭
- 后台任务提升令牌：存在，权限 600
- 后台任务提升标记：不存在，说明尚未提升为工作实例

候选数据挂载使用：

```text
/root/mochenke-r17-deploy/candidate-data
```

这是生产数据目录的一次性独立可写副本，不直接写生产 `/root/data`。

首次尝试曾因候选数据目录只读触发“首次安装”保护。处理方式是复制独立数据目录，没有绕过首次安装保护，也没有让候选直接写生产数据。

## 运行资源

候选启动后：

- 磁盘剩余：约 318 MiB
- 可用内存：约 937 MiB
- r17 容器内存：约 35 MiB
- r16 内存：约 50 MiB
- PostgreSQL：约 99 MiB
- Redis：约 25 MiB
- 系统仍高于磁盘 256 MiB 门禁

## 页面和前端验收

真实 Chromium 渲染：

- `/home`：通过
  - 标题：Home - 墨尘AI
  - 可见“一个平台，接入你需要的 AI 能力”
  - 可见“实时模型目录”
- `/login`：通过
  - 标题：登录 - 墨尘AI
  - 登录界面可见
- `/model-plaza`：通过
  - 标题：模型广场 - 墨尘AI
  - 模型内容可见

## HTTP/API 验收

| 路径 | HTTP | 结果 |
| --- | --- | --- |
| `/health` | 200 | 通过 |
| `/home` | 200 | 通过 |
| `/login` | 200 | 通过 |
| `/api/v1/settings/public` | 200 | 通过 |
| `/api/v1/model-plaza` | 200 | 通过 |
| `/v1/models` 无 API Key | 401 | 路由和鉴权链路正常 |

公开设置：

- 站点：墨尘AI
- 候选公开版本：`0.2.27`
- 商城首页：`builtin:commercial-storefront-v1`
- 支付开关：`false`

模型广场接口返回 10 个分组，接口内容非空。

没有使用真实 API Key，没有发起真实上游模型请求，也没有产生真实扣费。

## 数据库兼容性

- 生产 `schema_migrations` 启动前后均为 308
- 候选没有执行数据库迁移
- 只读数据库兼容探针通过
- 用户、余额、订单、卡密和设置结构可读取

## 后台任务隔离

候选启动日志确认：

```text
database migrations skipped by deployment profile
Server started on 0.0.0.0:8080
role=standby
background_workers=false
migrations=false
```

候选仅保留任务待启动注册，没有启动邮件、价格同步、定时测试、渠道探测、告警、备份和财务任务。

## 持续服务保障

- r16 仍运行原镜像
- r16 仍健康
- r16 RestartCount 仍为 0
- 公网 `/health` 返回 200
- Nginx 配置哈希未变化
- Nginx upstream 仍为 `127.0.0.1:8080`
- 所有客户流量仍由 r16 处理

## 磁盘与端口说明

- `127.0.0.1:18081` 被已运行 9 天的旧支付宝沙箱捕获脚本占用
- 没有停止该遗留进程
- 候选使用空闲的 `127.0.0.1:18082`

## 当前限制

- 没有使用真实 API Key 调用网关模型接口
- 候选尚未接收真实客户流量
- 生产 Nginx 蓝绿切换尚未执行
- 生产自动回退只在 staging 演练过，生产尚未实际触发
- 首次 r16 → r17 切换仍是特殊基线切换
- 磁盘约 318 MiB，空间可部署但不宽裕

## 等待批准

在正式切换前仍需：

1. 生成新的加密数据库备份并验证。
2. 再次检查磁盘、r16、r17、数据库和 Nginx。
3. 经管理员明确批准后，将 Nginx upstream 指向 18082。
4. 连续检查公网首页、登录、模型广场和 API。
5. soak 通过后才允许停止 r16。
6. 提升 r17 后台任务。

当前不执行以上切换步骤。
