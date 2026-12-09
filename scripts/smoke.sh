#!/usr/bin/env bash
set -euo pipefail

DESK="${1:-./build/desk}"
TMP_DIR="$(mktemp -d /tmp/desk-smoke.XXXXXX)"
STATE_DB="$TMP_DIR/state.db"
DEV_PID=""
PROBE_AGENT_PID=""
PROBE_SRV_PID=""
TGT_LISTEN_PID=""

cleanup() {
  for p in "$DEV_PID" "$PROBE_AGENT_PID" "$PROBE_SRV_PID" "$TGT_LISTEN_PID"; do
    if [[ -n "$p" ]]; then
      kill "$p" 2>/dev/null || true
      wait "$p" 2>/dev/null || true
    fi
  done
  "$DESK" down --state "$STATE_DB" >/dev/null 2>&1 || true
  rm -rf "$TMP_DIR"
}
trap cleanup EXIT

echo "==> 1. version / validate / resolve"
"$DESK" version
"$DESK" validate examples/local.dcf
"$DESK" validate examples/prod_cluster.dcf
"$DESK" resolve examples/prod_cluster.dcf | grep 'replicas = 4' >/dev/null

echo "==> 1b. every subcommand answers --help/-h with usage, exit 0 and no side effects"
HELP_DIR="$TMP_DIR/help"
mkdir -p "$HELP_DIR"
DESK_HELP="$(cd "$(dirname "$DESK")" && pwd)/$(basename "$DESK")"
HELP_CMDS="$("$DESK" help | sed -n 's/^  desk \([a-z-]*\).*/\1/p') top pf ctx op snap vol fed"
HELP_SUBS="secret_set context_use operator_init snapshot_push federation_apply token_mint pkg_add volumes_expand policy_check rollout_status mesh_config"
for c in $HELP_CMDS $HELP_SUBS; do
  for flag in --help -h; do
    out="$TMP_DIR/help.out"
    # Run in an empty directory with an empty HOME: nothing may be created, nothing may listen.
    ( cd "$HELP_DIR" && HOME="$HELP_DIR" DESK_TOKEN= exec "$DESK_HELP" $(echo "$c" | tr '_' ' ') "$flag" ) >"$out" 2>&1 &
    pid=$!
    n=0
    while kill -0 "$pid" 2>/dev/null && [ "$n" -lt 50 ]; do sleep 0.1; n=$((n + 1)); done
    if kill -0 "$pid" 2>/dev/null; then
      kill "$pid" 2>/dev/null || true
      echo "desk $c $flag did not exit (it started something)" >&2; exit 1
    fi
    rc=0; wait "$pid" || rc=$?
    [ "$rc" -eq 0 ] || { echo "desk $c $flag exited $rc" >&2; cat "$out" >&2; exit 1; }
    grep -i 'usage' "$out" >/dev/null || { echo "desk $c $flag printed no usage" >&2; cat "$out" >&2; exit 1; }
    if [ -n "$(ls -A "$HELP_DIR")" ]; then
      echo "desk $c $flag created files:" >&2; ls -A "$HELP_DIR" >&2; exit 1
    fi
  done
done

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
# Minimal fake crun: run -d --bundle DIR ID | state ID | kill ID SIG | delete -f ID | exec ID CMD...
echo "crun $*" >> "$FAKE_STATE/calls.log"
case "$1" in
  run) for a in "$@"; do id="$a"; done; echo running > "$FAKE_STATE/crun-$id" ;;
  state) [ -f "$FAKE_STATE/crun-$2" ] || exit 1; printf '{"id":"%s","status":"%s"}\n' "$2" "$(cat "$FAKE_STATE/crun-$2")" ;;
  kill) [ -f "$FAKE_STATE/crun-$2" ] && echo stopped > "$FAKE_STATE/crun-$2" ;;
  delete) for a in "$@"; do id="$a"; done; rm -f "$FAKE_STATE/crun-$id" ;;
  exec) [ "$(cat "$FAKE_STATE/crun-$2" 2>/dev/null)" = running ] || { echo "container $2 does not exist" >&2; exit 1; }; echo "in-crun-container" ;;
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
  port)
    # port CONTAINER PORT: the host address from port-map (one "PORT HOST:HOSTPORT" per line).
    [ -f "$FAKE_STATE/port-map" ] && sed -n "s/^$2 //p" "$FAKE_STATE/port-map" ;;
  exec)
    # exec CONTAINER CMD...: fails like podman for a container that is not running.
    [ "$(cat "$FAKE_STATE/oci-$1" 2>/dev/null)" = true ] || { echo "Error: no such container $1" >&2; exit 125; }
    [ -f "$FAKE_STATE/exec-fail" ] && exit 1 ;;
  network)
    # network inspect --format F NAME | create [--internal] [--label L]... NAME | rm NAME
    # A network is a file: line 1 its internal flag, line 2 its desk.managed label.
    sub="$1"; shift
    for a in "$@"; do net="$a"; done
    case "$sub" in
      inspect)
        [ -f "$FAKE_STATE/net-$net" ] || { echo "Error: network $net: no such network" >&2; exit 125; }
        case "$2" in *Labels*) sed -n 2p "$FAKE_STATE/net-$net" ;; *) sed -n 1p "$FAKE_STATE/net-$net" ;; esac ;;
      create)
        internal=false; managed=""
        for a in "$@"; do
          [ "$a" = --internal ] && internal=true
          [ "$a" = desk.managed=true ] && managed=true
        done
        printf '%s\n%s\n' "$internal" "$managed" > "$FAKE_STATE/net-$net"; echo "$net" ;;
      rm) rm -f "$FAKE_STATE/net-$net"; echo "$net" ;;
    esac ;;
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
  # `desk exec` of a crun instance runs `crun exec <container> <cmd...>`, never the command on the host.
  printf '#!/bin/sh\necho "$*" >> "%s/host-exec.log"\n' "$FAKE_STATE" > "$FAKE_BIN/exec-trap"
  chmod +x "$FAKE_BIN/exec-trap"
  "$DESK" exec rt/boxed --state "$RT_DB" -- exec-trap now | grep -x 'in-crun-container' >/dev/null || { echo "desk exec did not run in the crun container" >&2; exit 1; }
  grep -E '^crun exec [^ ]*boxed[^ ]* exec-trap now$' "$FAKE_STATE/calls.log" >/dev/null || { echo "desk exec did not use crun exec: $(grep '^crun exec' "$FAKE_STATE/calls.log")" >&2; exit 1; }
  [[ ! -e "$FAKE_STATE/host-exec.log" ]] || { echo "desk exec ran on the host: $(cat "$FAKE_STATE/host-exec.log")" >&2; exit 1; }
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

