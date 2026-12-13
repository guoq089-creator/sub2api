#!/bin/sh
set -eu

root=/root/mochenke-r17-deploy
token_file="$root/runtime/promotion-token"
candidate_data="$root/candidate-data"

install -d -m 700 "$root/runtime" "$candidate_data"
chown 1000:1000 "$candidate_data"
chown 1000:1000 "$root/runtime"
if [ ! -f "$candidate_data/.installed" ]; then
  cp -a /root/data/. "$candidate_data/"
fi
umask 077
if [ ! -s "$token_file" ]; then
  openssl rand -hex 32 > "$token_file"
fi
chmod 600 "$token_file"

MOCHENKE_CANDIDATE_PROMOTION_TOKEN="$(cat "$token_file")" \
  docker compose --env-file /root/.env \
  -f "$root/docker-compose.r17-candidate.yml" \
  up -d --no-build --pull never --no-deps sub2api-candidate

i=0
while [ "$i" -lt 60 ]; do
  status="$(docker inspect mochenke-r17-candidate --format '{{if .State.Health}}{{.State.Health.Status}}{{else}}{{.State.Status}}{{end}}')"
  if [ "$status" = "healthy" ]; then
    echo "candidate=healthy"
    exit 0
  fi
  if [ "$status" = "unhealthy" ] || [ "$status" = "exited" ]; then
    docker logs --tail 120 mochenke-r17-candidate
    exit 1
  fi
  i=$((i + 1))
  sleep 2
done

docker logs --tail 120 mochenke-r17-candidate
exit 1
