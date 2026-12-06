#!/bin/sh
trap 'exit 0' TERM INT
PORT="${PORT:-18080}"
echo "boot app=${APP_NAME} release=${RELEASE:-v1} volume=${VOL_NAME:-none} port=${PORT}"
if [ -d /data ] && [ ! -f /data/hits.txt ]; then
  echo 0 > /data/hits.txt
fi
if [ -d /scratch ]; then
  echo "ready" > /scratch/status
fi
exec nc -lk -p "${PORT}" -e /srv/respond.sh