echo "==> 9b. OCI publish bind address, UDP ports, empty argv elements and network = none reach the runtime CLI"
NET_DB="$TMP_DIR/net/state.db"
cat > "$TMP_DIR/net.dcf" <<DCF
name = net-smoke
state = "$NET_DB"
workloads = [
  { name = pub, namespace = net, runtime = oci, image = "localhost/fake:1", ports { http = { port = 18950, bind = "0.0.0.0" }, admin = { port = 18951, bind = "10.0.0.5" }, debug = 18952 }, cmd = [valkey-server, "--save", "", "--port", "6379"] }
  { name = sealed, namespace = net, runtime = oci, image = "localhost/fake:1", network = none, cmd = "valkey-server --save ''" }
  { name = game, namespace = net, runtime = oci, image = "localhost/fake:1", replicas = 2, ports { game = { port = 2456, protocol = "udp", bind = "0.0.0.0" }, query = { port = 2457, protocol = "udp" }, web = { port = 18962, bind = "0.0.0.0" } } }
  { name = udponly, namespace = net, runtime = oci, image = "localhost/fake:1", ports { game = { port = 2458, protocol = "udp", bind = "0.0.0.0" } } }
  { name = boxedudp, namespace = net, runtime = crun, image = "localhost/fake:1", cmd = [/bin/sleep, "60"], ports { game = { port = 2459, protocol = "udp" } } }
]
DCF
# Log each podman argument bracketed, so an empty argument shows as []. Each call
# writes its line in one append, so replicas started in parallel never interleave.
sed 's#^echo "podman \$\*".*#&\
l=; for a in "$@"; do l="$l[$a]"; done; echo "$l" >> "'"$FAKE_STATE"'/argv.log"#' "$FAKE_BIN/podman" > "$FAKE_BIN/podman.new"
mv "$FAKE_BIN/podman.new" "$FAKE_BIN/podman"
chmod +x "$FAKE_BIN/podman"
(
  DESK="$DESK_ABS"
  cd "$TMP_DIR"
  export PATH="$FAKE_BIN:$PATH"
  "$DESK" apply "$TMP_DIR/net.dcf" --state "$NET_DB" >/dev/null
  PUB_RUN="$(grep '^\[run\].*\[desk.workload=pub\]' "$FAKE_STATE/argv.log")"
  SEALED_RUN="$(grep '^\[run\].*\[desk.workload=sealed\]' "$FAKE_STATE/argv.log")"
  echo "$PUB_RUN" | grep -F '[-p][0.0.0.0:18950:18950]' >/dev/null || { echo "bind 0.0.0.0 not published: $PUB_RUN" >&2; exit 1; }
  echo "$PUB_RUN" | grep -F '[-p][127.0.0.1:18951:18951][-p][10.0.0.5:18951:18951]' >/dev/null || { echo "private bind not published with loopback: $PUB_RUN" >&2; exit 1; }
  echo "$PUB_RUN" | grep -F '[-p][127.0.0.1:18952:18952]' >/dev/null || { echo "default bind changed: $PUB_RUN" >&2; exit 1; }
  echo "$PUB_RUN" | grep -F '[valkey-server][--save][][--port][6379]' >/dev/null || { echo "empty argv element dropped: $PUB_RUN" >&2; exit 1; }
  echo "$SEALED_RUN" | grep -F '[--network][none]' >/dev/null || { echo "network = none not passed: $SEALED_RUN" >&2; exit 1; }
  if echo "$SEALED_RUN" | grep -F '[--network-alias]' >/dev/null; then echo "network = none got aliases: $SEALED_RUN" >&2; exit 1; fi
  echo "$SEALED_RUN" | grep -F '[valkey-server][--save][]' >/dev/null || { echo "quoted empty word dropped: $SEALED_RUN" >&2; exit 1; }
  # UDP ports publish with /udp; the TCP port next to them keeps the plain form.
  GAME_RUN0="$(grep '^\[run\].*\[desk.workload=game\]' "$FAKE_STATE/argv.log" | grep -F -- '-game-0-')"
  GAME_RUN1="$(grep '^\[run\].*\[desk.workload=game\]' "$FAKE_STATE/argv.log" | grep -F -- '-game-1-')"
  echo "$GAME_RUN0" | grep -F '[-p][0.0.0.0:2456:2456/udp]' >/dev/null || { echo "udp bind 0.0.0.0 not published: $GAME_RUN0" >&2; exit 1; }
  echo "$GAME_RUN0" | grep -F '[-p][127.0.0.1:2457:2457/udp]' >/dev/null || { echo "default-bind udp not published: $GAME_RUN0" >&2; exit 1; }
  echo "$GAME_RUN0" | grep -F '[-p][0.0.0.0:18962:18962]' >/dev/null || { echo "tcp port next to udp changed: $GAME_RUN0" >&2; exit 1; }
  echo "$GAME_RUN1" | grep -F '[-p][0.0.0.0::2456/udp]' >/dev/null || { echo "extra replica udp port not ephemeral: $GAME_RUN1" >&2; exit 1; }
  # The extra replica's host port is looked up for the TCP port, never the UDP one listed first.
  grep '^\[port\].*\[18962\]$' "$FAKE_STATE/argv.log" >/dev/null || { echo "host port not queried for the tcp port" >&2; grep '^\[port\]' "$FAKE_STATE/argv.log" >&2; exit 1; }
  if grep '^\[port\].*\[245[678]\]$' "$FAKE_STATE/argv.log" >/dev/null; then echo "host port queried for a udp port" >&2; exit 1; fi
  # The instance port (what probes, ingress, DNS and port-forward dial) is the TCP port, or none.
  "$DESK" get instances --state "$NET_DB" | grep 'net/game .*port=18962$' >/dev/null || { echo "game instance port is not the tcp port" >&2; "$DESK" get instances --state "$NET_DB" >&2; exit 1; }
  "$DESK" get instances --state "$NET_DB" | grep 'net/udponly .*port=0$' >/dev/null || { echo "udp-only instance got a port" >&2; "$DESK" get instances --state "$NET_DB" >&2; exit 1; }
  "$DESK" get instances --state "$NET_DB" | grep 'net/boxedudp .*port=0$' >/dev/null || { echo "udp-only crun instance got a port" >&2; "$DESK" get instances --state "$NET_DB" >&2; exit 1; }
  if "$DESK" pf net/udponly 19999 --state "$NET_DB" >"$TMP_DIR/pf.out" 2>&1; then echo "port-forward to a udp-only workload succeeded" >&2; exit 1; fi
  grep 'no exposed TCP port' "$TMP_DIR/pf.out" >/dev/null || { echo "port-forward message: $(cat "$TMP_DIR/pf.out")" >&2; exit 1; }
  "$DESK" down --state "$NET_DB" >/dev/null
)

