#!/usr/bin/env python3
"""Fail-closed Mochenke blue/green release controller.

This tool intentionally has no "force unsafe" switch. It refuses to update
when evidence, rollback state, database compatibility, or staging validation is
missing. Production mutations also require the explicit approval flag.
"""

from __future__ import annotations

import argparse
import hashlib
import json
import os
import re
import secrets
import shutil
import socket
import subprocess
import sys
import tempfile
import time
import urllib.error
import urllib.request
from pathlib import Path
from typing import Any

import mail_alert


DEFAULT_STATE_DIR = Path(os.environ.get("MOCHENKE_RELEASE_STATE_DIR", "/root/.mochenke-release"))
DEFAULT_NGINX_CONFIG = Path(os.environ.get("MOCHENKE_NGINX_CONFIG", "/etc/nginx/sites-available/sub2api"))
DEFAULT_UPSTREAM_FILE = Path(
    os.environ.get("MOCHENKE_NGINX_UPSTREAM_FILE", "/etc/nginx/mochenke/active-upstream.conf")
)
DEFAULT_ENV_FILE = Path(os.environ.get("MOCHENKE_ENV_FILE", "/root/.env"))
DEFAULT_PUBLIC_URL = os.environ.get("MOCHENKE_PUBLIC_URL", "https://mochenke.cc").rstrip("/")
DEFAULT_NETWORK = os.environ.get("MOCHENKE_DOCKER_NETWORK", "sub2api-network")
DEFAULT_ACTIVE_CONTAINER = os.environ.get("MOCHENKE_ACTIVE_CONTAINER", "sub2api")
DEFAULT_POSTGRES_CONTAINER = os.environ.get("MOCHENKE_POSTGRES_CONTAINER", "sub2api-postgres")
DEFAULT_DATABASE_NAME = os.environ.get("MOCHENKE_DATABASE_NAME", "sub2api")
DEFAULT_DATABASE_USER = os.environ.get("MOCHENKE_DATABASE_USER", "sub2api")
PORTS = (8080, 18081, 18082, 18083)
PROMOTION_HEADER = "X-Mochenke-Release-Token"
ADDITIVE_MIGRATION_CLASSES = {"none", "additive", "index-only", "seed-only"}
DESTRUCTIVE_SQL = re.compile(
    r"\b(?:DROP\s+(?:TABLE|COLUMN|CONSTRAINT)|ALTER\s+COLUMN|TRUNCATE|DELETE\s+FROM|UPDATE\s+\w+\s+SET)\b",
    re.IGNORECASE,
)
REQUIRED_SCHEMA_COLUMNS = {
    "users": {"id", "email", "password_hash", "role", "balance", "frozen_balance", "status"},
    "api_keys": {"id", "user_id", "key", "group_id", "status"},
    "groups": {"id", "name", "rate_multiplier", "status", "model_allowlist"},
    "redeem_codes": {"id", "code", "type", "value", "status", "used_by"},
    "payment_orders": {
        "id",
        "user_id",
        "out_trade_no",
        "amount",
        "pay_amount",
        "payment_type",
        "status",
    },
    "settings": {"key", "value"},
}


class ReleaseError(RuntimeError):
    pass


def log(message: str) -> None:
    print(f"[mochenke-release] {message}", flush=True)


def notify_release_event(event: str, summary: str, details: dict[str, Any]) -> bool:
    if not os.environ.get("MOCHENKE_ALERT_SMTP_HOST"):
        log(f"email alert skipped for {event}: alert SMTP is not configured")
        return False
    try:
        config = mail_alert.SMTPConfig.from_environment()
        mail_alert.send_email(
            config,
            event,
            summary,
            details,
            Path(os.environ.get("MOCHENKE_ALERT_DELIVERY_LOG", "/var/log/mochenke-monitor/delivery.jsonl")),
            verify_delivery=True,
        )
        log(f"email alert sent: {event}")
        return True
    except Exception as exc:
        log(f"email alert failed for {event}: {exc}")
        return False


def run(command: list[str], *, check: bool = True, capture: bool = True) -> subprocess.CompletedProcess[str]:
    log("run: " + " ".join(command[:3]) + (" ..." if len(command) > 3 else ""))
    return subprocess.run(
        command,
        check=check,
        text=True,
        capture_output=capture,
        stdin=subprocess.DEVNULL,
    )


