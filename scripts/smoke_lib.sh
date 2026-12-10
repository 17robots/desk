# Shared setup for the smoke suites (scripts/smoke_*.sh), sourced as `. smoke_lib.sh "$@"`.
#
# Gives each suite: DESK (absolute path to the binary under test, from $1), REPO (the repository
# root), TMP_DIR (a scratch directory, removed on exit, and the working directory), fail, wait_for,
# http, manifest_json, free_ports, start_server / start_agent (killed and drained on exit), and
# install_fake_runtimes (a fake podman and crun that log every call).
# shellcheck shell=bash
set -euo pipefail

# shellcheck disable=SC2034 # used by the suites that source this file
REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DESK="${1:-./build/desk}"
if [[ ! -x "$DESK" ]]; then
  echo "error: desk binary not found or not executable at '$DESK'" >&2
  exit 1
fi
DESK="$(cd "$(dirname "$DESK")" && pwd)/$(basename "$DESK")"
TMP_DIR="$(mktemp -d "/tmp/desk-$(basename "$0" .sh).XXXXXX")"
cd "$TMP_DIR"

# Background processes and agent state stores, stopped and drained on exit (space-separated, so
# this works under macOS's bash 3.2 with `set -u`).
PIDS=""
AGENT_DBS=""
LAST_PID=""
FAILED=0
# Loopback ports this run reserved with free_ports, released on exit.
SMOKE_PORTS=""
SMOKE_PORT_DIR="/tmp/desk-smoke-ports"
# Extra cleanup a suite needs (a function name), run before the processes are stopped.
SMOKE_CLEANUP=""

smoke_cleanup() {
  if [[ -n "$SMOKE_CLEANUP" ]]; then "$SMOKE_CLEANUP" || true; fi
  for p in $PIDS; do kill "$p" 2>/dev/null || true; done
  for p in $PIDS; do wait "$p" 2>/dev/null || true; done
  for db in $AGENT_DBS; do "$DESK" down --state "$db" >/dev/null 2>&1 || true; done
  for port in $SMOKE_PORTS; do rm -rf "${SMOKE_PORT_DIR:?}/$port"; done
  rm -rf "$TMP_DIR"
}
trap smoke_cleanup EXIT