echo "==> 9c. internal cluster networks: created before their workloads, joined by name, removed on down"
INET_DB="$TMP_DIR/inet/state.db"
cat > "$TMP_DIR/inet.dcf" <<DCF
name = inet-smoke
namespace = inet
state = "$INET_DB"
network {
  networks {
    "cache-net" { internal = true }
    "hand-net" { internal = true }
    "spare-net" { internal = true }
  }
}
workloads = [
  { name = core, runtime = oci, image = "localhost/fake:1", port = 18970, networks = [default, cache-net] }
  { name = valkey, runtime = oci, image = "localhost/fake:1", networks = [cache-net], allow_from = [core] }
  { name = handy, runtime = oci, image = "localhost/fake:1", network = hand-net }
]
DCF
(
  DESK="$DESK_ABS"
  cd "$TMP_DIR"
  export PATH="$FAKE_BIN:$PATH"
  # hand-net was made by hand (no desk.managed label): desk adopts it and never removes it.
  printf 'true\n\n' > "$FAKE_STATE/net-hand-net"
  echo "---inet---" >> "$FAKE_STATE/argv.log"
  "$DESK" apply "$TMP_DIR/inet.dcf" --state "$INET_DB" >/dev/null
  INET_LOG="$(sed -n '/^---inet---$/,$p' "$FAKE_STATE/argv.log")"
  echo "$INET_LOG" | grep -Fx '[network][create][--internal][--label][desk.managed=true][cache-net]' >/dev/null || { echo "internal network not created: $INET_LOG" >&2; exit 1; }
  [[ "$(echo "$INET_LOG" | grep -c '^\[network\]\[create\]')" -eq 1 ]] || { echo "unexpected network creates: $INET_LOG" >&2; exit 1; }
  # The network exists before the first workload that joins it starts.
  CREATE_AT="$(echo "$INET_LOG" | grep -n '^\[network\]\[create\]' | cut -d: -f1)"
  FIRST_RUN_AT="$(echo "$INET_LOG" | grep -n '^\[run\]' | head -n 1 | cut -d: -f1)"
  [[ "$CREATE_AT" -lt "$FIRST_RUN_AT" ]] || { echo "network created after a workload started: $INET_LOG" >&2; exit 1; }
  CORE_RUN="$(echo "$INET_LOG" | grep '^\[run\].*\[desk.workload=core\]')"
  VALKEY_RUN="$(echo "$INET_LOG" | grep '^\[run\].*\[desk.workload=valkey\]')"
  HANDY_RUN="$(echo "$INET_LOG" | grep '^\[run\].*\[desk.workload=handy\]')"
  echo "$CORE_RUN" | grep -F '[--network][podman][--network][cache-net][--network-alias][core][--network-alias][core.inet]' >/dev/null || { echo "core not on both networks: $CORE_RUN" >&2; exit 1; }
  echo "$CORE_RUN" | grep -F '[-p][127.0.0.1:18970:18970]' >/dev/null || { echo "core port not published: $CORE_RUN" >&2; exit 1; }
  echo "$VALKEY_RUN" | grep -F '[--network][cache-net][--network-alias][valkey][--network-alias][valkey.inet]' >/dev/null || { echo "valkey not on cache-net by name: $VALKEY_RUN" >&2; exit 1; }
  if echo "$VALKEY_RUN" | grep -F '[--network][podman]' >/dev/null; then echo "valkey joined the default network: $VALKEY_RUN" >&2; exit 1; fi
  echo "$HANDY_RUN" | grep -F '[--network][hand-net]' >/dev/null || { echo "network = hand-net not passed: $HANDY_RUN" >&2; exit 1; }
  # Re-applying finds the network and creates nothing.
  echo "---inet2---" >> "$FAKE_STATE/argv.log"
  "$DESK" apply "$TMP_DIR/inet.dcf" --state "$INET_DB" >/dev/null
  if sed -n '/^---inet2---$/,$p' "$FAKE_STATE/argv.log" | grep '^\[network\]\[create\]' >/dev/null; then echo "re-apply created a network again" >&2; exit 1; fi
  # down removes the network desk made, keeps the hand-made one, and never touches an unused one.
  echo "---inet-down---" >> "$FAKE_STATE/argv.log"
  "$DESK" down --state "$INET_DB" | grep 'removed 1 network(s)' >/dev/null || { echo "down did not report the removed network" >&2; exit 1; }
  DOWN_LOG="$(sed -n '/^---inet-down---$/,$p' "$FAKE_STATE/argv.log")"
  echo "$DOWN_LOG" | grep -Fx '[network][rm][cache-net]' >/dev/null || { echo "cache-net not removed on down: $DOWN_LOG" >&2; exit 1; }
  if echo "$DOWN_LOG" | grep -F '[network][rm][hand-net]' >/dev/null; then echo "hand-made network removed: $DOWN_LOG" >&2; exit 1; fi
  # The network goes only after its workloads are stopped.
  RM_AT="$(echo "$DOWN_LOG" | grep -n '^\[network\]\[rm\]' | cut -d: -f1)"
  LAST_STOP_AT="$(echo "$DOWN_LOG" | grep -n '^\[stop\]\|^\[rm\]' | tail -n 1 | cut -d: -f1)"
  [[ "$RM_AT" -gt "$LAST_STOP_AT" ]] || { echo "network removed before its workloads stopped: $DOWN_LOG" >&2; exit 1; }
  [[ ! -f "$FAKE_STATE/net-cache-net" && -f "$FAKE_STATE/net-hand-net" ]] || { echo "network files after down: $(ls "$FAKE_STATE")" >&2; exit 1; }
  # A network that already exists WITHOUT --internal is never adopted as internal.
  printf 'false\n\n' > "$FAKE_STATE/net-cache-net"
  if "$DESK" apply "$TMP_DIR/inet.dcf" --state "$INET_DB" >"$TMP_DIR/inet.out" 2>&1; then echo "apply adopted a non-internal network" >&2; exit 1; fi
  grep "network 'cache-net' already exists with internal = false" "$TMP_DIR/inet.out" >/dev/null || { echo "mismatch message: $(cat "$TMP_DIR/inet.out")" >&2; exit 1; }
  if sed -n '/^---inet-down---$/,$p' "$FAKE_STATE/argv.log" | grep '^\[run\]' >/dev/null; then echo "workloads started on a non-internal network" >&2; exit 1; fi
  rm -f "$FAKE_STATE/net-cache-net" "$FAKE_STATE/net-hand-net"
  "$DESK" down --state "$INET_DB" >/dev/null
)
# Load-time checks: unknown network names and ports on internal-only workloads.
cat > "$TMP_DIR/inet_bad.dcf" <<'DCF'
name = inet-bad
network { networks { "cache-net" { internal = true } } }
workloads = [ { name = valkey, image = "localhost/fake:1", networks = [cahce-net] } ]
DCF
if "$DESK" validate "$TMP_DIR/inet_bad.dcf" >"$TMP_DIR/inet_bad.out" 2>&1; then echo "unknown network accepted" >&2; exit 1; fi
grep "unknown network 'cahce-net'" "$TMP_DIR/inet_bad.out" >/dev/null || { echo "unknown network message: $(cat "$TMP_DIR/inet_bad.out")" >&2; exit 1; }
sed -i.bak 's/networks = \[cahce-net\]/port = 6379, networks = [cache-net]/' "$TMP_DIR/inet_bad.dcf"
rm -f "$TMP_DIR/inet_bad.dcf.bak"
if "$DESK" validate "$TMP_DIR/inet_bad.dcf" >"$TMP_DIR/inet_bad.out" 2>&1; then echo "ports on an internal-only workload accepted" >&2; exit 1; fi
grep 'joins only internal networks' "$TMP_DIR/inet_bad.out" >/dev/null || { echo "internal ports message: $(cat "$TMP_DIR/inet_bad.out")" >&2; exit 1; }

