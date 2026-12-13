#!/usr/bin/env python3
"""Read-only server, website, API, database, Redis, and backup monitor."""

from __future__ import annotations

import argparse
import datetime as dt
import json
import ssl
import subprocess
import sys
import time
import urllib.error
import urllib.request
from pathlib import Path
from typing import Any

import mail_alert


def http_check(url: str, timeout: int = 15) -> dict[str, Any]:
    request = urllib.request.Request(url, headers={"User-Agent": "mochenke-health-monitor/1"})
    started = time.monotonic()
    try:
        with urllib.request.urlopen(request, timeout=timeout) as response:
            body = response.read()
            return {
                "ok": response.status == 200,
                "status": response.status,
                "latency_ms": round((time.monotonic() - started) * 1000),
                "bytes": len(body),
            }
    except Exception as exc:
        return {
            "ok": False,
            "status": None,
            "latency_ms": round((time.monotonic() - started) * 1000),
            "error": str(exc),
        }


def public_settings(url: str) -> dict[str, Any]:
    request = urllib.request.Request(url, headers={"User-Agent": "mochenke-health-monitor/1"})
    with urllib.request.urlopen(request, timeout=15) as response:
        payload = json.loads(response.read())
    if payload.get("code") != 0 or not isinstance(payload.get("data"), dict):
        raise RuntimeError("public settings returned an application error")
    return payload["data"]