def docker(*args: str, check: bool = True) -> subprocess.CompletedProcess[str]:
    return run(["docker", *args], check=check)


def sha256_file(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as handle:
        for chunk in iter(lambda: handle.read(1024 * 1024), b""):
            digest.update(chunk)
    return digest.hexdigest()


def atomic_write(path: Path, content: str, mode: int = 0o600) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    fd, temp_name = tempfile.mkstemp(prefix=f".{path.name}.", dir=str(path.parent))
    temp_path = Path(temp_name)
    try:
        os.fchmod(fd, mode)
        with os.fdopen(fd, "w", encoding="utf-8") as handle:
            handle.write(content)
            handle.flush()
            os.fsync(handle.fileno())
        os.replace(temp_path, path)
    finally:
        if temp_path.exists():
            temp_path.unlink()


def load_json(path: Path) -> dict[str, Any]:
    try:
        data = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError) as exc:
        raise ReleaseError(f"cannot read JSON {path}: {exc}") from exc
    if not isinstance(data, dict):
        raise ReleaseError(f"{path} must contain a JSON object")
    return data


def write_state(state_dir: Path, data: dict[str, Any]) -> None:
    atomic_write(state_dir / "state.json", json.dumps(data, ensure_ascii=False, indent=2) + "\n")


def read_state(state_dir: Path) -> dict[str, Any]:
    path = state_dir / "state.json"
    if not path.exists():
        return {}
    return load_json(path)


def require_approval(args: argparse.Namespace) -> None:
    if not args.approve_production_update:
        raise ReleaseError("production mutation refused; pass --approve-production-update")


def validate_manifest(manifest_path: Path) -> dict[str, Any]:
    manifest = load_json(manifest_path)
    required = {
        "schema_version",
        "release_id",
        "version",
        "runtime_version",
        "image",
        "image_id",
        "previous_image",
        "previous_version",
        "migrations",
        "staging",
        "database_backup_required",
    }
    missing = sorted(required - manifest.keys())
    if missing:
        raise ReleaseError("manifest missing fields: " + ", ".join(missing))
    if manifest["schema_version"] != 1:
        raise ReleaseError("unsupported manifest schema_version")
    for key in ("release_id", "version", "runtime_version", "image", "image_id", "previous_image", "previous_version"):
        if not isinstance(manifest[key], str) or not manifest[key].strip():
            raise ReleaseError(f"manifest field {key} must be a non-empty string")
    if not manifest["image_id"].startswith("sha256:"):
        raise ReleaseError("image_id must be an immutable sha256 digest")
    if not isinstance(manifest["migrations"], list):
        raise ReleaseError("migrations must be a list")
    if not isinstance(manifest["staging"], dict):
        raise ReleaseError("staging must be an object")
    if manifest["database_backup_required"] is not True:
        raise ReleaseError("database backups are mandatory for every production release")
    if not isinstance(manifest["staging"].get("evidence_sha256"), str):
        raise ReleaseError("staging.evidence_sha256 is required")
    return manifest


def image_info(image: str) -> dict[str, Any]:
    result = docker("image", "inspect", image)
    try:
        rows = json.loads(result.stdout)
    except json.JSONDecodeError as exc:
        raise ReleaseError(f"cannot parse docker image inspect output: {exc}") from exc
    if not isinstance(rows, list) or not rows:
        raise ReleaseError(f"image not found: {image}")
    return rows[0]


def verify_image(manifest: dict[str, Any]) -> None:
    info = image_info(manifest["image"])
    image_id = str(info.get("Id", ""))
    if image_id != manifest["image_id"]:
        raise ReleaseError(f"image ID mismatch: expected {manifest['image_id']}, got {image_id}")
    architecture = str(info.get("Architecture", ""))
    os_name = str(info.get("Os", ""))
    if (os_name, architecture) != ("linux", "amd64"):
        raise ReleaseError(f"image platform must be linux/amd64, got {os_name}/{architecture}")
    image_info(manifest["previous_image"])


