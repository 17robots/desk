#!/usr/bin/env bash
# Operators and CRDs on a single node, driven through a saved context: the built-in postgres CRD,
# an external HTTP operator (redis), kubectl-style get / describe / exec, and the `desk ui` snapshot.
# Usage: scripts/smoke_operators.sh [path/to/desk]
# shellcheck source=smoke_lib.sh
. "$(dirname "$0")/smoke_lib.sh" "$@"

STATE_DB="$TMP_DIR/state.db"
export DESK_CONFIG="$TMP_DIR/config.dcf"
down_local() { "$DESK" down --state "$STATE_DB" >/dev/null 2>&1; }
SMOKE_CLEANUP=down_local
free_ports 1
OP_PORT="$FREE_PORTS"

echo "==> contexts (~/.desk/config.dcf via DESK_CONFIG)"
"$DESK" context set dev --state "$STATE_DB"
"$DESK" context use dev
[[ "$("$DESK" context current)" == "dev" ]] || fail "context current"
"$DESK" context list | grep '\* dev' >/dev/null || fail "context list does not mark dev current"

echo "==> external HTTP operator plugin (redis CRD)"
cat > "$TMP_DIR/redis_operator.py" <<'PY'
import http.server, json, sys

port = int(sys.argv[1])
SCHEMA = """maxmemory: size = 128MiB min 16MiB
port: u16 = 6379 min 1
"""

class Handler(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        if self.path == "/schema":
            body = SCHEMA.encode()
            self.send_response(200)
            self.send_header("Content-Type", "text/plain")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)
        else:
            self.send_response(404)
            self.end_headers()

    def do_POST(self):
        if self.path == "/reconcile":
            length = int(self.headers.get("Content-Length", "0"))
            req = json.loads(self.rfile.read(length).decode() or "{}")
            name = req.get("name", "cache")
            ns = req.get("namespace", "default")
            wl_dcf = f'''name = "redis-{name}"
namespace = "{ns}"
runtime = process
cmd = [/bin/sh, "-c", "echo redis-{name}-ready && sleep 60"]
replicas = 1
'''
            payload = {
                "phase": "Ready",
                "message": f"reconciled redis/{name} via HTTP operator",
                "workloads": [wl_dcf],
                "secrets": [{"name": f"redis-{name}-auth", "value": "redis-secret-token"}],
            }
            body = json.dumps(payload).encode()
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)
        else:
            self.send_response(404)
            self.end_headers()

    def log_message(self, fmt, *args):
        pass

http.server.HTTPServer(("127.0.0.1", port), Handler).serve_forever()
PY
python3 "$TMP_DIR/redis_operator.py" "$OP_PORT" &
PIDS="$PIDS $!"
wait_for 3 curl -sf "http://127.0.0.1:$OP_PORT/schema" || fail "operator did not start"
"$DESK" operator register redis "http://127.0.0.1:$OP_PORT" --state "$STATE_DB"
"$DESK" operator list --state "$STATE_DB" | grep 'redis.*\[http\]' >/dev/null || fail "operator list"

echo "==> apply the built-in postgres CRD and the external redis CRD (state from the active context)"
cat > "$TMP_DIR/app.dcf" <<DCF
name = operators-demo
provider = local
workloads = [
  {
    name = web
    namespace = app
    runtime = process
    cmd = [/bin/sh, "-c", "echo web-ok && sleep 60"]
    replicas = 1
  }
]
resources = [
  {
    kind = postgres
    name = main
    namespace = data
    spec {
      version = "16"
      replicas = 1
      storage = 10GB
      runtime = process
      cmd = [/bin/sh, "-c", "echo pg-main-stub-ok && sleep 60"]
    }
  }
  {
    kind = redis
    name = cache
    namespace = data
    spec {
      maxmemory = 256MiB
      port = 6379
    }
  }
]
DCF
# No --state: the active context `dev` supplies it.
"$DESK" apply "$TMP_DIR/app.dcf"

echo "==> kubectl-style get / describe / exec"
"$DESK" get workloads > "$TMP_DIR/workloads.out"
for w in app/web data/pg-main data/redis-cache; do
  grep "$w" "$TMP_DIR/workloads.out" >/dev/null || fail "get workloads lacks $w: $(cat "$TMP_DIR/workloads.out")"
done
"$DESK" get instances | grep 'data/pg-main.*running.*healthy=yes' >/dev/null || fail "get instances: pg-main not running and healthy"
"$DESK" get resources > "$TMP_DIR/resources.out"
grep 'postgres/main.*Ready' "$TMP_DIR/resources.out" >/dev/null || fail "postgres/main not Ready: $(cat "$TMP_DIR/resources.out")"
grep 'redis/cache.*Ready' "$TMP_DIR/resources.out" >/dev/null || fail "redis/cache not Ready: $(cat "$TMP_DIR/resources.out")"
"$DESK" get secrets > "$TMP_DIR/secrets.out"
grep 'data/pg-main-password' "$TMP_DIR/secrets.out" >/dev/null || fail "postgres CRD stored no password secret"
grep 'data/redis-cache-auth' "$TMP_DIR/secrets.out" >/dev/null || fail "operator secret not stored"
"$DESK" describe postgres/main | grep 'Children:  data/pg-main' >/dev/null || fail "describe postgres/main"
"$DESK" describe app/web | grep 'Workload:  app/web' >/dev/null || fail "describe app/web"
[[ "$("$DESK" exec app/web -- /bin/echo hello-exec)" == "hello-exec" ]] || fail "exec app/web"

echo "==> TUI snapshot (desk ui --once)"
UI_OUT="$("$DESK" ui --once)"
echo "$UI_OUT"
echo "$UI_OUT" | grep 'DESK  cluster=operators-demo' >/dev/null || fail "ui header"
echo "$UI_OUT" | grep 'Workloads(3)' >/dev/null || fail "ui workload count"
echo "$UI_OUT" | grep 'Resources(2)' >/dev/null || fail "ui resource count"

echo "==> teardown via the active context"
"$DESK" down | grep 'stopped 3 managed instance' >/dev/null || fail "down via context"

pass "OPERATORS SMOKE TEST PASSED!"
