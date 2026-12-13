#!/usr/bin/env python3
"""SMTP alert delivery using the existing Resend configuration."""

from __future__ import annotations

import argparse
import datetime as dt
import hashlib
import html
import json
import os
import re
import smtplib
import ssl
import time
import urllib.error
import urllib.request
from dataclasses import dataclass
from email.message import EmailMessage
from email.utils import formatdate, make_msgid
from pathlib import Path
from typing import Any


@dataclass(frozen=True)
class SMTPConfig:
    host: str
    port: int
    username: str
    password: str
    sender: str
    sender_name: str
    recipient: str
    use_tls: bool = True

    @classmethod
    def from_environment(cls) -> "SMTPConfig":
        values = {
            "host": os.environ.get("MOCHENKE_ALERT_SMTP_HOST", "").strip(),
            "port": os.environ.get("MOCHENKE_ALERT_SMTP_PORT", "587").strip(),
            "username": os.environ.get("MOCHENKE_ALERT_SMTP_USERNAME", "").strip(),
            "password": os.environ.get("MOCHENKE_ALERT_SMTP_PASSWORD", "").strip(),
            "sender": os.environ.get("MOCHENKE_ALERT_SMTP_FROM", "").strip(),
            "sender_name": os.environ.get("MOCHENKE_ALERT_SMTP_FROM_NAME", "mochenke.cc").strip(),
            "recipient": os.environ.get("MOCHENKE_ALERT_TO", "").strip(),
            "use_tls": os.environ.get("MOCHENKE_ALERT_SMTP_USE_TLS", "true").strip().lower(),
        }
        missing = [key for key in ("host", "username", "password", "sender", "recipient") if not values[key]]
        if missing:
            raise RuntimeError("missing alert SMTP configuration: " + ", ".join(missing))
        try:
            port = int(values["port"])
        except ValueError as exc:
            raise RuntimeError("invalid alert SMTP port") from exc
        return cls(
            host=values["host"],
            port=port,
            username=values["username"],
            password=values["password"],
            sender=values["sender"],
            sender_name=values["sender_name"],
            recipient=values["recipient"],
            use_tls=values["use_tls"] in {"1", "true", "yes", "on"},
        )


def load_environment_file(path: str = "/etc/mochenke/alerts.env") -> bool:
    source = Path(path)
    if not source.is_file():
        return False
    for raw_line in source.read_text(encoding="utf-8").splitlines():
        line = raw_line.strip()
        if not line or line.startswith("#") or "=" not in line:
            continue
        key, value = line.split("=", 1)
        if key.startswith("MOCHENKE_ALERT_"):
            os.environ[key] = value
    return True


class CapturingSMTP(smtplib.SMTP):
    last_data_response: tuple[int, bytes] | None = None

    def data(self, msg: str | bytes):
        response = super().data(msg)
        self.last_data_response = response
        return response


def masked_recipient(recipient: str) -> str:
    if "@" not in recipient:
        return "***"
    local, domain = recipient.split("@", 1)
    return f"{local[:2]}***@{domain}"


def recipient_hash(recipient: str) -> str:
    return hashlib.sha256(recipient.lower().encode("utf-8")).hexdigest()


def render_event(event: str, summary: str, details: dict[str, Any]) -> tuple[str, str]:
    timestamp = dt.datetime.now(dt.timezone.utc).isoformat()
    title = {
        "test": "墨尘AI 告警邮件测试",
        "critical": "墨尘AI 生产异常告警",
        "recovery": "墨尘AI 生产服务恢复",
        "update_started": "墨尘AI 版本更新开始",
        "switch_success": "墨尘AI 版本切换成功",
        "switch_failed": "墨尘AI 版本切换失败",
        "auto_rollback": "墨尘AI 已自动回退旧版本",
    }.get(event, f"墨尘AI 告警：{event}")
    detail_lines = "\n".join(f"- {key}: {value}" for key, value in details.items())
    text = f"{title}\n\n{summary}\n\n时间：{timestamp}\n{detail_lines}\n"
    html_body = (
        "<html><body style='font-family:Arial,sans-serif;line-height:1.6;color:#1f2937'>"
        f"<h2>{html.escape(title)}</h2>"
        f"<p>{html.escape(summary)}</p>"
        f"<p><strong>时间：</strong>{html.escape(timestamp)}</p>"
        "<ul>"
        + "".join(f"<li><strong>{html.escape(str(k))}：</strong>{html.escape(str(v))}</li>" for k, v in details.items())
        + "</ul>"
        "<p style='color:#6b7280;font-size:12px'>本邮件由墨尘AI独立只读监控与发布控制器发送。</p>"
        "</body></html>"
    )
    return text, html_body


