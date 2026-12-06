#!/bin/sh
read -r req_line || true
path="$(printf '%s' "$req_line" | awk '{print $2}')"
[ -z "$path" ] && path="/"

hits=0
if [ -f /data/hits.txt ]; then
  hits="$(cat /data/hits.txt 2>/dev/null || echo 0)"
  hits=$((hits + 1))
  echo "$hits" > /data/hits.txt
fi

secret_ok="false"
[ -n "${API_TOKEN:-}" ] && secret_ok="true"

body="$(printf '{"app":"%s","release":"%s","path":"%s","hits":%d,"volume":"%s","secret_injected":%s,"host":"%s"}' \
  "${APP_NAME:-demo}" "${RELEASE:-v1}" "$path" "$hits" "${VOL_NAME:-none}" "$secret_ok" "$(hostname)")"

printf "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: %d\r\nConnection: close\r\n\r\n%s\n" \
  "$(( ${#body} + 1 ))" "$body"