echo "==> 9d. exec health probes of OCI workloads run inside the container (podman exec), on apply and on agent refresh"
# A valkey-cli on the host PATH that records every run: the probe must never reach it.
TRAP_BIN="$TMP_DIR/trapbin"
mkdir -p "$TRAP_BIN"
printf '#!/bin/sh\necho "$*" >> "%s/host-probe.log"\nexit 1\n' "$FAKE_STATE" > "$TRAP_BIN/valkey-cli"
chmod +x "$TRAP_BIN/valkey-cli"
PROBE_DB="$TMP_DIR/probe/state.db"
cat > "$TMP_DIR/probe.dcf" <<DCF
name = probe-smoke
state = "$PROBE_DB"
workloads = [
  { name = valkey, namespace = cache, runtime = oci, image = "localhost/fake:1", health = "exec:valkey-cli ping" }
]
DCF
probe_cid() { { sed -n "/^$1\$/,\$p" "$FAKE_STATE/argv.log" | grep '^\[run\].*\[desk.workload=valkey\]' | tail -n 1 | sed -n 's/.*\[--name\]\[\([^]]*\)\].*/\1/p'; } || true; }
(
  DESK="$DESK_ABS"
  cd "$TMP_DIR"
  export PATH="$FAKE_BIN:$TRAP_BIN:$PATH"
  echo "---probe---" >> "$FAKE_STATE/argv.log"
  "$DESK" apply "$TMP_DIR/probe.dcf" --state "$PROBE_DB" >/dev/null
  CID="$(probe_cid ---probe---)"
  [[ -n "$CID" ]] || { echo "valkey container not started: $(sed -n '/^---probe---$/,$p' "$FAKE_STATE/argv.log")" >&2; exit 1; }
  sed -n '/^---probe---$/,$p' "$FAKE_STATE/argv.log" | grep -Fx "[exec][$CID][valkey-cli][ping]" >/dev/null || { echo "apply did not probe through podman exec: $(sed -n '/^---probe---$/,$p' "$FAKE_STATE/argv.log")" >&2; exit 1; }
  "$DESK" status --state "$PROBE_DB" | grep 'cache/valkey.*healthy=yes' >/dev/null || { echo "valkey not healthy after apply" >&2; "$DESK" status --state "$PROBE_DB" >&2; exit 1; }
  [[ ! -e "$FAKE_STATE/host-probe.log" ]] || { echo "exec probe ran on the host during apply: $(cat "$FAKE_STATE/host-probe.log")" >&2; exit 1; }
  "$DESK" down --state "$PROBE_DB" >/dev/null
)
# A worker agent re-probes running replicas on every refresh pass; those probes must use podman exec too.
PROBE_PORT=17491
# Worker-side commands inspect containers, so they need the fake podman too.
pdesk() { PATH="$FAKE_BIN:$TRAP_BIN:$PATH" "$DESK_ABS" "$@"; }
PROBE_URL="http://127.0.0.1:$PROBE_PORT"
PROBE_TOKEN="desk_smoke_token_probe"
PROBE_W_DB="$TMP_DIR/probe/worker.db"
sed -i.bak '/^state = /d' "$TMP_DIR/probe.dcf"
rm -f "$TMP_DIR/probe.dcf.bak"
echo "---probe-agent---" >> "$FAKE_STATE/argv.log"
(cd "$TMP_DIR" && exec "$DESK_ABS" server --port "$PROBE_PORT" --token "$PROBE_TOKEN" --state "$TMP_DIR/probe/server.db") >"$TMP_DIR/probe-server.log" 2>&1 &
PROBE_SRV_PID=$!
for _ in $(seq 1 40); do curl -sf "$PROBE_URL/api/v1/health" >/dev/null 2>&1 && break; sleep 0.1; done
(cd "$TMP_DIR" && PATH="$FAKE_BIN:$TRAP_BIN:$PATH" exec "$DESK_ABS" agent --server "$PROBE_URL" --token "$PROBE_TOKEN" --name probe-worker \
  --address 127.0.0.1 --interval 250 --state "$PROBE_W_DB") >"$TMP_DIR/probe-agent.log" 2>&1 &
