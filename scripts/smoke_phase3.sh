#!/usr/bin/env bash
set -euo pipefail

DESK="${1:-./build/desk}"
TMP_DIR="$(mktemp -d /tmp/desk-phase3.XXXXXX)"
STATE_DB="$TMP_DIR/state.db"
CFG_FILE="$TMP_DIR/config.dcf"
OP_PID=""

cleanup() {
  if [[ -n "$OP_PID" ]]; then
    kill "$OP_PID" 2>/dev/null || true
    wait "$OP_PID" 2>/dev/null || true
  fi
  "$DESK" down --state "$STATE_DB" >/dev/null 2>&1 || true
  rm -rf "$TMP_DIR"
}
trap cleanup EXIT

export DESK_CONFIG="$CFG_FILE"

echo "==> 1. Context management (~/.desk/config.dcf via DESK_CONFIG)"
"$DESK" context set dev --state "$STATE_DB"
"$DESK" context use dev
[[ "$("$DESK" context current)" == "dev" ]]
"$DESK" context list | grep '\* dev' >/dev/null

echo "==> 2. Start live external HTTP Operator plugin (redis CRD)"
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

python3 "$TMP_DIR/redis_operator.py" 17922 &
OP_PID=$!
sleep 0.3

"$DESK" operator register redis http://127.0.0.1:17922 --state "$STATE_DB"
"$DESK" operator list --state "$STATE_DB" | grep 'redis.*\[http\]' >/dev/null

echo "==> 3. Apply cluster with built-in postgres CRD + external HTTP redis CRD (using active context!)"
cat > "$TMP_DIR/app.dcf" <<DCF
name = phase3-demo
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

# Note: no --state flag passed! Active context `dev` supplies it automatically.
"$DESK" apply "$TMP_DIR/app.dcf"

echo "==> 4. kubectl-style get / describe / exec"
"$DESK" get workloads | grep 'app/web' >/dev/null
"$DESK" get workloads | grep 'data/pg-main' >/dev/null
"$DESK" get workloads | grep 'data/redis-cache' >/dev/null
"$DESK" get pods | grep 'data/pg-main.*running.*healthy=yes' >/dev/null
"$DESK" get resources | grep 'postgres/main.*Ready' >/dev/null
"$DESK" get resources | grep 'redis/cache.*Ready' >/dev/null
"$DESK" get secrets | grep 'data/pg-main-password' >/dev/null
"$DESK" get secrets | grep 'data/redis-cache-auth' >/dev/null
"$DESK" describe postgres/main | grep 'Children:  data/pg-main' >/dev/null
"$DESK" describe app/web | grep 'Workload:  app/web' >/dev/null

EXEC_OUT="$("$DESK" exec app/web -- /bin/echo hello-exec)"
[[ "$EXEC_OUT" == "hello-exec" ]]

echo "==> 5. Built-in k9s-style TUI snapshot (desk ui --once)"
UI_OUT="$("$DESK" ui --once)"
echo "$UI_OUT"
echo "$UI_OUT" | grep 'DESK  cluster=phase3-demo' >/dev/null
echo "$UI_OUT" | grep 'Workloads(3)' >/dev/null
echo "$UI_OUT" | grep 'Resources(2)' >/dev/null

echo "==> 6. Teardown via active context"
"$DESK" down | grep 'stopped 3 managed instance' >/dev/null

echo "==> 7. DCF Package Manager (desk pkg add / list / install with SHA-256 desk.lock)"
mkdir -p "$TMP_DIR/pkg_src"
cat > "$TMP_DIR/pkg_src/base.dcf" <<DCF
name = pkg-worker
namespace = pkgns
runtime = process
cmd = [/bin/sh, "-c", "echo from-pkg && sleep 60"]
replicas = 1
DCF
"$DESK" pkg add mypkg "$TMP_DIR/pkg_src" --lock "$TMP_DIR/desk.lock" --dir "$TMP_DIR/packages"
"$DESK" pkg list --lock "$TMP_DIR/desk.lock" | grep 'mypkg.*rev=local' >/dev/null
"$DESK" pkg install --lock "$TMP_DIR/desk.lock" --dir "$TMP_DIR/packages" | grep 'verified sha256' >/dev/null
# A tampered source fails verification and leaves the verified install untouched.
cp "$TMP_DIR/pkg_src/base.dcf" "$TMP_DIR/base.dcf.orig"
echo '// tampered' >> "$TMP_DIR/pkg_src/base.dcf"
if "$DESK" pkg install --lock "$TMP_DIR/desk.lock" --dir "$TMP_DIR/packages" >"$TMP_DIR/pkg_bad.log" 2>&1; then
  echo "tampered package installed"; exit 1
fi
grep 'checksum mismatch' "$TMP_DIR/pkg_bad.log" >/dev/null
grep 'tampered' "$TMP_DIR/packages/mypkg/base.dcf" >/dev/null && { echo "unverified file copied into place"; exit 1; }
cp "$TMP_DIR/base.dcf.orig" "$TMP_DIR/pkg_src/base.dcf"
# A lock entry without a digest is an error, not "verified".
sed 's/sha256 = "[0-9a-f]*"/sha256 = ""/' "$TMP_DIR/desk.lock" > "$TMP_DIR/nosum.lock"
if "$DESK" pkg install --lock "$TMP_DIR/nosum.lock" --dir "$TMP_DIR/packages" >"$TMP_DIR/pkg_nosum.log" 2>&1; then
  echo "package without sha256 reported as verified"; exit 1
fi
grep 'has no sha256' "$TMP_DIR/pkg_nosum.log" >/dev/null
# Package names cannot escape the packages directory.
if "$DESK" pkg add ../escape "$TMP_DIR/pkg_src" --lock "$TMP_DIR/escape.lock" --dir "$TMP_DIR/packages" >/dev/null 2>&1; then
  echo "package name with '..' accepted"; exit 1
fi
[[ ! -e "$TMP_DIR/escape" ]]

echo "==> 8. GitOps sync controller (desk gitops --once against live Git repo)"
mkdir -p "$TMP_DIR/gitops_repo"
git -C "$TMP_DIR/gitops_repo" init -b main >/dev/null
cat > "$TMP_DIR/gitops_repo/cluster.dcf" <<DCF
name = gitops-demo
provider = local
workloads = [
  use "$TMP_DIR/packages/mypkg/base.dcf"
]
DCF
git -C "$TMP_DIR/gitops_repo" add cluster.dcf
git -C "$TMP_DIR/gitops_repo" -c user.name="test" -c user.email="test@example.com" commit -m "init" >/dev/null

"$DESK" gitops --repo "file://$TMP_DIR/gitops_repo" --branch main --path cluster.dcf \
  --dir "$TMP_DIR/gitops_checkout" --once --state "$STATE_DB" | grep 'changed=true' >/dev/null
"$DESK" get pods --state "$STATE_DB" | grep 'pkgns/pkg-worker.*running' >/dev/null
# Second sync is idempotent (changed=false)
"$DESK" gitops --repo "file://$TMP_DIR/gitops_repo" --branch main --path cluster.dcf \
  --dir "$TMP_DIR/gitops_checkout" --once --state "$STATE_DB" | grep 'changed=false' >/dev/null
"$DESK" down --state "$STATE_DB" | grep 'stopped 1 managed instance' >/dev/null

echo "PHASE 3 + KUBECTL + TUI + PKG + GITOPS SMOKE TEST PASSED!"
