#!/bin/sh
set -eu

target_port="${1:?target port is required}"
expected_version="${2:?expected public version is required}"
upstream_file=/etc/nginx/mochenke/active-upstream.conf
state_dir=/root/mochenke-r18-deploy/runtime
previous_upstream="$state_dir/active-upstream.previous"
access_log=/var/log/nginx/access.log

case "$target_port" in
  18082|18083) ;;
  *) echo "unsupported target port: $target_port" >&2; exit 2 ;;
esac

install -d -m 700 "$state_dir"
cp -a "$upstream_file" "$previous_upstream"

restore_previous() {
  cp -a "$previous_upstream" "$upstream_file"
  nginx -t
  nginx -s reload
  curl -fsS -o /dev/null https://mochenke.cc/health || true
}

fail_and_restore() {
  reason="$1"
  echo "switch failed: $reason" >&2
  python3 /opt/mochenke-release/mail_alert.py \
    --event switch_failed \
    --summary "r18 切换检查失败：$reason" \
    --record /var/log/mochenke-monitor/delivery.jsonl || true
  restore_previous
  python3 /opt/mochenke-release/mail_alert.py \
    --event auto_rollback \
    --summary "r18 切换失败后已恢复 r17 upstream，公网继续由旧版本服务。" \
    --record /var/log/mochenke-monitor/delivery.jsonl || true
  exit 1
}

curl -fsS -o /dev/null "http://127.0.0.1:${target_port}/health" ||
  fail_and_restore "target instance health check failed before switch"

python3 - "$target_port" "$upstream_file" <<'PY'
import pathlib
import sys

port = int(sys.argv[1])
path = pathlib.Path(sys.argv[2])
content = (
    "upstream mochenke_active {\n"
    f"    server 127.0.0.1:{port} max_fails=2 fail_timeout=5s;\n"
    "    keepalive 32;\n"
    "}\n"
)
temporary = path.with_suffix(".next")
temporary.write_text(content, encoding="utf-8")
temporary.chmod(0o600)
temporary.replace(path)
PY

if ! nginx -t; then
  fail_and_restore "nginx configuration test failed"
fi

start_line=0
if [ -f "$access_log" ]; then
  start_line="$(wc -l < "$access_log")"
fi

nginx -s reload

i=0
while [ "$i" -lt 12 ]; do
  i=$((i + 1))
  sleep 5
  for path in /health /home /login /model-plaza; do
    curl -fsS -o /dev/null "https://mochenke.cc$path" ||
      fail_and_restore "public $path check failed at iteration $i"
  done
  python3 - "$expected_version" <<'PY' ||
import json
import sys
import urllib.request

expected = sys.argv[1]
with urllib.request.urlopen("https://mochenke.cc/api/v1/settings/public", timeout=15) as response:
    payload = json.loads(response.read())
data = payload.get("data") or {}
assert payload.get("code") == 0
assert data.get("version") == expected, (data.get("version"), expected)
assert data.get("payment_enabled") is False
PY
    fail_and_restore "public settings/version/payment check failed at iteration $i"
  python3 - <<'PY' ||
import json
import urllib.request

with urllib.request.urlopen("https://mochenke.cc/api/v1/model-plaza", timeout=15) as response:
    payload = json.loads(response.read())
assert payload.get("code") == 0
data = payload.get("data") or {}
groups = data.get("groups")
assert isinstance(groups, list) and len(groups) == 10
assert sum(len(group.get("models") or []) for group in groups) == 210
assert len({model["name"] for group in groups for model in group.get("models") or []}) == 53
PY
    fail_and_restore "public model catalog check failed at iteration $i"
done

if [ -f "$access_log" ]; then
  errors="$(tail -n +$((start_line + 1)) "$access_log" | awk '$9 ~ /^5/ {count++} END {print count+0}')"
  if [ "$errors" -gt 0 ]; then
    fail_and_restore "public HTTP 5xx observed after switch: $errors"
  fi
fi

echo "switch=success target=$target_port expected_version=$expected_version checks=12 public_5xx=0"