def resend_email_status(message_id: str, api_key: str, timeout: int = 15) -> dict[str, Any] | None:
    request = urllib.request.Request(
        f"https://api.resend.com/emails/{message_id}",
        headers={"Authorization": f"Bearer {api_key}", "User-Agent": "mochenke-alert-status/1"},
    )
    try:
        with urllib.request.urlopen(request, timeout=timeout) as response:
            payload = json.loads(response.read())
            return payload if isinstance(payload, dict) else None
    except urllib.error.HTTPError as exc:
        return {"last_event": "status_unavailable", "status_code": exc.code}
    except (urllib.error.URLError, TimeoutError, json.JSONDecodeError):
        return None


def send_email(
    config: SMTPConfig,
    event: str,
    summary: str,
    details: dict[str, Any],
    record_path: Path,
    verify_delivery: bool = True,
) -> dict[str, Any]:
    text, html_body = render_event(event, summary, details)
    subject = {
        "test": "[墨尘AI] 告警邮件测试",
        "critical": "[墨尘AI][异常] 生产服务异常",
        "recovery": "[墨尘AI][恢复] 生产服务恢复正常",
        "update_started": "[墨尘AI][发布] 版本更新开始",
        "switch_success": "[墨尘AI][发布] 流量切换成功",
        "switch_failed": "[墨尘AI][发布] 流量切换失败",
        "auto_rollback": "[墨尘AI][发布] 已自动回退旧版本",
    }.get(event, f"[墨尘AI] {event}")
    message = EmailMessage()
    message["From"] = f"{config.sender_name} <{config.sender}>"
    message["To"] = config.recipient
    message["Subject"] = subject
    message["Date"] = formatdate(localtime=False)
    message["Message-ID"] = make_msgid(domain=config.sender.split("@")[-1])
    message.set_content(text)
    message.add_alternative(html_body, subtype="html")

    client = CapturingSMTP(config.host, config.port, timeout=25)
    try:
        client.ehlo()
        if config.use_tls:
            client.starttls(context=ssl.create_default_context())
            client.ehlo()
        if config.username:
            client.login(config.username, config.password)
        refused = client.send_message(message, from_addr=config.sender, to_addrs=[config.recipient])
        smtp_code, smtp_response = client.last_data_response or (0, b"")
    finally:
        try:
            client.quit()
        except Exception:
            client.close()

    if refused:
        raise RuntimeError("SMTP rejected one or more recipients")
    if smtp_code < 200 or smtp_code >= 300:
        raise RuntimeError(f"SMTP DATA rejected with {smtp_code}")

    response_text = smtp_response.decode("utf-8", errors="replace")
    ids = re.findall(r"[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}", response_text, re.IGNORECASE)
    message_id = ids[-1] if ids else ""
    delivery_status: dict[str, Any] | None = None
    if verify_delivery and message_id and config.password.startswith("re_"):
        deadline = time.time() + 45
        while time.time() < deadline:
            delivery_status = resend_email_status(message_id, config.password)
            state = str((delivery_status or {}).get("last_event", "")).lower()
            if state in {"delivered", "bounced", "complained", "failed", "status_unavailable"}:
                break
            time.sleep(3)

    record = {
        "timestamp": dt.datetime.now(dt.timezone.utc).isoformat(),
        "event": event,
        "subject": subject,
        "recipient": masked_recipient(config.recipient),
        "recipient_sha256": recipient_hash(config.recipient),
        "smtp_code": smtp_code,
        "smtp_response": response_text[:300],
        "resend_message_id": message_id,
        "resend_status": (delivery_status or {}).get("last_event", ""),
        "success": True,
    }
    record_path.parent.mkdir(parents=True, exist_ok=True)
    with record_path.open("a", encoding="utf-8") as handle:
        handle.write(json.dumps(record, ensure_ascii=False) + "\n")
    record_path.chmod(0o600)
    return record


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--event", default="test")
    parser.add_argument("--summary", default="告警邮件发送配置测试")
    parser.add_argument("--record", default="/var/log/mochenke-monitor/delivery.jsonl")
    parser.add_argument("--no-verify-delivery", action="store_true")
    args = parser.parse_args()
    load_environment_file()
    config = SMTPConfig.from_environment()
    record = send_email(
        config,
        args.event,
        args.summary,
        {"通道": "Resend SMTP", "测试类型": "端到端发送"},
        Path(args.record),
        verify_delivery=not args.no_verify_delivery,
    )
    print(json.dumps(record, ensure_ascii=False))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
