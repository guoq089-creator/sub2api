# Mochenke 安全发布控制器

该目录提供 fail-closed 的 staging 验证与蓝绿发布工具。核心原则：

- 当前生产实例持续在线，新版本先以 `standby` 身份启动。
- standby 不执行数据库迁移、邮件、定时任务、渠道探测、价格同步、告警、备份和财务后台任务。
- 新版本通过健康检查与核心 HTTP 冒烟后，才允许切换 Nginx upstream。
- 切换后旧容器继续保持停止但完整保留；旧镜像也绝不自动删除。
- 数据库迁移必须在最新加密备份之后、且仅允许已验证为旧版本可读的加法迁移。
- 生产变更必须显式传入 `--approve-production-update`。

## 文件

- `release.py`：发布控制器。
- `health_monitor.py`：服务器、网站、API、数据库、Redis、TLS 和备份时效监控。
- `mochenke-monitor.service` / `mochenke-monitor.timer`：每分钟执行监控的 systemd 模板。
- `mail_alert.py`：复用现有 Resend SMTP 的邮件发送与脱敏投递记录。
- `mochenke-monitor.logrotate`：告警投递日志轮转配置。
- `docker-compose.r17-candidate.yml`：生产候选 standby 的独立 Compose 模板。
- `prepare-nginx-bluegreen.sh`：带备份和 dry-run 的 Nginx upstream 准备脚本。
- `R17-PRODUCTION-PREP-ACCEPTANCE.md`：r17 镜像传输与生产部署前验收报告。
- `R17-PRODUCTION-SWITCH-REPORT.md`：r17 首次生产切换、失败回退和最终验收报告。
- `release-manifest.example.json`：单次发布清单样例。
- `staging-evidence.example.json`：staging 验收证据样例。
- `R17-STAGING-REPORT.md`：本轮 r17 隔离 staging 和故障注入报告。
- `EMAIL-MONITORING-ACCEPTANCE.md`：邮件告警、持续监控和真实发送记录验收报告。

## 强制流程

1. 在独立源码仓库构建 linux/amd64 候选镜像，并记录不可变 `image_id`。
2. 在 staging 恢复生产备份到独立数据库，运行候选版本和旧版本兼容测试。
3. 完成首页、登录、模型广场、支付开关、核心 API、旧版本回读迁移数据库和回滚镜像启动测试。
4. 生成 staging evidence，计算其 SHA-256，并写入 release manifest。
5. 生成最新加密 PostgreSQL 备份，记录大小和 SHA-256。
6. 在生产执行只读预检：

```bash
python3 deploy/mochenke/release.py preflight \
  --manifest /root/mochenke-release/release.json \
  --backup /root/sub2api-backups/daily/backup.tar.gz.gpg \
  --evidence /root/mochenke-release/staging-evidence.json
```

7. 首次启用蓝绿结构时，经管理员批准后执行：

```bash
python3 deploy/mochenke/release.py install-nginx --approve-production-update
```

该步骤仅把现有 Nginx 的单实例地址改为可切换 upstream，并执行 `nginx -t`、reload 和公网冒烟；失败时自动恢复原配置。

8. 启动候选 standby：

```bash
python3 deploy/mochenke/release.py stage --manifest /root/mochenke-release/release.json
```

9. 若 release manifest 含新迁移，经管理员批准先执行：

```bash
python3 deploy/mochenke/release.py migrate \
  --approve-production-update \
  --manifest /root/mochenke-release/release.json \
  --backup /root/sub2api-backups/daily/backup.tar.gz.gpg \
  --evidence /root/mochenke-release/staging-evidence.json
```

迁移后执行只读数据库兼容探针：

```bash
MOCHENKE_POSTGRES_CONTAINER=sub2api-postgres \
MOCHENKE_DATABASE_USER=sub2api \
MOCHENKE_DATABASE_NAME=sub2api \
python3 deploy/mochenke/release.py check-database
```

10. 经管理员批准执行原子切换：

```bash
python3 deploy/mochenke/release.py switch \
  --approve-production-update \
  --manifest /root/mochenke-release/release.json \
  --backup /root/sub2api-backups/daily/backup.tar.gz.gpg \
  --evidence /root/mochenke-release/staging-evidence.json \
  --soak-seconds 30
```

切换流程会在公网持续执行健康检查。候选异常时自动切回旧 upstream、启动旧容器并验证旧站恢复。

## 当前生产首次接入说明

当前 r16 尚未包含 standby 后台任务门禁，因此它只能继续作为“唯一后台任务所有者”。首次部署包含本机制的版本时：

- r16 保持运行并继续执行后台任务；
- 候选版本以 standby 启动，不执行任何共享后台任务；
- 公网切换并完成 soak 后，先停止 r16，再通过一次性令牌把候选进程提升为后台任务所有者；
- 如果提升失败，控制器自动恢复 r16。

完成这次“安全基线”切换后，后续发布才能在两个支持角色隔离的版本之间无损切换。

## 监控

生产安装前先用只读命令验证：

```bash
python3 deploy/mochenke/health_monitor.py \
  --base-url https://mochenke.cc \
  --ssh-target root@api-01 \
  --ssh-key /root/.ssh/sub2api_monitor_ed25519 \
  --webhook https://REPLACE_WITH_ALERT_WEBHOOK
```

`--webhook` 未配置时只输出 JSON 和退出状态，不会声称外部告警已送达。

生产 systemd 通过 `/etc/mochenke/alerts.env` 读取 Resend SMTP 配置。监控状态变化由 `/var/lib/mochenke-monitor/state.json` 持久化，异常和恢复邮件记录写入 `/var/log/mochenke-monitor/delivery.jsonl`。日志按周轮转并保留 12 份。