# fail MESSAGE: prints the message and the tail of every log in TMP_DIR, then exits.
# SMOKE_KEEP_GOING=1 reports every failing check instead of stopping at the first one.
fail() {
  echo "FAIL: $*" >&2
  if [[ "${SMOKE_KEEP_GOING:-}" == 1 ]]; then FAILED=1; return 0; fi
  for f in "$TMP_DIR"/*.log; do
    [[ -f "$f" ]] || continue
    echo "--- $f" >&2
    tail -n 20 "$f" >&2
  done
  exit 1
}

# Ends a suite: reports failures collected under SMOKE_KEEP_GOING=1, else prints MESSAGE.
pass() {
  [[ "$FAILED" == 0 ]] || { echo "$(basename "$0" .sh): FAILED" >&2; exit 1; }
  echo "$*"
}

# wait_for SECONDS COMMAND...: retries COMMAND every 0.1s until it succeeds; false on timeout.
wait_for() {
  local n=$(( $1 * 10 )); shift
  for _ in $(seq 1 "$n"); do
    if "$@" >/dev/null 2>&1; then return 0; fi
    sleep 0.1
  done
  return 1
}

# Succeeds when the output of COMMAND... matches the grep pattern PATTERN.
out_has() {
  local pattern="$1"; shift
  "$@" 2>/dev/null | grep -- "$pattern" >/dev/null
}

wait_health() {
  wait_for 10 curl -sf "$1/api/v1/health" || fail "server at $1 did not come up"
}

# free_ports N: sets FREE_PORTS to N distinct loopback port numbers that are free for both TCP and
# UDP. Each one is reserved for this run (a directory under SMOKE_PORT_DIR naming this shell's PID,
# released on exit; a dead run's reservations are reclaimed), so suites running at once never pick
# the same port. Ports come from 20000-32767, below the kernel's ephemeral range, so client
# connections never take them first. Call it directly, not in $(...), so the reservations are
# recorded for the cleanup: `free_ports 2; read -r A B <<<"$FREE_PORTS"`.
free_ports() {
  local ports
  mkdir -p "$SMOKE_PORT_DIR"
  ports="$(python3 -I - "$1" "$SMOKE_PORT_DIR" "$$" <<'PY'
import os, random, shutil, socket, sys
count, base, owner = int(sys.argv[1]), sys.argv[2], sys.argv[3]

def alive(pid):
    try:
        os.kill(int(pid), 0)
    except PermissionError:
        return True  # another user's process
    except (OSError, ValueError):
        return False
    return True

def reserve(port):
    path = os.path.join(base, str(port))
    try:
        os.mkdir(path)
    except FileExistsError:
        try:
            with open(os.path.join(path, "pid")) as f:
                holder = f.read().strip()
        except OSError:
            return False  # being reserved right now
        if alive(holder):
            return False
        try:
            os.rename(path, f"{path}.stale.{owner}")
        except OSError:
            return False
        shutil.rmtree(f"{path}.stale.{owner}", ignore_errors=True)
        return reserve(port)
    with open(os.path.join(path, "pid"), "w") as f:
        f.write(owner)
    return True

def bindable(port):
    for kind in (socket.SOCK_STREAM, socket.SOCK_DGRAM):
        s = socket.socket(socket.AF_INET, kind)
        try:
            s.bind(("127.0.0.1", port))
        except OSError:
            return False
        finally:
            s.close()
    return True

picked = []
for port in random.sample(range(20000, 32768), 12768):
    if len(picked) == count:
        break
    if not reserve(port):
        continue
    if bindable(port):
        picked.append(port)
    else:
        shutil.rmtree(os.path.join(base, str(port)), ignore_errors=True)
if len(picked) < count:
    sys.exit("no free loopback ports")
print(" ".join(map(str, picked)))
PY
)" || fail "free_ports: $ports"
  SMOKE_PORTS="$SMOKE_PORTS $ports"
  # shellcheck disable=SC2034 # read by the suites
  FREE_PORTS="$ports"
}

# http METHOD URL TOKEN [BODY]: prints the status code; the response body is in $TMP_DIR/body.
http() {
  if [[ $# -ge 4 ]]; then
    curl -s -o "$TMP_DIR/body" -w '%{http_code}' -X "$1" -H "Authorization: Bearer $3" \
      -H 'Content-Type: application/json' --data "$4" "$2" || true
  else
    curl -s -o "$TMP_DIR/body" -w '%{http_code}' -X "$1" -H "Authorization: Bearer $3" "$2" || true
  fi
}

# JSON body {"manifest_dcf": <file contents>}.
manifest_json() {
  python3 -c 'import json,sys; print(json.dumps({"manifest_dcf": open(sys.argv[1]).read()}))' "$1"
}

# start_server PORT LOG ARGS...: starts `desk server --port PORT ARGS...` and waits for its health
# endpoint. The server's PID is in LAST_PID.
start_server() {
  local port="$1" log="$2"; shift 2
  "$DESK" server --port "$port" "$@" >"$log" 2>&1 &
  LAST_PID=$!
  PIDS="$PIDS $LAST_PID"
  wait_health "http://127.0.0.1:$port"
}

# start_agent STATE LOG ARGS...: starts `desk agent ARGS... --state STATE` (with PATH as the caller
# has it). Its PID is in LAST_PID; its state store is drained on exit.
start_agent() {
  local state="$1" log="$2"; shift 2
  "$DESK" agent "$@" --state "$state" >"$log" 2>&1 &
  LAST_PID=$!
  PIDS="$PIDS $LAST_PID"
  AGENT_DBS="$AGENT_DBS $state"
}

# stop_pid PID: stops one process this suite started.
stop_pid() {
  kill "$1" 2>/dev/null || true
  wait "$1" 2>/dev/null || true
}

# install_fake_runtimes: a fake podman and crun in FAKE_BIN (put it first on PATH), with their
# state in FAKE_STATE. Every call is logged twice: as a line in calls.log ("podman run ...") and
# with each argument bracketed in argv.log ("[run][--name][x]...", so an empty argument shows as
# []). Each call writes its line in one append, so replicas started in parallel never interleave.
#
# podman: run --name N ... | inspect --format F IDS... | stop | rm -f | kill | port C P | exec C CMD...
#   | network inspect|create|rm. A container is the file oci-<name>: "true" while running,
#   "false [CODE]" once exited (CODE defaults to 137). FAKE_STATE/port-map maps a container port
#   to a host address for `port` ("PORT HOST:HOSTPORT" per line); FAKE_STATE/exec-fail makes
#   `exec` fail. A network is the file net-<name>: line 1 its internal flag, line 2 its
#   desk.managed label.
# crun: run -d --bundle DIR ID | state ID | kill ID SIG | delete -f ID | exec ID CMD...
install_fake_runtimes() {
  FAKE_BIN="$TMP_DIR/fakebin"
  FAKE_STATE="$TMP_DIR/fakestate"
  mkdir -p "$FAKE_BIN" "$FAKE_STATE"
  cat > "$FAKE_BIN/crun" <<'SH'
#!/bin/sh
echo "crun $*" >> "@STATE@/calls.log"
case "$1" in
  run) for a in "$@"; do id="$a"; done; echo running > "@STATE@/crun-$id" ;;
  state) [ -f "@STATE@/crun-$2" ] || exit 1; printf '{"id":"%s","status":"%s"}\n' "$2" "$(cat "@STATE@/crun-$2")" ;;
  kill) [ -f "@STATE@/crun-$2" ] && echo stopped > "@STATE@/crun-$2" ;;
  delete) for a in "$@"; do id="$a"; done; rm -f "@STATE@/crun-$id" ;;
  exec) [ "$(cat "@STATE@/crun-$2" 2>/dev/null)" = running ] || { echo "container $2 does not exist" >&2; exit 1; }; echo "in-crun-container" ;;
esac
exit 0
SH
  cat > "$FAKE_BIN/podman" <<'SH'
#!/bin/sh
echo "podman $*" >> "@STATE@/calls.log"
l=; for a in "$@"; do l="$l[$a]"; done; echo "$l" >> "@STATE@/argv.log"
cmd="$1"; shift
case "$cmd" in
  run)
    name=""; prev=""
    for a in "$@"; do [ "$prev" = "--name" ] && name="$a"; prev="$a"; done
    echo true > "@STATE@/oci-$name"; echo "$name" ;;
  inspect)
    fmt="$2"; shift 2; rc=0
    for id in "$@"; do
      if [ -f "@STATE@/oci-$id" ]; then
        read -r st code < "@STATE@/oci-$id"
        case "$fmt" in
          *Id*) echo "$id|/$id|$st" ;;
          *) if [ "$st" = true ]; then echo "true|0"; else echo "false|${code:-137}"; fi ;;
        esac
      else rc=1; fi
    done
    exit $rc ;;
  stop) for a in "$@"; do id="$a"; done; [ -f "@STATE@/oci-$id" ] && echo false > "@STATE@/oci-$id" ;;
  rm) for a in "$@"; do id="$a"; done; rm -f "@STATE@/oci-$id" ;;
  port) [ -f "@STATE@/port-map" ] && sed -n "s/^$2 //p" "@STATE@/port-map" ;;
  exec)
    # Fails like podman for a container that is not running.
    [ "$(cat "@STATE@/oci-$1" 2>/dev/null)" = true ] || { echo "Error: no such container $1" >&2; exit 125; }
    [ -f "@STATE@/exec-fail" ] && exit 1 ;;
  network)
    sub="$1"; shift
    for a in "$@"; do net="$a"; done
    case "$sub" in
      inspect)
        [ -f "@STATE@/net-$net" ] || { echo "Error: network $net: no such network" >&2; exit 125; }
        case "$2" in *Labels*) sed -n 2p "@STATE@/net-$net" ;; *) sed -n 1p "@STATE@/net-$net" ;; esac ;;
      create)
        internal=false; managed=""
        for a in "$@"; do
          [ "$a" = --internal ] && internal=true
          [ "$a" = desk.managed=true ] && managed=true
        done
        printf '%s\n%s\n' "$internal" "$managed" > "@STATE@/net-$net"; echo "$net" ;;
      rm) rm -f "@STATE@/net-$net"; echo "$net" ;;
    esac ;;
esac
exit 0
SH
  # desk runs runtime CLIs with a minimal environment, so the state dir is baked into the fakes.
  for f in crun podman; do
    sed "s#@STATE@#$FAKE_STATE#g" "$FAKE_BIN/$f" > "$FAKE_BIN/$f.tmp"
    mv "$FAKE_BIN/$f.tmp" "$FAKE_BIN/$f"
    chmod +x "$FAKE_BIN/$f"
  done
}

# The fake runtime log since the marker line MARKER (see `mark`).
since() { sed -n "/^$1\$/,\$p" "$FAKE_STATE/argv.log"; }
mark() { echo "$1" >> "$FAKE_STATE/argv.log"; }
# The container name of the last `podman run` of workload W since MARKER.
run_cid() { { since "$1" | grep "^\[run\].*\[desk.workload=$2\]" | tail -n 1 | sed -n 's/.*\[--name\]\[\([^]]*\)\].*/\1/p'; } || true; }