def validate_backup(manifest: dict[str, Any], backup_path: Path | None) -> str:
    if backup_path is None:
        raise ReleaseError("--backup is required for a production release")
    if not backup_path.is_file():
        raise ReleaseError(f"database backup not found: {backup_path}")
    if backup_path.stat().st_size < 10_000:
        raise ReleaseError("database backup is implausibly small")
    actual = sha256_file(backup_path)
    expected = str(manifest.get("database_backup_sha256", "")).strip().lower()
    if not expected:
        sidecar = Path(str(backup_path) + ".sha256")
        if sidecar.is_file():
            expected = sidecar.read_text(encoding="ascii", errors="ignore").split()[0].strip().lower()
    if not expected:
        raise ReleaseError("database backup has no recorded SHA-256 (manifest or .sha256 sidecar)")
    if expected != actual:
        raise ReleaseError("database backup SHA-256 mismatch")
    if expected and expected == actual and manifest.get("database_backup_sha256", "").lower() != actual:
        # The caller may provide the backup after generating the release manifest.
        manifest["database_backup_sha256"] = actual
    return actual


def verify_staging_evidence(manifest: dict[str, Any], evidence_path: Path | None) -> dict[str, Any]:
    if evidence_path is None:
        raise ReleaseError("--evidence is required; stage must be proven before production")
    actual = sha256_file(evidence_path)
    expected = str(manifest["staging"]["evidence_sha256"]).lower()
    if actual != expected:
        raise ReleaseError("staging evidence SHA-256 mismatch")
    evidence = load_json(evidence_path)
    required_true = (
        "staging_passed",
        "core_smoke_passed",
        "homepage_rendered",
        "login_page_rendered",
        "model_plaza_loaded",
        "old_version_reads_migrated_db",
        "rollback_image_started",
    )
    failed = [key for key in required_true if evidence.get(key) is not True]
    if failed:
        raise ReleaseError("staging evidence is incomplete: " + ", ".join(failed))
    if evidence.get("version") != manifest["version"]:
        raise ReleaseError("staging evidence version does not match release manifest")
    evidence_image_id = evidence.get("image_id") or evidence.get("candidate_image_id")
    if evidence_image_id != manifest["image_id"]:
        raise ReleaseError("staging evidence image ID does not match release manifest")
    return evidence


def verify_migrations(manifest: dict[str, Any]) -> None:
    for item in manifest["migrations"]:
        if not isinstance(item, dict):
            raise ReleaseError("each migration entry must be an object")
        name = str(item.get("filename", ""))
        classification = str(item.get("class", "")).lower()
        if not name or classification not in ADDITIVE_MIGRATION_CLASSES:
            raise ReleaseError(f"migration {name or '<unnamed>'} is not proven rollback-compatible")
        if item.get("old_version_readable") is not True:
            raise ReleaseError(f"migration {name} is not proven readable by the previous version")
        if item.get("destructive_sql_detected") is not False:
            raise ReleaseError(f"migration {name} is marked destructive or unclassified")


def check_database_compatibility() -> None:
    values_sql = ",\n".join(
        f"('{table}', '{column}')"
        for table, columns in REQUIRED_SCHEMA_COLUMNS.items()
        for column in sorted(columns)
    )
    sql = f"""
WITH required(table_name, column_name) AS (
    VALUES
    {values_sql}
)
SELECT required.table_name || '.' || required.column_name
FROM required
LEFT JOIN information_schema.columns actual
  ON actual.table_schema = 'public'
 AND actual.table_name = required.table_name
 AND actual.column_name = required.column_name
WHERE actual.column_name IS NULL
ORDER BY 1;
""".strip()
    result = docker(
        "exec",
        DEFAULT_POSTGRES_CONTAINER,
        "psql",
        "-U",
        DEFAULT_DATABASE_USER,
        "-d",
        DEFAULT_DATABASE_NAME,
        "-v",
        "ON_ERROR_STOP=1",
        "-Atc",
        sql,
        check=False,
    )
    if result.returncode != 0:
        raise ReleaseError("database compatibility query failed")
    missing = [line.strip() for line in result.stdout.splitlines() if line.strip()]
    if missing:
        raise ReleaseError("database schema is incompatible; missing: " + ", ".join(missing))
    log("database compatibility probe passed")


def check_disk(min_free_mib: int) -> int:
    free = shutil.disk_usage("/").free
    free_mib = free // (1024 * 1024)
    if free_mib < min_free_mib:
        raise ReleaseError(f"insufficient disk: {free_mib} MiB free, need at least {min_free_mib} MiB")
    return free_mib