PROBE_AGENT_PID=$!
for _ in $(seq 1 40); do "$DESK" nodes --server "$PROBE_URL" --token "$PROBE_TOKEN" | grep 'probe-worker.*status=ready' >/dev/null && break; sleep 0.1; done
"$DESK" apply "$TMP_DIR/probe.dcf" --server "$PROBE_URL" --token "$PROBE_TOKEN" >/dev/null
CID=""
EXECS=0
for _ in $(seq 1 80); do
  CID="$(probe_cid ---probe-agent---)"
  if [[ -n "$CID" ]]; then
    EXECS="$(sed -n '/^---probe-agent---$/,$p' "$FAKE_STATE/argv.log" | grep -cFx "[exec][$CID][valkey-cli][ping]" || true)"
    # One probe when the replica starts, then at least two refresh passes.
    [[ "$EXECS" -ge 3 ]] && break
  fi
  sleep 0.15
done
[[ "$EXECS" -ge 3 ]] || { echo "agent refresh did not probe through podman exec ($EXECS execs): $(sed -n '/^---probe-agent---$/,$p' "$FAKE_STATE/argv.log")" >&2; cat "$TMP_DIR/probe-agent.log" >&2; exit 1; }
[[ ! -e "$FAKE_STATE/host-probe.log" ]] || { echo "exec probe ran on the host during agent refresh: $(cat "$FAKE_STATE/host-probe.log")" >&2; exit 1; }
for _ in $(seq 1 40); do pdesk status --state "$PROBE_W_DB" | grep 'cache/valkey.*running.*healthy=yes' >/dev/null && break; sleep 0.1; done
pdesk status --state "$PROBE_W_DB" | grep 'cache/valkey.*running.*healthy=yes' >/dev/null || { echo "agent marked valkey unhealthy" >&2; pdesk status --state "$PROBE_W_DB" >&2; exit 1; }
# The in-container exit status decides health: a failing `podman exec` turns the replica unhealthy.
touch "$FAKE_STATE/exec-fail"
for _ in $(seq 1 40); do pdesk status --state "$PROBE_W_DB" | grep 'cache/valkey.*running.*healthy=no' >/dev/null && break; sleep 0.1; done
pdesk status --state "$PROBE_W_DB" | grep 'cache/valkey.*running.*healthy=no' >/dev/null || { echo "failing in-container probe left valkey healthy" >&2; pdesk status --state "$PROBE_W_DB" >&2; exit 1; }
rm -f "$FAKE_STATE/exec-fail"
[[ ! -e "$FAKE_STATE/host-probe.log" ]] || { echo "exec probe ran on the host during agent refresh: $(cat "$FAKE_STATE/host-probe.log")" >&2; exit 1; }
"$DESK" down --server "$PROBE_URL" --token "$PROBE_TOKEN" >/dev/null
for _ in $(seq 1 40); do pdesk status --state "$PROBE_W_DB" | grep 'No managed instances.' >/dev/null && break; sleep 0.15; done
for p in "$PROBE_AGENT_PID" "$PROBE_SRV_PID"; do kill "$p" 2>/dev/null || true; wait "$p" 2>/dev/null || true; done
PROBE_AGENT_PID=""
PROBE_SRV_PID=""
pdesk down --state "$PROBE_W_DB" >/dev/null 2>&1 || true

echo "==> 9e. tcp/http probes: the agent refresh pass uses the start path's target (published host port, or in the container)"
# web publishes 18991; its extra replica gets an ephemeral host port, which the fake `podman port`
# reports as 18992. A listener on each logs every connection, so the probes' targets are visible.
# valkey sits only on an internal network and publishes nothing: its tcp probe must run inside the
# container (`podman exec <container> sh -c ...`), at start and on every refresh pass alike.
TGT_LOG="$FAKE_STATE/tgt-conns.log"
cat > "$TMP_DIR/tgt_listen.py" <<'PY'
import socket, sys, threading
log = sys.argv[1]
def serve(port):
    s = socket.socket(); s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    s.bind(("127.0.0.1", port)); s.listen(16)
    while True:
        c, _ = s.accept()
        with open(log, "a") as f: f.write("%d\n" % port)
        c.close()
for p in sys.argv[2:]: threading.Thread(target=serve, args=(int(p),), daemon=True).start()
threading.Event().wait()
PY
python3 "$TMP_DIR/tgt_listen.py" "$TGT_LOG" 18991 18992 &
TGT_LISTEN_PID=$!
echo "18991 127.0.0.1:18992" > "$FAKE_STATE/port-map"
cat > "$TMP_DIR/tgt.dcf" <<DCF
name = tgt-smoke
network { networks { "cache-net" { internal = true } } }
workloads = [
  { name = web, namespace = tgt, runtime = oci, image = "localhost/fake:1", replicas = 2, port = 18991, health = "tcp:18991" }
  { name = valkey, namespace = tgt, runtime = oci, image = "localhost/fake:1", networks = [cache-net], health = "tcp:6379" }
]
DCF
TGT_PORT=17492
TGT_URL="http://127.0.0.1:$TGT_PORT"
TGT_W_DB="$TMP_DIR/tgt/worker.db"
mkdir -p "$TMP_DIR/tgt"
echo "---tgt-agent---" >> "$FAKE_STATE/argv.log"
(cd "$TMP_DIR" && exec "$DESK_ABS" server --port "$TGT_PORT" --token "$PROBE_TOKEN" --state "$TMP_DIR/tgt/server.db") >"$TMP_DIR/tgt-server.log" 2>&1 &
PROBE_SRV_PID=$!
for _ in $(seq 1 40); do curl -sf "$TGT_URL/api/v1/health" >/dev/null 2>&1 && break; sleep 0.1; done
(cd "$TMP_DIR" && PATH="$FAKE_BIN:$TRAP_BIN:$PATH" exec "$DESK_ABS" agent --server "$TGT_URL" --token "$PROBE_TOKEN" --name tgt-worker \
  --address 127.0.0.1 --interval 250 --state "$TGT_W_DB") >"$TMP_DIR/tgt-agent.log" 2>&1 &
