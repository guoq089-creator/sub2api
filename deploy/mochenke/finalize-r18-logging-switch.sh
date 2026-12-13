#!/bin/sh
set -eu

state_dir=/root/mochenke-r18-logging-deploy/runtime
token_file="$state_dir/promotion-token"
previous_upstream="$state_dir/active-upstream.previous"
upstream_file=/etc/nginx/mochenke/active-upstream.conf

public_check() {
  curl -fsS -o /dev/null https://mochenke.cc/health
  curl -fsS -o /dev/null https://mochenke.cc/home
  curl -fsS -o /dev/null https://mochenke.cc/login
  curl -fsS -o /dev/null https://mochenke.cc/model-plaza
  python3 - <<'PY'
import json
import urllib.request

with urllib.request.urlopen("https://mochenke.cc/api/v1/settings/public", timeout=15) as response:
    settings = json.loads(response.read())
assert settings.get("code") == 0
assert (settings.get("data") or {}).get("version") == "0.2.27"
assert (settings.get("data") or {}).get("payment_enabled") is False

with urllib.request.urlopen("https://mochenke.cc/api/v1/model-plaza", timeout=15) as response:
    plaza = json.loads(response.read())
assert plaza.get("code") == 0
groups = (plaza.get("data") or {}).get("groups") or []
names = {model["name"] for group in groups for model in group.get("models") or []}
assert len(groups) == 10
assert sum(len(group.get("models") or []) for group in groups) == 210
assert len(names) == 53
PY
}

wait_healthy() {
  name="$1"
  i=0
  while [ "$i" -lt 60 ]; do
    status="$(docker inspect "$name" --format '{{if .State.Health}}{{.State.Health.Status}}{{else}}{{.State.Status}}{{end}}' 2>/dev/null || echo missing)"
    [ "$status" = "healthy" ] && return 0
    [ "$status" = "unhealthy" ] || [ "$status" = "exited" ] && return 1
    i=$((i + 1))
    sleep 2
  done
  return 1
}

restore_old() {
  reason="$1"
  echo "finalize failed: $reason" >&2
  cp -a "$previous_upstream" "$upstream_file"
  nginx -t
  nginx -s reload
  docker stop -t 30 mochenke-r18-logging >/dev/null 2>&1 || true
  docker start mochenke-r18-standby >/dev/null 2>&1 || true
  wait_healthy mochenke-r18-standby ||
    { echo "old r18 did not become healthy" >&2; exit 1; }
  python3 /opt/mochenke-release/mail_alert.py \
    --event auto_rollback \
    --summary "r18 日志修复最终验收失败后已恢复原 r18 容器和 18083 upstream。" \
    --record /var/log/mochenke-monitor/delivery.jsonl || true
  exit 1
}

curl -fsS -o /dev/null http://127.0.0.1:18084/health ||
  restore_old "logging candidate direct health failed"
test -s "$token_file" || restore_old "promotion token missing"

for i in 1 2 3 4 5; do
  sleep 3
  public_check || restore_old "public checks failed before finalization at iteration $i"
done

docker stop -t 30 mochenke-r18-standby >/dev/null
[ "$(docker inspect mochenke-r18-standby --format '{{.State.Status}}')" = "exited" ] ||
  restore_old "old r18 did not stop cleanly"

promotion="$(curl -fsS -X POST \
  -H "X-Mochenke-Release-Token: $(cat "$token_file")" \
  http://127.0.0.1:18084/internal/mochenke/release/promote-workers)"
echo "$promotion" | grep -q '"promoted":true' ||
  restore_old "worker promotion failed"
[ -s "$state_dir/workers-promoted" ] ||
  restore_old "worker promotion marker missing"

docker update --restart unless-stopped mochenke-r18-logging >/dev/null

for i in 1 2 3 4 5 6; do
  sleep 5
  public_check || restore_old "public checks failed after promotion at iteration $i"
done

python3 /opt/mochenke-release/mail_alert.py \
  --event switch_success \
  --summary "r18 日志配置修复已完成；新 r18 使用 10m×3 压缩日志并接管流量与后台任务，旧 r18 和回滚材料完整保留。" \
  --record /var/log/mochenke-monitor/delivery.jsonl

echo "finalize=success old_r18=stopped new_r18=active workers=promoted public_checks=6"
