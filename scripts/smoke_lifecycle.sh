#!/usr/bin/env bash
# Single-node lifecycle with the process runtime and a local state store: validate and resolve,
# `--help` everywhere, encrypted secrets, diff / apply / update / rollback / history, the
# `desk dev` ingress proxy, and down.
# Usage: scripts/smoke_lifecycle.sh [path/to/desk]
# shellcheck source=smoke_lib.sh
. "$(dirname "$0")/smoke_lib.sh" "$@"

STATE_DB="$TMP_DIR/state.db"
free_ports 2
read -r ING_PORT APP_PORT <<<"$FREE_PORTS"
down_local() { "$DESK" down --state "$STATE_DB" >/dev/null 2>&1; }
SMOKE_CLEANUP=down_local

echo "==> version / validate / resolve"
"$DESK" version
"$DESK" validate "$REPO/examples/local.dcf"
"$DESK" validate "$REPO/examples/prod_cluster.dcf"
"$DESK" resolve "$REPO/examples/prod_cluster.dcf" | grep 'replicas = 4' >/dev/null || fail "resolve lost replicas = 4"

echo "==> every subcommand answers --help/-h with usage, exit 0 and no side effects"
HELP_DIR="$TMP_DIR/help"
mkdir -p "$HELP_DIR"
HELP_CMDS="$("$DESK" help | sed -n 's/^  desk \([a-z-]*\).*/\1/p')"
HELP_SUBS="secret_set context_use operator_init snapshot_push federation_apply token_mint pkg_add volumes_expand policy_check rollout_status mesh_config"
for c in $HELP_CMDS $HELP_SUBS; do
  for flag in --help -h; do
    out="$TMP_DIR/help.out"
    # Run in an empty directory with an empty HOME: nothing may be created, nothing may listen.
    read -r -a sub <<<"${c//_/ }"
    ( cd "$HELP_DIR" && HOME="$HELP_DIR" DESK_TOKEN='' exec "$DESK" "${sub[@]}" "$flag" ) >"$out" 2>&1 &
    pid=$!
    n=0
    while kill -0 "$pid" 2>/dev/null && [ "$n" -lt 50 ]; do sleep 0.1; n=$((n + 1)); done
    if kill -0 "$pid" 2>/dev/null; then
      stop_pid "$pid"
      fail "desk $c $flag did not exit (it started something)"
    fi
    rc=0; wait "$pid" || rc=$?
    [ "$rc" -eq 0 ] || fail "desk $c $flag exited $rc: $(cat "$out")"
    grep -i 'usage' "$out" >/dev/null || fail "desk $c $flag printed no usage: $(cat "$out")"
    [ -z "$(ls -A "$HELP_DIR")" ] || fail "desk $c $flag created files: $(ls -A "$HELP_DIR")"
  done
done

echo "==> encrypted secrets"
"$DESK" secret set greeting_secret "hello-from-secret" --ns default --state "$STATE_DB"
# --value-env keeps the value out of the process arguments.
SMOKE_SECRET_VALUE="from-env-value" "$DESK" secret set env_secret --value-env SMOKE_SECRET_VALUE --ns default --state "$STATE_DB" >/dev/null
[ "$("$DESK" secret get env_secret --ns default --state "$STATE_DB" | tail -1)" = "from-env-value" ] || fail "secret set --value-env"
"$DESK" secret list --state "$STATE_DB" | grep 'default/greeting_secret' >/dev/null || fail "secret list"
[ "$("$DESK" secret get greeting_secret --ns default --state "$STATE_DB")" = "hello-from-secret" ] || fail "secret get"

cat > "$TMP_DIR/server.py" <<'PY'
import http.server, os, sys

ver = os.environ.get("APP_VERSION", "unknown")
sec = os.environ.get("GREETING_SECRET", "missing")
port = int(os.environ["PORT"])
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
  ingress_port = $ING_PORT
}
workloads = [
  {
    name = web
    runtime = process
    cmd = [python3, "$TMP_DIR/server.py"]
    replicas = 1
    ports {
      http = $APP_PORT
    }
    env {
      PORT = "$APP_PORT"
      APP_VERSION = v1
    }
    secrets {
      GREETING_SECRET = greeting_secret
    }
    health {
      kind = http
      path = /healthz
      port = $APP_PORT
      interval = 1s
      timeout = 1s
    }
    ingress {
      host = localhost
      path = /
      port = $APP_PORT
    }
  }
]
DCF
sed 's/APP_VERSION = v1/APP_VERSION = v2/' "$TMP_DIR/v1.dcf" > "$TMP_DIR/v2.dcf"

echo "==> diff & apply v1"
"$DESK" diff "$TMP_DIR/v1.dcf" --state "$STATE_DB" | grep '1 create' >/dev/null || fail "diff before apply"
"$DESK" apply "$TMP_DIR/v1.dcf" --state "$STATE_DB"
"$DESK" status --state "$STATE_DB" | grep 'default/web.*running.*healthy=yes' >/dev/null || fail "web not running and healthy"
"$DESK" logs web --state "$STATE_DB" | grep 'booted version=v1 secret_ok=True' >/dev/null || fail "v1 boot log"

echo "==> idempotent diff (0 changes)"
"$DESK" diff "$TMP_DIR/v1.dcf" --state "$STATE_DB" | grep '0 create, 0 update, 0 scale, 0 delete, 1 unchanged' >/dev/null || fail "diff after apply"

echo "==> apply v2 (update)"
"$DESK" diff "$TMP_DIR/v2.dcf" --state "$STATE_DB" | grep '1 update' >/dev/null || fail "diff of v2"
"$DESK" apply "$TMP_DIR/v2.dcf" --state "$STATE_DB"
"$DESK" logs web --state "$STATE_DB" | grep 'booted version=v2 secret_ok=True' >/dev/null || fail "v2 boot log"

echo "==> rollback requires --yes on non-TTY and restores v1 with --yes"
rb_rc=0
"$DESK" rollback --state "$STATE_DB" </dev/null >/dev/null 2>&1 || rb_rc=$?
[ "$rb_rc" -eq 2 ] || fail "rollback without --yes should exit 2 (got $rb_rc)"
"$DESK" rollback --yes --state "$STATE_DB"
"$DESK" logs web --state "$STATE_DB" | grep 'booted version=v1 secret_ok=True' >/dev/null || fail "rollback boot log"
"$DESK" history --state "$STATE_DB" | grep 'rollback to rev 1' >/dev/null || fail "history lacks the rollback"

echo "==> live HTTP ingress proxy via desk dev"
"$DESK" dev "$TMP_DIR/v1.dcf" --state "$STATE_DB" --port "$ING_PORT" >"$TMP_DIR/dev.log" 2>&1 &
DEV_PID=$!
PIDS="$PIDS $DEV_PID"
wait_for 3 curl -sf "http://127.0.0.1:$ING_PORT/_desk/health" || true
curl -sf "http://127.0.0.1:$ING_PORT/_desk/health" | grep '"status":"ok"' >/dev/null || fail "desk dev health"
curl -sf "http://127.0.0.1:$ING_PORT/hello" | grep 'version=v1 path=/hello' >/dev/null || fail "desk dev proxy"
stop_pid "$DEV_PID"

echo "==> down"
"$DESK" down --state "$STATE_DB" | grep 'stopped 1 managed instance' >/dev/null || fail "down count"
"$DESK" status --state "$STATE_DB" | grep 'No managed instances.' >/dev/null || fail "status after down"

pass "LIFECYCLE SMOKE TEST PASSED!"
