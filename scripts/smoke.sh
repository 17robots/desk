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
# --value-env keeps the value out of the process arguments.
SMOKE_SECRET_VALUE="from-env-value" "$DESK" secret set env_secret --value-env SMOKE_SECRET_VALUE --ns default --state "$STATE_DB" >/dev/null
[ "$("$DESK" secret get env_secret --ns default --state "$STATE_DB" | tail -1)" = "from-env-value" ] || { echo "secret set --value-env failed" >&2; exit 1; }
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

echo "==> 9. container runtimes: crun instances are inspected via crun, crashed OCI containers are removed"
FAKE_BIN="$TMP_DIR/fakebin"
FAKE_STATE="$TMP_DIR/fakestate"
mkdir -p "$FAKE_BIN" "$FAKE_STATE"
cat > "$FAKE_BIN/crun" <<'SH'
#!/bin/sh
# Minimal fake crun: run -d --bundle DIR ID | state ID | kill ID SIG | delete -f ID
echo "crun $*" >> "$FAKE_STATE/calls.log"
case "$1" in
  run) for a in "$@"; do id="$a"; done; echo running > "$FAKE_STATE/crun-$id" ;;
  state) [ -f "$FAKE_STATE/crun-$2" ] || exit 1; printf '{"id":"%s","status":"%s"}\n' "$2" "$(cat "$FAKE_STATE/crun-$2")" ;;
  kill) [ -f "$FAKE_STATE/crun-$2" ] && echo stopped > "$FAKE_STATE/crun-$2" ;;
  delete) for a in "$@"; do id="$a"; done; rm -f "$FAKE_STATE/crun-$id" ;;
esac
exit 0
SH
cat > "$FAKE_BIN/podman" <<'SH'
#!/bin/sh
# Minimal fake podman: run --name N ... | inspect --format F IDS... | stop -t S ID | rm -f ID
echo "podman $*" >> "$FAKE_STATE/calls.log"
cmd="$1"; shift
case "$cmd" in
  run)
    name=""; prev=""
    for a in "$@"; do [ "$prev" = "--name" ] && name="$a"; prev="$a"; done
    echo true > "$FAKE_STATE/oci-$name"; echo "$name" ;;
  inspect)
    fmt="$2"; shift 2; rc=0
    for id in "$@"; do
      if [ -f "$FAKE_STATE/oci-$id" ]; then
        st="$(cat "$FAKE_STATE/oci-$id")"
        case "$fmt" in
          *Id*) echo "$id|/$id|$st" ;;
          *) if [ "$st" = true ]; then echo "true|0"; else echo "false|137"; fi ;;
        esac
      else rc=1; fi
    done
    exit $rc ;;
  stop) for a in "$@"; do id="$a"; done; [ -f "$FAKE_STATE/oci-$id" ] && echo false > "$FAKE_STATE/oci-$id" ;;
  rm) for a in "$@"; do id="$a"; done; rm -f "$FAKE_STATE/oci-$id" ;;
esac
exit 0
SH
# desk runs runtime CLIs with a minimal environment, so bake the state dir into the fakes.
sed -i.bak "s#\$FAKE_STATE#$FAKE_STATE#g" "$FAKE_BIN/crun" "$FAKE_BIN/podman"
rm -f "$FAKE_BIN"/*.bak
chmod +x "$FAKE_BIN/crun" "$FAKE_BIN/podman"
RT_DB="$TMP_DIR/rt/state.db"
cat > "$TMP_DIR/rt.dcf" <<DCF
name = rt-smoke
state = "$RT_DB"
workloads = [
  { name = boxed, namespace = rt, runtime = crun, image = "localhost/fake:1", cmd = [/bin/sleep, "60"] }
  { name = web, namespace = rt, runtime = oci, image = "localhost/fake:1" }
]
DCF
DESK_ABS="$(cd "$(dirname "$DESK")" && pwd)/$(basename "$DESK")"
(
  DESK="$DESK_ABS"
  cd "$TMP_DIR"
  export PATH="$FAKE_BIN:$PATH"
  "$DESK" apply "$TMP_DIR/rt.dcf" --state "$RT_DB" >/dev/null
  # Re-applying must adopt the running crun container, not start a duplicate.
  "$DESK" apply "$TMP_DIR/rt.dcf" --state "$RT_DB" >/dev/null
  [[ "$(grep -c '^crun run' "$FAKE_STATE/calls.log")" -eq 1 ]]
  [[ "$("$DESK" status --state "$RT_DB" | grep -c 'rt/boxed')" -eq 1 ]]
  # Crash the OCI container: the next apply removes it before forgetting its row.
  OLD_CID="$(ls "$FAKE_STATE" | sed -n 's/^oci-//p' | head -n 1)"
  [[ -n "$OLD_CID" ]]
  echo false > "$FAKE_STATE/oci-$OLD_CID"
  echo "---crash---" >> "$FAKE_STATE/calls.log"
  "$DESK" apply "$TMP_DIR/rt.dcf" --state "$RT_DB" >/dev/null
  sed -n '/^---crash---$/,$p' "$FAKE_STATE/calls.log" | grep "^podman rm -f $OLD_CID\$" >/dev/null
  [[ "$("$DESK" status --state "$RT_DB" | grep -c 'rt/web.*running')" -eq 1 ]]
  "$DESK" down --state "$RT_DB" >/dev/null
)

echo "==> 10. control-plane security boundaries (scripts/smoke_security.sh)"
"$(dirname "$0")/smoke_security.sh" "$DESK"

echo "SMOKE TEST PASSED!"