def preflight(args: argparse.Namespace) -> dict[str, Any]:
    if os.geteuid() != 0:
        raise ReleaseError("release controller must run as root")
    for command in ("docker", "nginx", "curl"):
        if shutil.which(command) is None:
            raise ReleaseError(f"required command missing: {command}")
    if not DEFAULT_ENV_FILE.is_file():
        raise ReleaseError(f"environment file not found: {DEFAULT_ENV_FILE}")
    manifest = validate_manifest(Path(args.manifest))
    verify_image(manifest)
    verify_migrations(manifest)
    backup_path = Path(args.backup) if args.backup else None
    backup_sha = validate_backup(manifest, backup_path)
    if args.evidence:
        verify_staging_evidence(manifest, Path(args.evidence))
    elif args.command == "preflight":
        log("staging evidence not supplied; preflight remains non-deployable")
    free_mib = check_disk(args.min_free_mib)
    log(f"preflight passed: free={free_mib} MiB backup_sha256={backup_sha}")
    return manifest


def http_json(url: str, timeout: int = 15) -> dict[str, Any]:
    request = urllib.request.Request(url, headers={"User-Agent": "mochenke-release-smoke/1"})
    try:
        with urllib.request.urlopen(request, timeout=timeout) as response:
            body = response.read()
            if response.status != 200:
                raise ReleaseError(f"{url} returned HTTP {response.status}")
    except (urllib.error.URLError, TimeoutError) as exc:
        raise ReleaseError(f"{url} unavailable: {exc}") from exc
    try:
        parsed = json.loads(body)
    except json.JSONDecodeError as exc:
        raise ReleaseError(f"{url} did not return JSON: {exc}") from exc
    if not isinstance(parsed, dict) or parsed.get("code") != 0:
        raise ReleaseError(f"{url} returned an application error")
    data = parsed.get("data")
    if not isinstance(data, dict):
        raise ReleaseError(f"{url} did not return a data object")
    return data


def smoke(base_url: str, expected_runtime_version: str | None) -> None:
    base = base_url.rstrip("/")
    request = urllib.request.Request(base + "/health", headers={"User-Agent": "mochenke-release-smoke/1"})
    with urllib.request.urlopen(request, timeout=15) as response:
        if response.status != 200:
            raise ReleaseError(f"{base}/health returned HTTP {response.status}")
    settings = http_json(base + "/api/v1/settings/public")
    if expected_runtime_version and settings.get("version") != expected_runtime_version:
        raise ReleaseError(
            f"runtime version mismatch: expected {expected_runtime_version}, got {settings.get('version')}"
        )
    if not str(settings.get("site_name", "")).strip():
        raise ReleaseError("public settings missing site_name")
    plaza = http_json(base + "/api/v1/model-plaza")
    if not plaza:
        raise ReleaseError("model plaza returned no data")
    for route in ("/", "/home", "/login"):
        request = urllib.request.Request(base + route, headers={"User-Agent": "mochenke-release-smoke/1"})
        with urllib.request.urlopen(request, timeout=15) as response:
            body = response.read()
            if response.status != 200 or len(body) < 500:
                raise ReleaseError(f"{base}{route} failed HTTP/content smoke")
            if b"builtin:commercial-storefront-v1" in body:
                raise ReleaseError(f"{base}{route} is rendering the internal storefront marker")
    log(f"HTTP smoke passed: {base}")


def candidate_name(version: str) -> str:
    safe = re.sub(r"[^a-zA-Z0-9_.-]+", "-", version).strip("-")
    return f"mochenke-sub2api-{safe}"[:120]


def choose_candidate_port(active_port: int) -> int:
    for port in PORTS:
        if port != active_port and port_is_free(port):
            return port
    raise ReleaseError("no free blue/green candidate port")


def port_is_free(port: int) -> bool:
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as sock:
        sock.settimeout(0.5)
        return sock.connect_ex(("127.0.0.1", port)) != 0


def wait_container_healthy(container: str, timeout_seconds: int = 180) -> None:
    deadline = time.time() + timeout_seconds
    while time.time() < deadline:
        result = docker(
            "inspect",
            "--format",
            "{{if .State.Health}}{{.State.Health.Status}}{{else}}{{.State.Status}}{{end}}",
            container,
            check=False,
        )
        state = result.stdout.strip()
        if state == "healthy":
            return
        if state in {"unhealthy", "exited", "dead"}:
            raise ReleaseError(f"candidate container entered {state}")
        time.sleep(3)
    raise ReleaseError("candidate health check timed out")