def certificate_days(host: str, port: int = 443) -> int:
    context = ssl.create_default_context()
    with context.wrap_socket(
        __import__("socket").create_connection((host, port), timeout=10),
        server_hostname=host,
    ) as tls:
        certificate = tls.getpeercert()
    expires = dt.datetime.strptime(certificate["notAfter"], "%b %d %H:%M:%S %Y %Z").replace(tzinfo=dt.timezone.utc)
    return max(0, int((expires - dt.datetime.now(dt.timezone.utc)).total_seconds() // 86400))


REMOTE_MONITOR_SCRIPT = r"""
echo '__DISK__'
df -B1 / | tail -1
echo '__MEM__'
awk '/MemAvailable|SwapTotal|SwapFree/ {print $1, $2}' /proc/meminfo
echo '__LOAD__'
cat /proc/loadavg
echo '__CONTAINERS__'
docker ps --format '{{.Names}}|{{.Status}}'
echo '__DB__'
docker exec sub2api-postgres psql -U sub2api -d sub2api -Atc 'select 1'
echo '__REDIS__'
docker exec sub2api-redis redis-cli ping
echo '__BACKUP__'
find /root/sub2api-backups/daily -maxdepth 1 -type f -name '*.gpg' -printf '%T@|%s|%p\n' | sort -nr | head -1
"""


def parse_monitor_sections(output: str) -> dict[str, list[str]]:
    sections: dict[str, list[str]] = {}
    current = ""
    for line in output.splitlines():
        if line.startswith("__") and line.endswith("__"):
            current = line.strip("_")
            sections[current] = []
        elif current:
            sections[current].append(line)
    return sections


def local_readonly() -> dict[str, Any]:
    result = subprocess.run(["/bin/sh", "-c", REMOTE_MONITOR_SCRIPT], capture_output=True, text=True, timeout=45)
    if result.returncode != 0:
        raise RuntimeError(f"local monitor failed with exit {result.returncode}: {result.stderr.strip()}")
    return parse_monitor_sections(result.stdout)


def ssh_readonly(args: argparse.Namespace) -> dict[str, Any]:
    command = [
        "ssh",
        "-o",
        "BatchMode=yes",
        "-o",
        "ConnectTimeout=15",
        "-i",
        str(Path(args.ssh_key).expanduser()),
        args.ssh_target,
        REMOTE_MONITOR_SCRIPT,
    ]
    result = subprocess.run(command, capture_output=True, text=True, timeout=45)
    if result.returncode != 0:
        raise RuntimeError(f"remote monitor failed with exit {result.returncode}: {result.stderr.strip()}")
    return parse_monitor_sections(result.stdout)


def evaluate(args: argparse.Namespace) -> dict[str, Any]:
    result: dict[str, Any] = {
        "checked_at": dt.datetime.now(dt.timezone.utc).isoformat(),
        "checks": {},
        "alerts": [],
        "critical": False,
    }
    urls = {
        "health": args.base_url.rstrip("/") + "/health",
        "home": args.base_url.rstrip("/") + "/home",
        "login": args.base_url.rstrip("/") + "/login",
        "settings": args.base_url.rstrip("/") + "/api/v1/settings/public",
        "model_plaza": args.base_url.rstrip("/") + "/api/v1/model-plaza",
    }
    for name, url in urls.items():
        if not url:
            continue
        check = http_check(url)
        result["checks"][f"http_{name}"] = check
        if not check["ok"]:
            result["alerts"].append(f"HTTP {name} failed")
            result["critical"] = True

    if args.base_url:
        try:
            settings = public_settings(args.base_url.rstrip("/") + "/api/v1/settings/public")
            result["checks"]["public_settings"] = {
                "site_name": settings.get("site_name"),
                "version": settings.get("version"),
                "payment_enabled": settings.get("payment_enabled"),
            }
            if settings.get("payment_enabled") not in (False, None):
                result["alerts"].append("payment switch is enabled")
                result["critical"] = True
        except Exception as exc:
            result["checks"]["public_settings"] = {"ok": False, "error": str(exc)}
            result["alerts"].append("public settings failed")
            result["critical"] = True

    if args.base_url.startswith("https://"):
        try:
            days = certificate_days(__import__("urllib.parse").parse.urlparse(args.base_url).hostname or "")
            result["checks"]["tls_certificate_days"] = days
            if days < 14:
                result["alerts"].append(f"TLS certificate expires in {days} days")
                result["critical"] = True
        except Exception as exc:
            result["checks"]["tls_certificate_days"] = {"ok": False, "error": str(exc)}
            result["alerts"].append("TLS certificate check failed")
            result["critical"] = True

    if args.ssh_target or args.local:
        try:
            remote = local_readonly() if args.local else ssh_readonly(args)
            disk = remote["DISK"][0].split()
            available_mib = int(disk[3]) // (1024 * 1024)
            result["checks"]["disk_available_mib"] = available_mib
            if available_mib < args.min_disk_mib:
                result["alerts"].append(f"disk available only {available_mib} MiB")
                result["critical"] = True

            memory = {}
            for line in remote["MEM"]:
                key, value = line.split()
                memory[key.rstrip(":")] = int(value)
            available_mib = memory.get("MemAvailable", 0) // 1024
            result["checks"]["memory_available_mib"] = available_mib
            if available_mib < args.min_memory_mib:
                result["alerts"].append(f"memory available only {available_mib} MiB")
                result["critical"] = True

            load = float(remote["LOAD"][0].split()[0])
            result["checks"]["load_1m"] = load
            if load > args.max_load:
                result["alerts"].append(f"1-minute load is {load}")
                result["critical"] = True

            containers = {}
            for line in remote["CONTAINERS"]:
                name, status = line.split("|", 1)
                containers[name] = status
                unhealthy = "unhealthy" in status.lower() or "exited" in status.lower() or "restarting" in status.lower()
                if unhealthy:
                    result["alerts"].append(f"container degraded: {name}")
                    result["critical"] = True
            result["checks"]["containers"] = containers

            result["checks"]["database_select_1"] = remote["DB"][0] == "1"
            result["checks"]["redis_ping"] = remote["REDIS"][0] == "PONG"
            if not result["checks"]["database_select_1"]:
                result["alerts"].append("PostgreSQL query failed")
                result["critical"] = True
            if not result["checks"]["redis_ping"]:
                result["alerts"].append("Redis ping failed")
                result["critical"] = True

            if remote["BACKUP"]:
                timestamp, size, path = remote["BACKUP"][0].split("|", 2)
                age_hours = max(0.0, (time.time() - float(timestamp)) / 3600)
                result["checks"]["latest_backup"] = {
                    "file": Path(path).name,
                    "size": int(size),
                    "age_hours": round(age_hours, 1),
                }
                if age_hours > args.max_backup_age_hours:
                    result["alerts"].append(f"latest encrypted backup is {age_hours:.1f} hours old")
                    result["critical"] = True
            else:
                result["checks"]["latest_backup"] = None
                result["alerts"].append("no encrypted PostgreSQL backup found")
                result["critical"] = True
        except Exception as exc:
            result["checks"]["remote"] = {"ok": False, "error": str(exc)}
            result["alerts"].append("server/database monitoring failed")
            result["critical"] = True

    result["status"] = "critical" if result["critical"] else "ok"
    return result


def send_webhook(url: str, payload: dict[str, Any]) -> None:
    request = urllib.request.Request(
        url,
        method="POST",
        data=json.dumps(payload, ensure_ascii=False).encode("utf-8"),
        headers={"Content-Type": "application/json", "User-Agent": "mochenke-health-monitor/1"},
    )
    with urllib.request.urlopen(request, timeout=15) as response:
        if response.status >= 300:
            raise RuntimeError(f"webhook returned HTTP {response.status}")


def load_monitor_state(path: Path) -> dict[str, Any]:
    try:
        data = json.loads(path.read_text(encoding="utf-8"))
        return data if isinstance(data, dict) else {}
    except (OSError, json.JSONDecodeError):
        return {}


def save_monitor_state(path: Path, state: dict[str, Any]) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    temporary = path.with_suffix(path.suffix + ".tmp")
    temporary.write_text(json.dumps(state, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
    temporary.chmod(0o600)
    temporary.replace(path)


def email_alert_event(result: dict[str, Any], state: dict[str, Any], reminder_hours: float) -> str | None:
    previous = str(state.get("status", "unknown"))
    current = str(result.get("status", "unknown"))
    last_alert = float(state.get("last_alert_epoch", 0))
    if current == "critical":
        if previous != "critical":
            return "critical"
        if time.time() - last_alert >= reminder_hours * 3600:
            return "critical"
        return None
    if current == "ok" and previous == "critical":
        return "recovery"
    return None


def send_monitor_email(
    result: dict[str, Any],
    event: str,
    alert_config: mail_alert.SMTPConfig,
    delivery_log: Path,
) -> dict[str, Any]:
    if event == "recovery":
        summary = "墨尘AI 生产服务已从异常状态恢复。"
    else:
        summary = "墨尘AI 生产监控发现异常，请立即检查。"
    alerts = result.get("alerts") or ["监控发现严重异常"]
    details = {
        "状态": result.get("status"),
        "异常项": "；".join(str(item) for item in alerts[:10]),
        "HTTP健康": (result.get("checks", {}).get("http_health") or {}).get("status"),
        "数据库": result.get("checks", {}).get("database_select_1"),
        "Redis": result.get("checks", {}).get("redis_ping"),
        "磁盘剩余MiB": result.get("checks", {}).get("disk_available_mib"),
        "内存可用MiB": result.get("checks", {}).get("memory_available_mib"),
    }
    return mail_alert.send_email(
        alert_config,
        event,
        summary,
        details,
        delivery_log,
        verify_delivery=True,
    )


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--base-url", default="https://mochenke.cc")
    parser.add_argument("--api-base-url", default="https://mochenke.cc/v1")
    parser.add_argument("--ssh-target", default="")
    parser.add_argument("--ssh-key", default="")
    parser.add_argument("--local", action="store_true")
    parser.add_argument("--webhook", default="")
    parser.add_argument("--email-alert", action="store_true")
    parser.add_argument("--send-test-email", action="store_true")
    parser.add_argument("--state-file", default="/var/lib/mochenke-monitor/state.json")
    parser.add_argument("--delivery-log", default="/var/log/mochenke-monitor/delivery.jsonl")
    parser.add_argument("--alert-reminder-hours", type=float, default=6.0)
    parser.add_argument("--min-disk-mib", type=int, default=256)
    parser.add_argument("--min-memory-mib", type=int, default=256)
    parser.add_argument("--max-load", type=float, default=4.0)
    parser.add_argument("--max-backup-age-hours", type=float, default=30)
    args = parser.parse_args()
    if args.ssh_target and not args.ssh_key:
        print("--ssh-key is required with --ssh-target", file=sys.stderr)
        return 2
    mail_alert.load_environment_file()
    if args.send_test_email:
        config = mail_alert.SMTPConfig.from_environment()
        record = mail_alert.send_email(
            config,
            "test",
            "墨尘AI 生产告警邮件通道端到端测试。",
            {"监控主机": "production", "告警类型": "test"},
            Path(args.delivery_log),
            verify_delivery=True,
        )
        print(json.dumps(record, ensure_ascii=False, indent=2))
        return 0
    result = evaluate(args)
    print(json.dumps(result, ensure_ascii=False, indent=2))
    if result["critical"] and args.webhook:
        send_webhook(args.webhook, result)
    if args.email_alert:
        state_path = Path(args.state_file)
        previous_state = load_monitor_state(state_path)
        event = email_alert_event(result, previous_state, args.alert_reminder_hours)
        if event:
            config = mail_alert.SMTPConfig.from_environment()
            record = send_monitor_email(result, event, config, Path(args.delivery_log))
            previous_state["last_alert_epoch"] = time.time()
            previous_state["last_alert_event"] = event
            previous_state["last_message_id"] = record.get("resend_message_id", "")
        previous_state.update(
            {
                "status": result["status"],
                "checked_at": result["checked_at"],
                "alerts": result.get("alerts", []),
            }
        )
        save_monitor_state(state_path, previous_state)
    return 1 if result["critical"] else 0


if __name__ == "__main__":
    raise SystemExit(main())
