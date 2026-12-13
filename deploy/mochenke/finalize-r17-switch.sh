#!/bin/sh
set -eu

state_dir=/root/mochenke-r17-deploy/runtime
token_file="$state_dir/promotion-token"
old_version=0.2.27-mochenke-r14-model-allowlist

public_health() {
  curl -fsS -o /dev/null https://mochenke.cc/health
}

wait_container_healthy() {
  name="$1"
  i=0
  while [ "$i" -lt 60 ]; do
    status="$(docker inspect "$name" --format '{{if .State.Health}}{{.State.Health.Status}}{{else}}{{.State.Status}}{{end}}')"
    [ "$status" = "healthy" ] && return 0
    [ "$status" = "unhealthy" ] || [ "$status" = "exited" ] && return 1
    i=$((i + 1))
    sleep 2
  done
  return 1
}

recover_old() {
  reason="$1"
  echo "finalize failed: $reason" >&2
  python3 /opt/mochenke-release/mail_alert.py \
    --event switch_failed \
    --summary "r17 最终切换失败：$reason；正在恢复 r16。" \
    --record /var/log/mochenke-monitor/delivery.jsonl || true
  docker start sub2api >/dev/null
  wait_container_healthy sub2api || {
    echo "r16 did not become healthy" >&2
    exit 1
  }
  /root/mochenke-r17-deploy/switch-nginx-upstream.sh 8080 "$old_version"
  docker stop -t 30 mochenke-r17-candidate >/dev/null 2>&1 || true
  python3 /opt/mochenke-release/mail_alert.py \
    --event auto_rollback \
    --summary "r17 最终切换失败后已恢复 r16，公网继续由旧版本服务。" \
    --record /var/log/mochenke-monitor/delivery.jsonl || true
  exit 1
}

curl -fsS -o /dev/null http://127.0.0.1:18082/health ||
  recover_old "r17 direct health failed before finalization"
public_health || recover_old "public health failed before finalization"
test -s "$token_file" || recover_old "promotion token missing"
docker exec mochenke-r17-candidate test -w /run/mochenke-release ||
  recover_old "candidate cannot persist worker promotion state"

docker stop -t 30 sub2api >/dev/null
[ "$(docker inspect sub2api --format '{{.State.Status}}')" = "exited" ] ||
  recover_old "r16 did not stop cleanly"

for i in 1 2 3 4 5; do
  sleep 2
  public_health || recover_old "public health failed after stopping r16"
done

promotion="$(curl -fsS -X POST \
  -H "X-Mochenke-Release-Token: $(cat "$token_file")" \
  http://127.0.0.1:18082/internal/mochenke/release/promote-workers)"
echo "$promotion" | grep -q '"promoted":true' ||
  recover_old "worker promotion failed"
[ -s "$state_dir/workers-promoted" ] ||
  recover_old "worker promotion marker was not persisted"

docker update --restart unless-stopped mochenke-r17-candidate >/dev/null
rm -f "$token_file"

for i in 1 2 3 4 5 6; do
  public_health || recover_old "public health failed after worker promotion"
  curl -fsS -o /dev/null https://mochenke.cc/home ||
    recover_old "public homepage failed after worker promotion"
  curl -fsS -o /dev/null https://mochenke.cc/login ||
    recover_old "public login failed after worker promotion"
  python3 - <<'PY' || recover_old "public API failed after worker promotion"
import json
import urllib.request

with urllib.request.urlopen("https://mochenke.cc/api/v1/settings/public", timeout=15) as response:
    settings = json.loads(response.read())
assert settings["code"] == 0
assert settings["data"]["version"] == "0.2.27"
assert settings["data"]["payment_enabled"] is False

with urllib.request.urlopen("https://mochenke.cc/api/v1/model-plaza", timeout=15) as response:
    plaza = json.loads(response.read())
assert plaza["code"] == 0
assert plaza["data"]["groups"]
PY
  sleep 5
done

python3 /opt/mochenke-release/mail_alert.py \
  --event switch_success \
  --summary "r17 首次生产切换已完成；r16 已停止但完整保留，r17 已接管流量和后台任务。" \
  --record /var/log/mochenke-monitor/delivery.jsonl

echo "finalize=success r16=stopped r17=active workers=promoted public_checks=6"