PROBE_AGENT_PID=$!
for _ in $(seq 1 40); do "$DESK" nodes --server "$TGT_URL" --token "$PROBE_TOKEN" | grep 'tgt-worker.*status=ready' >/dev/null && break; sleep 0.1; done
"$DESK" apply "$TMP_DIR/tgt.dcf" --server "$TGT_URL" --token "$PROBE_TOKEN" >/dev/null
tgt_cid() { { sed -n '/^---tgt-agent---$/,$p' "$FAKE_STATE/argv.log" | grep "^\[run\].*\[desk.workload=$1\]" | tail -n 1 | sed -n 's/.*\[--name\]\[\([^]]*\)\].*/\1/p'; } || true; }
tgt_in_container_probes() { sed -n '/^---tgt-agent---$/,$p' "$FAKE_STATE/argv.log" | grep -F "[exec][$1][sh][-c][" | grep -cF '][desk-probe][6379][2]' || true; }
EPH=0
VK_EXECS=0
for _ in $(seq 1 80); do
  EPH="$(grep -cx 18992 "$TGT_LOG" 2>/dev/null || true)"
  VK_CID="$(tgt_cid valkey)"
  [[ -n "$VK_CID" ]] && VK_EXECS="$(tgt_in_container_probes "$VK_CID")"
  # One probe when each replica starts, then at least two refresh passes.
  [[ "$EPH" -ge 3 && "$VK_EXECS" -ge 3 ]] && break
  sleep 0.15
done
[[ "$EPH" -ge 3 ]] || { echo "refresh did not probe web's extra replica at its host port 18992 ($EPH connections): $(sort "$TGT_LOG" 2>/dev/null | uniq -c)" >&2; cat "$TMP_DIR/tgt-agent.log" >&2; exit 1; }
[[ "$VK_EXECS" -ge 3 ]] || { echo "valkey's unpublished tcp probe did not run in the container on start and refresh ($VK_EXECS): $(sed -n '/^---tgt-agent---$/,$p' "$FAKE_STATE/argv.log" | grep '^\[exec\]')" >&2; cat "$TMP_DIR/tgt-agent.log" >&2; exit 1; }
# The extra replica records its host port, and every replica stays healthy across refresh passes.
pdesk get instances --state "$TGT_W_DB" | grep 'tgt/web .*port=18992$' >/dev/null || { echo "web replica 1 host port not recorded" >&2; pdesk get instances --state "$TGT_W_DB" >&2; exit 1; }
sleep 1
[[ "$(pdesk status --state "$TGT_W_DB" | grep -c 'tgt/.*running.*healthy=yes')" -eq 3 ]] || { echo "a replica turned unhealthy on refresh" >&2; pdesk status --state "$TGT_W_DB" >&2; exit 1; }
# The in-container check decides valkey's health, as for exec probes.
touch "$FAKE_STATE/exec-fail"
for _ in $(seq 1 40); do pdesk status --state "$TGT_W_DB" | grep 'tgt/valkey.*running.*healthy=no' >/dev/null && break; sleep 0.1; done
pdesk status --state "$TGT_W_DB" | grep 'tgt/valkey.*running.*healthy=no' >/dev/null || { echo "failing in-container tcp probe left valkey healthy" >&2; pdesk status --state "$TGT_W_DB" >&2; exit 1; }
rm -f "$FAKE_STATE/exec-fail"
"$DESK" down --server "$TGT_URL" --token "$PROBE_TOKEN" >/dev/null
for _ in $(seq 1 40); do pdesk status --state "$TGT_W_DB" | grep 'No managed instances.' >/dev/null && break; sleep 0.15; done
for p in "$PROBE_AGENT_PID" "$PROBE_SRV_PID" "$TGT_LISTEN_PID"; do kill "$p" 2>/dev/null || true; wait "$p" 2>/dev/null || true; done
PROBE_AGENT_PID=""
PROBE_SRV_PID=""
TGT_LISTEN_PID=""
rm -f "$FAKE_STATE/port-map"
pdesk down --state "$TGT_W_DB" >/dev/null 2>&1 || true

