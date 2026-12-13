#!/bin/sh
set -eu

state_dir=/root/mochenke-r18-deploy/runtime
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
data = settings.get("data") or {}
assert data.get("version") == "0.2.27"
assert data.get("payment_enabled") is False

with urllib.request.urlopen("https://mochenke.cc/api/v1/model-plaza", timeout=15) as response:
    plaza = json.loads(response.read())
assert plaza.get("code") == 0
groups = (plaza.get("data") or {}).get("groups") or []
assert len(groups) == 10
assert sum(len(group.get("models") or []) for group in groups) == 210
assert len({model["name"] for group in groups for model in group.get("models") or []}) == 53
PY
}

wait_container_healthy() {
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

restore_r17() {
  reason="$1"
  echo "finalize failed: $reason" >&2
  python3 /opt/mochenke-release/mail_alert.py \
    --event switch_failed \
    --summary "r18 最终切换失败：$reason；正在恢复 r17。" \
    --record /var/log/mochenke-monitor/delivery.jsonl || true
  docker start mochenke-r17-candidate >/dev/null 2>&1 || true
  wait_container_healthy mochenke-r17-candidate ||
    { echo "r17 did not become healthy" >&2; exit 1; }
  cp -a "$previous_upstream" "$upstream_file"
  nginx -t
  nginx -s reload
  python3 /opt/mochenke-release/mail_alert.py \
    --event auto_rollback \
    --summary "r18 最终切换失败后已恢复 r17 upstream，公网继续由 r17 服务。" \
    --record /var/log/mochenke-monitor/delivery.jsonl || true
  exit 1
}

curl -fsS -o /dev/null http://127.0.0.1:18083/health ||
  restore_r17 "r18 direct health failed before finalization"
test -s "$token_file" || restore_r17 "promotion token missing"
docker exec mochenke-r18-standby test -w /run/mochenke-release ||
  restore_r17 "r18 cannot persist worker promotion state"

for i in 1 2 3 4 5; do
  sleep 5
  public_check || restore_r17 "public checks failed before worker promotion at iteration $i"
done

promotion="$(curl -fsS -X POST \
  -H "X-Mochenke-Release-Token: $(cat "$token_file")" \
  http://127.0.0.1:18083/internal/mochenke/release/promote-workers)"
echo "$promotion" | grep -q '"promoted":true' ||
  restore_r17 "worker promotion failed"
[ -s "$state_dir/workers-promoted" ] ||
  restore_r17 "worker promotion marker was not persisted"

docker stop -t 30 mochenke-r17-candidate >/dev/null
[ "$(docker inspect mochenke-r17-candidate --format '{{.State.Status}}')" = "exited" ] ||
  restore_r17 "r17 did not stop cleanly"

docker update --restart unless-stopped mochenke-r18-standby >/dev/null

for i in 1 2 3 4 5 6; do
  sleep 5
  public_check || restore_r17 "public checks failed after stopping r17 at iteration $i"
done

python3 /opt/mochenke-release/mail_alert.py \
  --event switch_success \
  --summary "r18 首次生产切换已完成；r17 已停止但镜像、Compose 和回滚材料完整保留，r18 已接管流量和后台任务。" \
  --record /var/log/mochenke-monitor/delivery.jsonl

echo "finalize=success r17=stopped r18=active workers=promoted public_checks=6"