def stage_candidate(args: argparse.Namespace, manifest: dict[str, Any]) -> tuple[str, int, Path]:
    state_dir = Path(args.state_dir)
    state_dir.mkdir(parents=True, exist_ok=True)
    state = read_state(state_dir)
    active_port = int(state.get("active_port", 8080))
    port = choose_candidate_port(active_port)
    if not port_is_free(port):
        raise ReleaseError(f"candidate port {port} is already in use")
    name = candidate_name(manifest["version"])
    existing = docker("ps", "-a", "--filter", f"name=^{name}$", "--format", "{{.Names}}").stdout.strip()
    if existing:
        raise ReleaseError(f"candidate container already exists: {name}")

    token = secrets.token_urlsafe(32)
    token_path = state_dir / f"{manifest['release_id']}.promotion-token"
    atomic_write(token_path, token + "\n")
    runtime_dir = state_dir / "runtime" / re.sub(r"[^a-zA-Z0-9_.-]+", "-", manifest["release_id"])
    runtime_dir.mkdir(parents=True, exist_ok=True)

    command = [
        "run",
        "-d",
        "--name",
        name,
        "--restart",
        "no",
        "--network",
        DEFAULT_NETWORK,
        "--security-opt",
        "no-new-privileges:true",
        "-p",
        f"127.0.0.1:{port}:8080",
        "-v",
        "/root/data:/app/data:ro",
        "-v",
        f"{runtime_dir}:/run/mochenke-release:rw",
        "-e",
        "SERVER_HOST=0.0.0.0",
        "-e",
        "SERVER_PORT=8080",
        "-e",
        "MOCHENKE_INSTANCE_ROLE=standby",
        "-e",
        "MOCHENKE_SKIP_MIGRATIONS=true",
        "-e",
        "MOCHENKE_IN_APP_UPDATE=false",
        "-e",
        "LOG_OUTPUT_TO_FILE=false",
        "-e",
        "LOG_OUTPUT_TO_STDOUT=true",
        "-e",
        "MOCHENKE_WORKER_PROMOTION_ENABLED=true",
        "-e",
        f"MOCHENKE_WORKER_PROMOTION_TOKEN={token}",
        "-e",
        "MOCHENKE_WORKER_PROMOTION_STATE_FILE=/run/mochenke-release/workers-promoted",
        "--env-file",
        str(DEFAULT_ENV_FILE),
        manifest["image"],
    ]
    container_id = docker(*command).stdout.strip()
    if not container_id:
        raise ReleaseError("docker run returned no container ID")
    try:
        wait_container_healthy(name)
        smoke(f"http://127.0.0.1:{port}", manifest["runtime_version"])
    except Exception:
        docker("rm", "-f", name, check=False)
        token_path.unlink(missing_ok=True)
        raise
    state.update(
        {
            "candidate_container": name,
            "candidate_port": port,
            "candidate_image": manifest["image"],
            "candidate_image_id": manifest["image_id"],
            "candidate_version": manifest["version"],
            "candidate_token_file": str(token_path),
        }
    )
    write_state(state_dir, state)
    log(f"candidate staged without traffic switch: {name} -> 127.0.0.1:{port}")
    return name, port, token_path


def install_nginx(args: argparse.Namespace) -> None:
    require_approval(args)
    state_dir = Path(args.state_dir)
    state = read_state(state_dir)
    active_port = int(state.get("active_port", 8080))
    config = DEFAULT_NGINX_CONFIG
    text = config.read_text(encoding="utf-8")
    if "mochenke_active" in text:
        log("Nginx already uses the managed active upstream")
        return
    hardcoded = "proxy_pass http://127.0.0.1:8080;"
    if text.count(hardcoded) != 1:
        raise ReleaseError("expected exactly one hard-coded Sub2API proxy_pass")
    backup = state_dir / "nginx" / f"sub2api.before-bluegreen.{int(time.time())}"
    atomic_write(backup, text)
    upstream = (
        "upstream mochenke_active {\n"
        f"    server 127.0.0.1:{active_port} max_fails=2 fail_timeout=5s;\n"
        "    keepalive 32;\n"
        "}\n"
    )
    old_upstream = DEFAULT_UPSTREAM_FILE.read_text(encoding="utf-8") if DEFAULT_UPSTREAM_FILE.exists() else None
    atomic_write(DEFAULT_UPSTREAM_FILE, upstream)
    updated = text.replace(hardcoded, "proxy_pass http://mochenke_active;")
    updated = f"include {DEFAULT_UPSTREAM_FILE};\n\n{updated}"
    atomic_write(config, updated)
    test = run(["nginx", "-t"], check=False)
    if test.returncode != 0:
        atomic_write(config, text)
        if old_upstream is None:
            DEFAULT_UPSTREAM_FILE.unlink(missing_ok=True)
        else:
            atomic_write(DEFAULT_UPSTREAM_FILE, old_upstream)
        raise ReleaseError("nginx -t failed; original configuration restored")
    run(["nginx", "-s", "reload"])
    smoke(DEFAULT_PUBLIC_URL, None)
    log(f"Nginx blue/green upstream installed; backup={backup}")


