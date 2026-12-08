#!/usr/bin/env bash
set -euo pipefail

DESK="${1:-./build/desk}"
TMP_DIR="$(mktemp -d /tmp/desk-smoke.XXXXXX)"
STATE_DB="$TMP_DIR/state.db"
DEV_PID=""

cleanup() {
  if [[ -n "$DEV_PID" ]]; then
    kill "$DEV_PID" 2>/dev/null || true
    wait "$DEV_PID" 2>/dev/null || true
  fi
  "$DESK" down --state "$STATE_DB" >/dev/null 2>&1 || true
  rm -rf "$TMP_DIR"
}
trap cleanup EXIT

echo "==> 1. version / validate / resolve"
"$DESK" version
"$DESK" validate examples/local.dcf
"$DESK" validate examples/prod_cluster.dcf
"$DESK" resolve examples/prod_cluster.dcf | grep 'replicas = 4' >/dev/null

echo "==> 2. encrypted secrets"
"$DESK" secret set greeting_secret "hello-from-secret" --ns default --state "$STATE_DB"
"$DESK" secret list --state "$STATE_DB" | grep 'default/greeting_secret' >/dev/null
GOT_SECRET="$("$DESK" secret get greeting_secret --ns default --state "$STATE_DB")"
[[ "$GOT_SECRET" == "hello-from-secret" ]]

cat > "$TMP_DIR/server.py" <<'PY'
import http.server, os, sys

ver = os.environ.get("APP_VERSION", "unknown")
sec = os.environ.get("GREETING_SECRET", "missing")
port = int(os.environ.get("PORT", "18911"))
print(f"booted version={ver} secret_ok={sec == 'hello-from-secret'}", flush=True)

class Handler(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        body = f"version={ver} path={self.path}\n".encode()
        self.send_response(200)
        self.send_header("Content-Type", "text/plain")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)
    def log_message(self, fmt, *args):
        pass

http.server.HTTPServer(("127.0.0.1", port), Handler).serve_forever()
PY

cat > "$TMP_DIR/v1.dcf" <<DCF
name = smoke-cluster
provider = local
network {
  ingress_port = 18910
}
workloads = [
  {
    name = web
    runtime = process
    cmd = [python3, "$TMP_DIR/server.py"]
    replicas = 1
    ports {
      http = 18911
    }
    env {
      PORT = "18911"
      APP_VERSION = v1
    }
    secrets {
      GREETING_SECRET = greeting_secret
    }
    health {
      kind = http
      path = /healthz
      port = 18911
      interval = 1s
      timeout = 1s
    }
    ingress {
      host = localhost
      path = /
      port = 18911
    }
  }
]
DCF

sed 's/APP_VERSION = v1/APP_VERSION = v2/' "$TMP_DIR/v1.dcf" > "$TMP_DIR/v2.dcf"

echo "==> 3. diff & apply v1"
"$DESK" diff "$TMP_DIR/v1.dcf" --state "$STATE_DB" | grep '1 create' >/dev/null
"$DESK" apply "$TMP_DIR/v1.dcf" --state "$STATE_DB"
"$DESK" status --state "$STATE_DB" | grep 'default/web.*running.*healthy=yes' >/dev/null
"$DESK" logs web --state "$STATE_DB" | grep 'booted version=v1 secret_ok=True' >/dev/null

echo "==> 4. idempotent diff (0 changes)"
"$DESK" diff "$TMP_DIR/v1.dcf" --state "$STATE_DB" | grep '0 create, 0 update, 0 scale, 0 delete, 1 unchanged' >/dev/null

echo "==> 5. apply v2 (update)"
"$DESK" diff "$TMP_DIR/v2.dcf" --state "$STATE_DB" | grep '1 update' >/dev/null
"$DESK" apply "$TMP_DIR/v2.dcf" --state "$STATE_DB"
"$DESK" logs web --state "$STATE_DB" | grep 'booted version=v2 secret_ok=True' >/dev/null

echo "==> 6. rollback to v1"
"$DESK" rollback --state "$STATE_DB"
"$DESK" logs web --state "$STATE_DB" | grep 'booted version=v1 secret_ok=True' >/dev/null
"$DESK" history --state "$STATE_DB" | grep 'rollback to rev 1' >/dev/null

echo "==> 7. live HTTP ingress proxy via desk dev"
"$DESK" dev "$TMP_DIR/v1.dcf" --state "$STATE_DB" --port 18910 >"$TMP_DIR/dev.log" 2>&1 &
DEV_PID=$!
for _ in $(seq 1 30); do
  if curl -sf http://127.0.0.1:18910/_desk/health >/dev/null 2>&1; then
    break
  fi
  sleep 0.1
done
curl -sf http://127.0.0.1:18910/_desk/health | grep '"status":"ok"' >/dev/null
curl -sf http://127.0.0.1:18910/hello | grep 'version=v1 path=/hello' >/dev/null
kill "$DEV_PID" 2>/dev/null || true
wait "$DEV_PID" 2>/dev/null || true
DEV_PID=""

echo "==> 8. down"
"$DESK" down --state "$STATE_DB" | grep 'stopped 1 managed instance' >/dev/null
"$DESK" status --state "$STATE_DB" | grep 'No managed instances.' >/dev/null

echo "SMOKE TEST PASSED!"
