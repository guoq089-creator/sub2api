#!/bin/sh
set -eu

config=/etc/nginx/sites-available/sub2api
backup_dir=/root/mochenke-r17-deploy/backups
timestamp="$(date +%Y%m%d-%H%M%S)"

test "$(grep -c 'proxy_pass http://127.0.0.1:8080;' "$config")" -eq 1
install -d -m 700 "$backup_dir"
cp -a "$config" "$backup_dir/sub2api.nginx-before-bluegreen-$timestamp"

if [ "${1:-}" != "--apply" ]; then
  echo "DRY-RUN: backup created at $backup_dir/sub2api.nginx-before-bluegreen-$timestamp"
  echo "DRY-RUN: live Nginx configuration was not modified"
  exit 0
fi

upstream_file=/etc/nginx/mochenke/active-upstream.conf
install -d -m 755 /etc/nginx/mochenke
cp /root/mochenke-r17-deploy/nginx-active-upstream.conf "$upstream_file"
sed -i \
  -e '1i include /etc/nginx/mochenke/active-upstream.conf;' \
  -e 's#proxy_pass http://127.0.0.1:8080;#proxy_pass http://mochenke_active;#' \
  "$config"
if ! nginx -t; then
  cp -a "$backup_dir/sub2api.nginx-before-bluegreen-$timestamp" "$config"
  nginx -t
  exit 1
fi
nginx -s reload
echo "APPLIED: Nginx now uses managed active upstream"