def switch_upstream(args: argparse.Namespace, port: int, expected_runtime_version: str) -> None:
    state_dir = Path(args.state_dir)
    nginx_text = DEFAULT_NGINX_CONFIG.read_text(encoding="utf-8")
    if "mochenke_active" not in nginx_text or str(DEFAULT_UPSTREAM_FILE) not in nginx_text:
        raise ReleaseError("Nginx has not been migrated to the managed active upstream")
    old_text = DEFAULT_UPSTREAM_FILE.read_text(encoding="utf-8") if DEFAULT_UPSTREAM_FILE.exists() else None
    new_text = (
        "upstream mochenke_active {\n"
        f"    server 127.0.0.1:{port} max_fails=2 fail_timeout=5s;\n"
        "    keepalive 32;\n"
        "}\n"
    )
    atomic_write(DEFAULT_UPSTREAM_FILE, new_text)
    test = run(["nginx", "-t"], check=False)
    if test.returncode != 0:
        if old_text is None:
            DEFAULT_UPSTREAM_FILE.unlink(missing_ok=True)
        else:
            atomic_write(DEFAULT_UPSTREAM_FILE, old_text)
        raise ReleaseError("nginx -t failed; upstream not switched")
    run(["nginx", "-s", "reload"])
    try:
        smoke(DEFAULT_PUBLIC_URL, expected_runtime_version)
    except Exception:
        if old_text is not None:
            atomic_write(DEFAULT_UPSTREAM_FILE, old_text)
            run(["nginx", "-s", "reload"], check=False)
        raise
    state = read_state(state_dir)
    state["active_port"] = port
    state["last_switch_unix"] = int(time.time())
    write_state(state_dir, state)


def promote_workers(port: int, token_path: Path) -> None:
    token = token_path.read_text(encoding="utf-8").strip()
    request = urllib.request.Request(
        f"http://127.0.0.1:{port}/internal/mochenke/release/promote-workers",
        method="POST",
        data=b"",
        headers={PROMOTION_HEADER: token, "User-Agent": "mochenke-release-controller/1"},
    )
    try:
        with urllib.request.urlopen(request, timeout=20) as response:
            body = json.loads(response.read())
    except Exception as exc:
        raise ReleaseError(f"worker promotion failed: {exc}") from exc
    if body.get("promoted") is not True:
        raise ReleaseError("worker promotion endpoint did not confirm promotion")
    log("candidate background workers promoted")


def start_previous_container(container: str) -> None:
    result = docker("inspect", "--format", "{{.State.Running}}", container, check=False)
    if result.returncode != 0:
        raise ReleaseError(f"rollback container not found: {container}")
    if result.stdout.strip() != "true":
        docker("start", container)
    wait_container_healthy(container)


def emergency_recover(args: argparse.Namespace, state: dict[str, Any]) -> None:
    previous_container = str(state.get("active_container", DEFAULT_ACTIVE_CONTAINER))
    previous_port = int(state.get("active_port", 8080))
    candidate = str(state.get("candidate_container", ""))
    try:
        start_previous_container(previous_container)
        switch_upstream(args, previous_port, str(state.get("active_runtime_version", "")))
        smoke(DEFAULT_PUBLIC_URL, str(state.get("active_runtime_version", "")) or None)
        if candidate:
            docker("stop", candidate, check=False)
        log("emergency recovery completed; previous site is serving")
    except Exception as recovery_error:
        raise ReleaseError(f"automatic recovery FAILED: {recovery_error}") from recovery_error