echo "==> 9f. config files: rendered, written read-only per revision, mounted into the container, rolled out on change"
CFG_DB="$TMP_DIR/cfg/state.db"
CFG_SECRET="$(printf 'line one\nk3y-%s' "$$")"
CFG_SECRET="$CFG_SECRET" "$DESK" secret set cfg_key --value-env CFG_SECRET --ns cfg --state "$CFG_DB" >/dev/null
write_cfg_manifest() {
  cat > "$TMP_DIR/cfg.dcf" <<DCF
name = cfg-smoke
state = "$CFG_DB"
workloads = [
  { name = web, namespace = cfg, runtime = oci, image = "localhost/fake:1", files {
    "/etc/searxng/settings.yml" { yaml { use_default_settings = true, server { limiter = true, port = 8080, secret_key = "$1" }, search { formats = [html] } } }
    "/etc/searxng/limiter.toml" { toml { botdetection { trusted_proxies = ["127.0.0.0/8", "::1"], ip_limit { link_token = false } } } }
    "/etc/app/raw.conf" { content = "raw: \"as is\"\nno = rendering", mode = "0640", owner = "$(id -u):$(id -g)" }
    "/etc/app/app.json" { json { name = app, ports = [8080] } }
    "/run/secrets/key" { secret = cfg_key }
  } }
  { name = boxed, namespace = cfg, runtime = crun, image = "localhost/fake:1", cmd = [/bin/sleep, "60"], files {
    "/etc/boxed.yml" { yaml { a = "1" } }
  } }
]
DCF
}
write_cfg_manifest v1
echo "---cfg---" >> "$FAKE_STATE/argv.log"
(
  DESK="$DESK_ABS"
  cd "$TMP_DIR"
  export PATH="$FAKE_BIN:$PATH"
  "$DESK" apply "$TMP_DIR/cfg.dcf" --state "$CFG_DB" >"$TMP_DIR/cfg-apply.log" 2>&1 || { cat "$TMP_DIR/cfg-apply.log" >&2; exit 1; }
  RUN1="$(sed -n '/^---cfg---$/,$p' "$FAKE_STATE/argv.log" | grep '^\[run\].*\[desk.workload=web\]')"
  [[ "$(echo "$RUN1" | wc -l)" -eq 1 ]] || { echo "expected one web run: $RUN1" >&2; exit 1; }
  REV1="$(ls "$TMP_DIR/cfg/files/cfg/web")"
  [[ "$(echo "$REV1" | wc -l)" -eq 1 ]] || { echo "expected one revision directory: $REV1" >&2; exit 1; }
  ROOT1="$TMP_DIR/cfg/files/cfg/web/$REV1/root"
  for f in /etc/searxng/settings.yml /etc/searxng/limiter.toml /etc/app/raw.conf /etc/app/app.json /run/secrets/key; do
    echo "$RUN1" | grep -F "[-v][$ROOT1$f:$f:ro]" >/dev/null || { echo "$f not mounted read-only: $RUN1" >&2; exit 1; }
  done
  printf 'use_default_settings: true\nserver:\n  limiter: true\n  port: 8080\n  secret_key: v1\nsearch:\n  formats:\n    - html\n' > "$TMP_DIR/want.yml"
  cmp "$TMP_DIR/want.yml" "$ROOT1/etc/searxng/settings.yml" || { echo "settings.yml differs:" >&2; cat "$ROOT1/etc/searxng/settings.yml" >&2; exit 1; }
  printf '[botdetection]\ntrusted_proxies = ["127.0.0.0/8", "::1"]\n\n[botdetection.ip_limit]\nlink_token = false\n' > "$TMP_DIR/want.toml"
  cmp "$TMP_DIR/want.toml" "$ROOT1/etc/searxng/limiter.toml" || { echo "limiter.toml differs:" >&2; cat "$ROOT1/etc/searxng/limiter.toml" >&2; exit 1; }
  printf 'raw: "as is"\nno = rendering' > "$TMP_DIR/want.raw"
  cmp "$TMP_DIR/want.raw" "$ROOT1/etc/app/raw.conf" || { echo "raw.conf differs" >&2; exit 1; }
  printf '{\n  "name": "app",\n  "ports": [\n    8080\n  ]\n}\n' > "$TMP_DIR/want.json"
  cmp "$TMP_DIR/want.json" "$ROOT1/etc/app/app.json" || { echo "app.json differs" >&2; exit 1; }
  printf '%s' "$CFG_SECRET" > "$TMP_DIR/want.key"
  cmp "$TMP_DIR/want.key" "$ROOT1/run/secrets/key" || { echo "secret file differs" >&2; exit 1; }
  # Modes: 0644 by default, as declared, 0600 for a secret; owner as declared; the files root is private.
  [[ "$(ls -l "$ROOT1/etc/searxng/settings.yml" | cut -c1-10)" == "-rw-r--r--" ]] || { ls -l "$ROOT1/etc/searxng/settings.yml" >&2; exit 1; }
  [[ "$(ls -l "$ROOT1/etc/app/raw.conf" | cut -c1-10)" == "-rw-r-----" ]] || { ls -l "$ROOT1/etc/app/raw.conf" >&2; exit 1; }
  [[ "$(ls -l "$ROOT1/run/secrets/key" | cut -c1-10)" == "-rw-------" ]] || { ls -l "$ROOT1/run/secrets/key" >&2; exit 1; }
  [[ "$(ls -ln "$ROOT1/etc/app/raw.conf" | awk '{print $3":"$4}')" == "$(id -u):$(id -g)" ]] || { ls -ln "$ROOT1/etc/app/raw.conf" >&2; exit 1; }
  [[ "$(ls -ld "$TMP_DIR/cfg/files" | cut -c1-10)" == "drwx------" ]] || { ls -ld "$TMP_DIR/cfg/files" >&2; exit 1; }
  # The secret's value never shows in desk's output, status, events or the runtime's arguments.
  KEY_PART="k3y-$$"
  for out in "$TMP_DIR/cfg-apply.log" "$FAKE_STATE/argv.log"; do
    if grep -F "$KEY_PART" "$out" >/dev/null; then echo "secret value leaked into $out" >&2; exit 1; fi
  done
  for sub in "status" "get instances" "get events" "get workloads" "describe web"; do
    if "$DESK" $sub --state "$CFG_DB" 2>&1 | grep -F "$KEY_PART" >/dev/null; then echo "secret value shown by desk $sub" >&2; exit 1; fi
  done
  # crun: the bundle's config.json bind-mounts the file read-only.
  BUNDLE="$(ls -d "$TMP_DIR"/.desk/bundles/desk-cfg-boxed-* | head -n 1)"
  BOXED_SRC="$(ls -d "$TMP_DIR"/cfg/files/cfg/boxed/*/root/etc/boxed.yml)"
  grep -F "{\"destination\":\"/etc/boxed.yml\",\"type\":\"bind\",\"source\":\"$BOXED_SRC\",\"options\":[\"rbind\",\"ro\"]}" "$BUNDLE/config.json" >/dev/null || { echo "crun bundle lacks the file mount: $(cat "$BUNDLE/config.json")" >&2; exit 1; }
  # The same manifest again: nothing to roll out.
  echo "---cfg-same---" >> "$FAKE_STATE/argv.log"
  "$DESK" apply "$TMP_DIR/cfg.dcf" --state "$CFG_DB" >/dev/null
  if sed -n '/^---cfg-same---$/,$p' "$FAKE_STATE/argv.log" | grep '^\[run\]' >/dev/null; then echo "unchanged files restarted a replica" >&2; exit 1; fi
  # A change to one file's content is a new revision: a new replica mounts the new file, the old one
  # is removed, and the old revision's directory with it.
  OLD_CID="$(echo "$RUN1" | sed -n 's/.*\[--name\]\[\([^]]*\)\].*/\1/p')"
  write_cfg_manifest v2
  echo "---cfg-v2---" >> "$FAKE_STATE/argv.log"
  "$DESK" apply "$TMP_DIR/cfg.dcf" --state "$CFG_DB" >/dev/null
  RUN2="$(sed -n '/^---cfg-v2---$/,$p' "$FAKE_STATE/argv.log" | grep '^\[run\].*\[desk.workload=web\]')"
  [[ -n "$RUN2" ]] || { echo "a file content change did not roll out web" >&2; exit 1; }
  if sed -n '/^---cfg-v2---$/,$p' "$FAKE_STATE/argv.log" | grep '^\[run\].*\[desk.workload=boxed\]' >/dev/null; then echo "boxed restarted though its files did not change" >&2; exit 1; fi
  sed -n '/^---cfg-v2---$/,$p' "$FAKE_STATE/argv.log" | grep -Fx "[rm][-f][$OLD_CID]" >/dev/null || { echo "old replica $OLD_CID not removed: $(sed -n '/^---cfg-v2---$/,$p' "$FAKE_STATE/argv.log")" >&2; exit 1; }
  REV2="$(ls "$TMP_DIR/cfg/files/cfg/web")"
  [[ "$(echo "$REV2" | wc -l)" -eq 1 && "$REV2" != "$REV1" ]] || { echo "revision directories after rollout: $REV2 (was $REV1)" >&2; exit 1; }
  echo "$RUN2" | grep -F "[-v][$TMP_DIR/cfg/files/cfg/web/$REV2/root/etc/searxng/settings.yml:/etc/searxng/settings.yml:ro]" >/dev/null || { echo "new replica does not mount the new revision: $RUN2" >&2; exit 1; }
  grep -x '  secret_key: v2' "$TMP_DIR/cfg/files/cfg/web/$REV2/root/etc/searxng/settings.yml" >/dev/null || { echo "new content not written" >&2; exit 1; }
  # Process workloads have no container to mount files into: refused before anything starts.
  printf 'name = cfg-proc\nworkloads = [ { name = p, runtime = process, cmd = [/bin/true], files { "/etc/x" { content = x } } } ]\n' > "$TMP_DIR/cfg-proc.dcf"
  if "$DESK" validate "$TMP_DIR/cfg-proc.dcf" >"$TMP_DIR/cfg-proc.out" 2>&1; then echo "files on a process workload validated" >&2; exit 1; fi
  grep -F "runtime = process has none" "$TMP_DIR/cfg-proc.out" >/dev/null || { echo "process refusal message: $(cat "$TMP_DIR/cfg-proc.out")" >&2; exit 1; }
  "$DESK" down --state "$CFG_DB" >/dev/null
  [[ ! -e "$TMP_DIR/cfg/files/cfg/web" ]] || { echo "desk down left the config files behind" >&2; ls -R "$TMP_DIR/cfg/files" >&2; exit 1; }
)

