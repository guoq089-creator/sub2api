#!/bin/sh
set -eu

umask 077
install -d -m 700 /etc/mochenke /var/lib/mochenke-monitor /var/log/mochenke-monitor /opt/mochenke-release
echo "alert-env: directories ready" >&2

tmp="$(mktemp)"
trap 'rm -f "$tmp"' EXIT

docker exec -i sub2api-postgres psql -U sub2api -d sub2api -At -F '|' >"$tmp" <<'SQL'
SELECT key, value
FROM settings
WHERE key IN (
  'smtp_host',
  'smtp_port',
  'smtp_username',
  'smtp_password',
  'smtp_from',
  'smtp_from_name',
  'smtp_use_tls'
)
ORDER BY key;
SQL
echo "alert-env: SMTP settings loaded" >&2

setting() {
  awk -F '|' -v key="$1" '$1 == key {print $2}' "$tmp"
}

host="$(setting smtp_host)"
port="$(setting smtp_port)"
username="$(setting smtp_username)"
password="$(setting smtp_password)"
sender="$(setting smtp_from)"
sender_name="$(setting smtp_from_name)"
use_tls="$(setting smtp_use_tls)"
recipient="$(docker exec sub2api-postgres psql -U sub2api -d sub2api -Atc \
  "SELECT email FROM users WHERE role = 'admin' AND status = 'active' ORDER BY id LIMIT 1")"
echo "alert-env: values parsed" >&2

for pair in \
  "host:$host" \
  "port:$port" \
  "username:$username" \
  "password:$password" \
  "sender:$sender" \
  "recipient:$recipient"
do
  name="${pair%%:*}"
  value="${pair#*:}"
  if [ -z "$value" ]; then
    echo "alert-env: required value missing: $name" >&2
    exit 1
  fi
done
echo "alert-env: required values present" >&2

printf \
  'MOCHENKE_ALERT_SMTP_HOST=%s\nMOCHENKE_ALERT_SMTP_PORT=%s\nMOCHENKE_ALERT_SMTP_USERNAME=%s\nMOCHENKE_ALERT_SMTP_PASSWORD=%s\nMOCHENKE_ALERT_SMTP_FROM=%s\nMOCHENKE_ALERT_SMTP_FROM_NAME=%s\nMOCHENKE_ALERT_SMTP_USE_TLS=%s\nMOCHENKE_ALERT_TO=%s\n' \
  "$host" "$port" "$username" "$password" "$sender" "$sender_name" "$use_tls" "$recipient" \
  > /etc/mochenke/alerts.env

chmod 600 /etc/mochenke/alerts.env
test -s /etc/mochenke/alerts.env
echo "alert-env: file written" >&2
stat -c '%a %s' /etc/mochenke/alerts.env
