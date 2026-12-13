# 墨尘AI 邮件监控验收报告

验收时间：2026-12-09（Asia/Shanghai）

## 邮件通道

复用生产已有的 Resend SMTP 配置：

- SMTP：`smtp.resend.com:587`
- STARTTLS：启用
- 用户名：`resend`
- 发件人：`noreply@mochenke.cc`
- 发件名称：`mochenke.cc`
- 收件人：当前唯一启用管理员邮箱，已脱敏为 `gu***@gmail.com`
- 未创建、替换或轮换 Resend 密钥

告警配置保存在：

- `/etc/mochenke/alerts.env`
- 权限：`600 root:root`

配置来源是现有生产 SMTP 设置和管理员账号，没有修改支付、模型、用户、余额或订单数据。

## 持续监控

已安装并启用：

- `mochenke-monitor.service`
- `mochenke-monitor.timer`
- Timer 状态：active、enabled
- 执行周期：60 秒
- 服务最近结果：success
- 状态文件：`/var/lib/mochenke-monitor/state.json`，权限 `600`
- 投递记录：`/var/log/mochenke-monitor/delivery.jsonl`，权限 `600`
- 日志轮转：每周、保留 12 份、压缩

覆盖项：

- 首页
- 登录页
- `/health`
- 公开设置接口
- 模型广场接口
- TLS 证书剩余时间
- PostgreSQL `SELECT 1`
- Redis `PING`
- Docker 容器运行和健康状态
- 根分区剩余空间
- 可用内存
- 1 分钟系统负载
- 最新加密数据库备份大小和时效
- 支付开关异常开启

阈值：

- 磁盘低于 256 MiB：异常
- 可用内存低于 256 MiB：异常
- 负载高于 4.0：异常
- TLS 剩余低于 14 天：异常
- 最新备份超过 30 小时：异常
- 容器 unhealthy、exited 或 restarting：异常

告警状态机：

- 正常 → 异常：发送异常邮件
- 异常持续：默认 6 小时提醒一次，避免每分钟重复轰炸
- 异常 → 正常：发送恢复邮件
- 正常状态不发送周期性邮件

## 版本发布邮件

发布控制器已经接入以下邮件事件：

- 版本更新开始
- 流量切换成功
- 流量切换失败
- 自动回退旧版本

自动回退只有在发布控制器实际执行恢复并确认旧版本重新提供服务后才会发送。

本轮尚未执行生产版本更新，因此这些事件只完成了代码接入、自动化测试和真实邮件模板发送测试，不代表生产发布事件已经发生。

## 真实发送记录

所有发送均使用生产 Resend SMTP，并得到 SMTP `250` 接收响应。

已验证的事件：

| 事件 | Resend Message ID | SMTP |
| --- | --- | --- |
| 测试邮件 | `01a259a7-636d-7b44-944c-8c2714bc69cd` | 250 |
| 生产异常 | `01a259a9-172e-7d5c-be9e-2a6d5f4e2a35` | 250 |
| 异常复测 | `01a259aa-47e2-75e8-b39f-aaac0224d917` | 250 |
| 恢复通知 | `01a259ab-dcda-7bfa-8eef-0c2d70c4b343` | 250 |
| 更新开始测试 | `01a259ad-e9ee-7bed-968d-3c23ac0884e3` | 250 |
| 切换成功测试 | `01a259ad-f6fd-70d9-8675-27867cbe4493` | 250 |
| 切换失败测试 | `01a259ae-03d1-7396-b3e7-1e629c0760f2` | 250 |
| 自动回退测试 | `01a259ae-10fa-7c88-94c6-1ea3a09d034a` | 250 |

脱敏投递日志副本：

- `release-output/email-delivery-20261209.jsonl`
- SHA-256：`2aa2b6202bd8ec47aa0619f7efc6c37cdd227a0c429f36fcf949249203a4c876`

## 接收验证边界

Resend SMTP 已明确返回 `250` 和 Message ID，证明生产 SMTP 凭据有效、STARTTLS 和认证成功、Resend 已接收邮件。

当前 Resend API Key 被限制为“仅发送邮件”，查询邮件状态的 API 返回：

```text
401 restricted_api_key
```

因此服务器无法通过 Resend API 读取最终 delivered 事件，也没有访问管理员 Gmail 收件箱。最终收件箱到达情况仍需管理员在 `gu***@gmail.com` 的收件箱或垃圾邮件目录确认。

不得把 SMTP `250` 误称为已经确认用户收件箱可见。

## 磁盘异常与自动告警实际案例

监控真实发现磁盘剩余从约 533 MiB 降至 203 MiB，并发送了异常邮件。

原因确认：

- 系统自动下载的 APT 归档缓存增长到约 372 MiB
- 不是站点、数据库或新部署版本增长

只执行：

```text
apt-get clean
```

释放：

```text
346,488,832 字节，约 330.4 MiB
```

生产磁盘恢复到约 534 MiB，Sub2API、PostgreSQL、Redis、staging、New API 均未重启，`/health` 返回 200。

## 持续运行与仅测试通过

已经持续运行：

- 每分钟生产健康检查
- 状态持久化
- 异常和恢复状态判断
- 邮件告警代码
- 日志轮转

仅测试通过：

- 真实异常邮件发送
- 真实恢复邮件发送
- 四类版本发布邮件模板
- 生产备份恢复演练

尚未完成：

- 管理员 Gmail 收件箱的人工确认
- 整台生产服务器断电、断网或宕机时的外部告警。当前 timer 与站点在同一台服务器上，服务器完全不可用时无法由本机发送邮件，需要另一台外部主机做 heartbeat。
- 实际 r17 生产发布邮件事件。

## 生产边界

本轮没有：

- 修改生产网站版本
- 修改 Nginx 流量配置
- 修改数据库业务数据
- 修改支付配置
- 重启任何生产业务容器

当前 Sub2API 仍运行 r16，支付开关仍关闭，生产 `/health` 返回 200。