# On a worker agent: the server resolves the secret file's value for this node only, the agent writes
# the files under its own state directory and mounts them; the value stays out of both logs.
CFG_PORT=17493
CFG_URL="http://127.0.0.1:$CFG_PORT"
CFG_W_DB="$TMP_DIR/cfgmn/worker.db"
mkdir -p "$TMP_DIR/cfgmn"
(cd "$TMP_DIR" && exec "$DESK_ABS" server --port "$CFG_PORT" --token "$PROBE_TOKEN" --state "$TMP_DIR/cfgmn/server.db") >"$TMP_DIR/cfg-server.log" 2>&1 &
PROBE_SRV_PID=$!
for _ in $(seq 1 40); do curl -sf "$CFG_URL/api/v1/health" >/dev/null 2>&1 && break; sleep 0.1; done
(cd "$TMP_DIR" && PATH="$FAKE_BIN:$PATH" exec "$DESK_ABS" agent --server "$CFG_URL" --token "$PROBE_TOKEN" --name cfg-worker \
  --address 127.0.0.1 --interval 250 --state "$CFG_W_DB") >"$TMP_DIR/cfg-agent.log" 2>&1 &
PROBE_AGENT_PID=$!
for _ in $(seq 1 40); do "$DESK" nodes --server "$CFG_URL" --token "$PROBE_TOKEN" | grep 'cfg-worker.*status=ready' >/dev/null && break; sleep 0.1; done
CFG_SECRET="$CFG_SECRET" "$DESK" secret set cfg_key --value-env CFG_SECRET --ns cfg --server "$CFG_URL" --token "$PROBE_TOKEN" >/dev/null
cat > "$TMP_DIR/cfgmn.dcf" <<DCF
name = cfgmn-smoke
workloads = [
  { name = web, namespace = cfg, runtime = oci, image = "localhost/fake:1", files {
    "/etc/app/app.yml" { yaml { greeting = "hello", port = 8080 } }
    "/run/secrets/key" { secret = cfg_key }
  } }
]
DCF
echo "---cfgmn---" >> "$FAKE_STATE/argv.log"
"$DESK" apply "$TMP_DIR/cfgmn.dcf" --server "$CFG_URL" --token "$PROBE_TOKEN" >/dev/null
MN_RUN=""
for _ in $(seq 1 80); do
  MN_RUN="$(sed -n '/^---cfgmn---$/,$p' "$FAKE_STATE/argv.log" | grep '^\[run\].*\[desk.workload=web\]' || true)"
  [[ -n "$MN_RUN" ]] && break
  sleep 0.1
done
[[ -n "$MN_RUN" ]] || { echo "agent did not start the workload with files" >&2; cat "$TMP_DIR/cfg-agent.log" >&2; exit 1; }
MN_KEY="$(ls -d "$TMP_DIR"/cfgmn/files/cfg/web/*/root/run/secrets/key | head -n 1)"
[[ -n "$MN_KEY" ]] || { echo "agent wrote no secret file" >&2; exit 1; }
printf '%s' "$CFG_SECRET" | cmp - "$MN_KEY" || { echo "agent secret file differs" >&2; exit 1; }
printf 'greeting: hello\nport: 8080\n' | cmp - "$(dirname "$(dirname "$(dirname "$MN_KEY")")")/etc/app/app.yml" || { echo "agent yaml file differs" >&2; exit 1; }
echo "$MN_RUN" | grep -F "[-v][$MN_KEY:/run/secrets/key:ro]" >/dev/null || { echo "agent did not mount the secret file: $MN_RUN" >&2; exit 1; }
for out in "$TMP_DIR/cfg-server.log" "$TMP_DIR/cfg-agent.log" "$FAKE_STATE/argv.log"; do
  if grep -F "k3y-$$" "$out" >/dev/null; then echo "secret value leaked into $out" >&2; exit 1; fi
done
"$DESK" down --server "$CFG_URL" --token "$PROBE_TOKEN" >/dev/null
for _ in $(seq 1 40); do pdesk status --state "$CFG_W_DB" | grep 'No managed instances.' >/dev/null && break; sleep 0.15; done
for p in "$PROBE_AGENT_PID" "$PROBE_SRV_PID"; do kill "$p" 2>/dev/null || true; wait "$p" 2>/dev/null || true; done
PROBE_AGENT_PID=""
PROBE_SRV_PID=""
pdesk down --state "$CFG_W_DB" >/dev/null 2>&1 || true

echo "==> 10. control-plane security boundaries (scripts/smoke_security.sh)"
"$(dirname "$0")/smoke_security.sh" "$DESK"

echo "SMOKE TEST PASSED!"