def perform_switch(args: argparse.Namespace) -> None:
    require_approval(args)
    manifest = preflight(args)
    verify_staging_evidence(manifest, Path(args.evidence))
    state_dir = Path(args.state_dir)
    state = read_state(state_dir)
    state.setdefault("active_container", DEFAULT_ACTIVE_CONTAINER)
    state.setdefault("active_port", 8080)
    state.setdefault("active_runtime_version", manifest["previous_version"])
    state.setdefault("active_image", manifest["previous_image"])
    write_state(state_dir, state)
    if manifest["migrations"]:
        migration_marker = state_dir / "migrations" / f"{manifest['release_id']}.json"
        if not migration_marker.is_file():
            raise ReleaseError("release contains migrations but no completed migration marker")
    check_database_compatibility()
    notify_release_event(
        "update_started",
        f"墨尘AI 开始发布 {manifest['version']}，当前生产版本保持在线。",
        {
            "新版本": manifest["version"],
            "当前镜像": state["active_image"],
            "候选镜像": manifest["image"],
            "release_id": manifest["release_id"],
        },
    )

    candidate, candidate_port, token_path = stage_candidate(args, manifest)
    action_state = {
        **state,
        "candidate_container": candidate,
        "candidate_port": candidate_port,
    }
    try:
        switch_upstream(args, candidate_port, manifest["runtime_version"])
        for _ in range(max(1, args.soak_seconds // 3)):
            time.sleep(3)
            smoke(DEFAULT_PUBLIC_URL, manifest["runtime_version"])
        docker("stop", str(state["active_container"]))
        promote_workers(candidate_port, token_path)
        docker("update", "--restart", "unless-stopped", candidate)
        smoke(DEFAULT_PUBLIC_URL, manifest["runtime_version"])
    except Exception as exc:
        log(f"switch failed: {exc}")
        notify_release_event(
            "switch_failed",
            "墨尘AI 新版本切换失败，正在执行自动恢复。",
            {
                "新版本": manifest["version"],
                "错误": str(exc)[:500],
                "release_id": manifest["release_id"],
            },
        )
        emergency_recover(args, action_state)
        notify_release_event(
            "auto_rollback",
            "墨尘AI 已自动恢复到旧版本，站点由旧版本继续提供服务。",
            {
                "恢复版本": state.get("active_version", manifest["previous_version"]),
                "恢复镜像": state["active_image"],
                "release_id": manifest["release_id"],
            },
        )
        raise

    new_state = {
        "active_container": candidate,
        "active_port": candidate_port,
        "active_image": manifest["image"],
        "active_image_id": manifest["image_id"],
        "active_version": manifest["version"],
        "active_runtime_version": manifest["runtime_version"],
        "previous_container": state["active_container"],
        "previous_port": state["active_port"],
        "previous_image": state["active_image"],
        "previous_version": state.get("active_version", manifest["previous_version"]),
        "previous_runtime_version": state.get("active_runtime_version", manifest["previous_version"]),
        "last_release_id": manifest["release_id"],
        "last_switch_unix": int(time.time()),
    }
    write_state(state_dir, new_state)
    notify_release_event(
        "switch_success",
        "墨尘AI 新版本已完成流量切换和切换后验收。",
        {
            "新版本": manifest["version"],
            "新镜像": manifest["image"],
            "新实例端口": candidate_port,
            "release_id": manifest["release_id"],
        },
    )
    log("production switch completed; previous container and image retained")


def rollback(args: argparse.Namespace) -> None:
    require_approval(args)
    state_dir = Path(args.state_dir)
    state = read_state(state_dir)
    previous = str(state.get("previous_container", ""))
    previous_port = int(state.get("previous_port", 8080))
    previous_version = str(state.get("previous_runtime_version", ""))
    current = str(state.get("active_container", ""))
    if not previous:
        raise ReleaseError("no recorded previous container")
    start_previous_container(previous)
    switch_upstream(args, previous_port, previous_version)
    smoke(DEFAULT_PUBLIC_URL, previous_version or None)
    if current and current != previous:
        docker("stop", current, check=False)
    state.update(
        {
            "active_container": previous,
            "active_port": previous_port,
            "active_runtime_version": previous_version,
            "previous_container": current,
            "previous_port": state.get("active_port", 0),
            "previous_runtime_version": state.get("active_runtime_version", ""),
        }
    )
    write_state(state_dir, state)
    log("rollback completed")


def migrate(args: argparse.Namespace, manifest: dict[str, Any]) -> None:
    require_approval(args)
    if not args.evidence:
        raise ReleaseError("--evidence is required before applying production migrations")
    verify_staging_evidence(manifest, Path(args.evidence))
    verify_migrations(manifest)
    backup_sha = validate_backup(manifest, Path(args.backup) if args.backup else None)
    command = [
        "run",
        "--rm",
        "--network",
        DEFAULT_NETWORK,
        "-e",
        "MOCHENKE_INSTANCE_ROLE=active",
        "-e",
        "MOCHENKE_BACKGROUND_WORKERS=false",
        "-e",
        "MOCHENKE_SKIP_MIGRATIONS=false",
        "-e",
        "MOCHENKE_IN_APP_UPDATE=false",
        "--env-file",
        str(DEFAULT_ENV_FILE),
        manifest["image"],
        "/app/sub2api",
        "--migrate-only",
    ]
    docker(*command)
    marker = Path(args.state_dir) / "migrations" / f"{manifest['release_id']}.json"
    atomic_write(
        marker,
        json.dumps(
            {
                "release_id": manifest["release_id"],
                "backup_sha256": backup_sha,
                "migrations": manifest["migrations"],
                "applied_at": int(time.time()),
            },
            ensure_ascii=False,
            indent=2,
        )
        + "\n",
    )
    log("database migrations applied after backup and compatibility prechecks")


def status(args: argparse.Namespace) -> None:
    state = read_state(Path(args.state_dir))
    safe_keys = (
        "active_container",
        "active_port",
        "active_version",
        "active_runtime_version",
        "previous_container",
        "previous_port",
        "last_release_id",
        "last_switch_unix",
    )
    print(json.dumps({key: state.get(key) for key in safe_keys if key in state}, ensure_ascii=False, indent=2))


def parser() -> argparse.ArgumentParser:
    root = argparse.ArgumentParser(description="Mochenke staging-gated blue/green release controller")
    root.add_argument("--state-dir", default=str(DEFAULT_STATE_DIR))
    root.add_argument("--manifest")
    root.add_argument("--backup")
    root.add_argument("--evidence")
    root.add_argument("--min-free-mib", type=int, default=512)
    root.add_argument("--soak-seconds", type=int, default=30)
    root.add_argument("--approve-production-update", action="store_true")
    sub = root.add_subparsers(dest="command", required=True)
    sub.add_parser("validate")
    sub.add_parser("preflight")
    sub.add_parser("install-nginx")
    sub.add_parser("stage")
    sub.add_parser("switch")
    sub.add_parser("rollback")
    sub.add_parser("migrate")
    sub.add_parser("check-database")
    sub.add_parser("status")
    return root


def main() -> int:
    args = parser().parse_args()
    mail_alert.load_environment_file()
    try:
        if args.command == "validate":
            if not args.manifest:
                raise ReleaseError("--manifest is required")
            manifest = validate_manifest(Path(args.manifest))
            log(f"manifest valid: {manifest['release_id']}")
            return 0
        if args.command == "preflight":
            preflight(args)
            return 0
        if args.command == "install-nginx":
            install_nginx(args)
            return 0
        if args.command == "stage":
            manifest = validate_manifest(Path(args.manifest)) if args.manifest else None
            if manifest is None:
                raise ReleaseError("--manifest is required")
            check_disk(args.min_free_mib)
            stage_candidate(args, manifest)
            return 0
        if args.command == "switch":
            perform_switch(args)
            return 0
        if args.command == "rollback":
            rollback(args)
            return 0
        if args.command == "migrate":
            manifest = preflight(args)
            migrate(args, manifest)
            return 0
        if args.command == "check-database":
            check_database_compatibility()
            return 0
        if args.command == "status":
            status(args)
            return 0
        raise ReleaseError(f"unknown command: {args.command}")
    except ReleaseError as exc:
        print(f"[mochenke-release] ERROR: {exc}", file=sys.stderr)
        return 2
    except subprocess.CalledProcessError as exc:
        print(f"[mochenke-release] ERROR: command failed with exit {exc.returncode}", file=sys.stderr)
        return exc.returncode or 2
    except Exception as exc:
        print(f"[mochenke-release] ERROR: {exc}", file=sys.stderr)
        return 2


if __name__ == "__main__":
    raise SystemExit(main())
