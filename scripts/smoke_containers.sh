#!/usr/bin/env bash
# Container runtimes, checked against a fake podman and crun that log every call (no real
# containers are started): crun adoption and exec, OCI crash cleanup, published ports and binds,
# UDP ports, argv, `network = none`, internal cluster networks, exec and tcp health probes (on
# apply and on an agent's refresh pass), and workload config files (locally and on an agent).
# Usage: scripts/smoke_containers.sh [path/to/desk]
# shellcheck source=smoke_lib.sh
. "$(dirname "$0")/smoke_lib.sh" "$@"

install_fake_runtimes
export PATH="$FAKE_BIN:$PATH"
# A valkey-cli on the host PATH that records every run: an in-container probe must never reach it.
TRAP_BIN="$TMP_DIR/trapbin"
mkdir -p "$TRAP_BIN"
printf '#!/bin/sh\necho "$*" >> "%s/host-probe.log"\nexit 1\n' "$FAKE_STATE" > "$TRAP_BIN/valkey-cli"
chmod +x "$TRAP_BIN/valkey-cli"
# file_mode PATH: `ls -l`-style mode string (-rw-r--r--); file_owner PATH: uid:gid (GNU and BSD alike).
file_mode() { python3 -c 'import os, stat, sys; print(stat.filemode(os.lstat(sys.argv[1]).st_mode))' "$1"; }
file_owner() { python3 -c 'import os, sys; s = os.lstat(sys.argv[1]); print("%d:%d" % (s.st_uid, s.st_gid))' "$1"; }
no_host_probe() { [[ ! -e "$FAKE_STATE/host-probe.log" ]] || fail "exec probe ran on the host $1: $(cat "$FAKE_STATE/host-probe.log")"; }

echo "==> crun instances are adopted and exec'd via crun; crashed OCI containers are removed"
RT_DB="$TMP_DIR/rt/state.db"
cat > "$TMP_DIR/rt.dcf" <<DCF
name = rt-smoke
state = "$RT_DB"
workloads = [
  { name = boxed, namespace = rt, runtime = crun, image = "localhost/fake:1", cmd = [/bin/sleep, "60"] }
  { name = web, namespace = rt, runtime = oci, image = "localhost/fake:1" }
]
DCF
AGENT_DBS="$AGENT_DBS $RT_DB"
"$DESK" apply "$TMP_DIR/rt.dcf" --state "$RT_DB" >/dev/null
# Re-applying must adopt the running crun container, not start a duplicate.
"$DESK" apply "$TMP_DIR/rt.dcf" --state "$RT_DB" >/dev/null
[[ "$(grep -c '^crun run' "$FAKE_STATE/calls.log")" -eq 1 ]] || fail "re-apply started a second crun container"
[[ "$("$DESK" status --state "$RT_DB" | grep -c 'rt/boxed')" -eq 1 ]] || fail "rt/boxed is not listed once"
# `desk exec` of a crun instance runs `crun exec <container> <cmd...>`, never the command on the host.
printf '#!/bin/sh\necho "$*" >> "%s/host-exec.log"\n' "$FAKE_STATE" > "$FAKE_BIN/exec-trap"
chmod +x "$FAKE_BIN/exec-trap"
"$DESK" exec rt/boxed --state "$RT_DB" -- exec-trap now | grep -x 'in-crun-container' >/dev/null || fail "desk exec did not run in the crun container"
grep -E '^crun exec [^ ]*boxed[^ ]* exec-trap now$' "$FAKE_STATE/calls.log" >/dev/null || fail "desk exec did not use crun exec: $(grep '^crun exec' "$FAKE_STATE/calls.log")"
[[ ! -e "$FAKE_STATE/host-exec.log" ]] || fail "desk exec ran on the host: $(cat "$FAKE_STATE/host-exec.log")"
# Crash the OCI container: the next apply removes it before forgetting its row.
OLD_CID=""
for f in "$FAKE_STATE"/oci-*; do [[ -e "$f" ]] && OLD_CID="${f##*/oci-}" && break; done
[[ -n "$OLD_CID" ]] || fail "no OCI container started"
echo false > "$FAKE_STATE/oci-$OLD_CID"
echo "---crash---" >> "$FAKE_STATE/calls.log"
"$DESK" apply "$TMP_DIR/rt.dcf" --state "$RT_DB" >/dev/null
sed -n '/^---crash---$/,$p' "$FAKE_STATE/calls.log" | grep "^podman rm -f $OLD_CID\$" >/dev/null || fail "crashed container $OLD_CID not removed"
[[ "$("$DESK" status --state "$RT_DB" | grep -c 'rt/web.*running')" -eq 1 ]] || fail "rt/web not running again"
"$DESK" down --state "$RT_DB" >/dev/null

echo "==> OCI publish bind address, UDP ports, empty argv elements and network = none reach the runtime CLI"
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
AGENT_DBS="$AGENT_DBS $NET_DB"
mark ---net---
"$DESK" apply "$TMP_DIR/net.dcf" --state "$NET_DB" >/dev/null
PUB_RUN="$(since ---net--- | grep '^\[run\].*\[desk.workload=pub\]')"
SEALED_RUN="$(since ---net--- | grep '^\[run\].*\[desk.workload=sealed\]')"
echo "$PUB_RUN" | grep -F '[-p][0.0.0.0:18950:18950]' >/dev/null || fail "bind 0.0.0.0 not published: $PUB_RUN"
echo "$PUB_RUN" | grep -F '[-p][127.0.0.1:18951:18951][-p][10.0.0.5:18951:18951]' >/dev/null || fail "private bind not published with loopback: $PUB_RUN"
echo "$PUB_RUN" | grep -F '[-p][127.0.0.1:18952:18952]' >/dev/null || fail "default bind changed: $PUB_RUN"
echo "$PUB_RUN" | grep -F '[valkey-server][--save][][--port][6379]' >/dev/null || fail "empty argv element dropped: $PUB_RUN"
echo "$SEALED_RUN" | grep -F '[--network][none]' >/dev/null || fail "network = none not passed: $SEALED_RUN"
if echo "$SEALED_RUN" | grep -F '[--network-alias]' >/dev/null; then fail "network = none got aliases: $SEALED_RUN"; fi
echo "$SEALED_RUN" | grep -F '[valkey-server][--save][]' >/dev/null || fail "quoted empty word dropped: $SEALED_RUN"
# UDP ports publish with /udp; the TCP port next to them keeps the plain form.
GAME_RUN0="$(since ---net--- | grep '^\[run\].*\[desk.workload=game\]' | grep -F -- '-game-0-')"
GAME_RUN1="$(since ---net--- | grep '^\[run\].*\[desk.workload=game\]' | grep -F -- '-game-1-')"
echo "$GAME_RUN0" | grep -F '[-p][0.0.0.0:2456:2456/udp]' >/dev/null || fail "udp bind 0.0.0.0 not published: $GAME_RUN0"
echo "$GAME_RUN0" | grep -F '[-p][127.0.0.1:2457:2457/udp]' >/dev/null || fail "default-bind udp not published: $GAME_RUN0"
echo "$GAME_RUN0" | grep -F '[-p][0.0.0.0:18962:18962]' >/dev/null || fail "tcp port next to udp changed: $GAME_RUN0"
echo "$GAME_RUN1" | grep -F '[-p][0.0.0.0::2456/udp]' >/dev/null || fail "extra replica udp port not ephemeral: $GAME_RUN1"
# The extra replica's host port is looked up for the TCP port, never the UDP one listed first.
since ---net--- | grep '^\[port\].*\[18962\]$' >/dev/null || fail "host port not queried for the tcp port: $(since ---net--- | grep '^\[port\]')"
if since ---net--- | grep '^\[port\].*\[245[678]\]$' >/dev/null; then fail "host port queried for a udp port"; fi
# The instance port (what probes, ingress, DNS and port-forward dial) is the TCP port, or none.
"$DESK" get instances --state "$NET_DB" > "$TMP_DIR/net-instances.out"
grep 'net/game .*port=18962$' "$TMP_DIR/net-instances.out" >/dev/null || fail "game instance port is not the tcp port: $(cat "$TMP_DIR/net-instances.out")"
grep 'net/udponly .*port=0$' "$TMP_DIR/net-instances.out" >/dev/null || fail "udp-only instance got a port: $(cat "$TMP_DIR/net-instances.out")"
grep 'net/boxedudp .*port=0$' "$TMP_DIR/net-instances.out" >/dev/null || fail "udp-only crun instance got a port: $(cat "$TMP_DIR/net-instances.out")"
if "$DESK" port-forward net/udponly 19999 --state "$NET_DB" >"$TMP_DIR/pf.out" 2>&1; then fail "port-forward to a udp-only workload succeeded"; fi
grep 'no exposed TCP port' "$TMP_DIR/pf.out" >/dev/null || fail "port-forward message: $(cat "$TMP_DIR/pf.out")"
"$DESK" down --state "$NET_DB" >/dev/null

echo "==> internal cluster networks: created before their workloads, joined by name, removed on down"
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
AGENT_DBS="$AGENT_DBS $INET_DB"
# hand-net was made by hand (no desk.managed label): desk adopts it and never removes it.
printf 'true\n\n' > "$FAKE_STATE/net-hand-net"
mark ---inet---
"$DESK" apply "$TMP_DIR/inet.dcf" --state "$INET_DB" >/dev/null
INET_LOG="$(since ---inet---)"
echo "$INET_LOG" | grep -Fx '[network][create][--internal][--label][desk.managed=true][cache-net]' >/dev/null || fail "internal network not created: $INET_LOG"
[[ "$(echo "$INET_LOG" | grep -c '^\[network\]\[create\]')" -eq 1 ]] || fail "unexpected network creates: $INET_LOG"
# The network exists before the first workload that joins it starts.
CREATE_AT="$(echo "$INET_LOG" | grep -n '^\[network\]\[create\]' | cut -d: -f1)"
FIRST_RUN_AT="$(echo "$INET_LOG" | grep -n '^\[run\]' | head -n 1 | cut -d: -f1)"
[[ "$CREATE_AT" -lt "$FIRST_RUN_AT" ]] || fail "network created after a workload started: $INET_LOG"
CORE_RUN="$(echo "$INET_LOG" | grep '^\[run\].*\[desk.workload=core\]')"
VALKEY_RUN="$(echo "$INET_LOG" | grep '^\[run\].*\[desk.workload=valkey\]')"
HANDY_RUN="$(echo "$INET_LOG" | grep '^\[run\].*\[desk.workload=handy\]')"
echo "$CORE_RUN" | grep -F '[--network][podman][--network][cache-net][--network-alias][core][--network-alias][core.inet]' >/dev/null || fail "core not on both networks: $CORE_RUN"
echo "$CORE_RUN" | grep -F '[-p][127.0.0.1:18970:18970]' >/dev/null || fail "core port not published: $CORE_RUN"
echo "$VALKEY_RUN" | grep -F '[--network][cache-net][--network-alias][valkey][--network-alias][valkey.inet]' >/dev/null || fail "valkey not on cache-net by name: $VALKEY_RUN"
if echo "$VALKEY_RUN" | grep -F '[--network][podman]' >/dev/null; then fail "valkey joined the default network: $VALKEY_RUN"; fi
echo "$HANDY_RUN" | grep -F '[--network][hand-net]' >/dev/null || fail "network = hand-net not passed: $HANDY_RUN"
# Re-applying finds the network and creates nothing.
mark ---inet2---
"$DESK" apply "$TMP_DIR/inet.dcf" --state "$INET_DB" >/dev/null
if since ---inet2--- | grep '^\[network\]\[create\]' >/dev/null; then fail "re-apply created a network again"; fi
# down removes the network desk made, keeps the hand-made one, and never touches an unused one.
mark ---inet-down---
"$DESK" down --state "$INET_DB" | grep 'removed 1 network(s)' >/dev/null || fail "down did not report the removed network"
DOWN_LOG="$(since ---inet-down---)"
echo "$DOWN_LOG" | grep -Fx '[network][rm][cache-net]' >/dev/null || fail "cache-net not removed on down: $DOWN_LOG"
if echo "$DOWN_LOG" | grep -F '[network][rm][hand-net]' >/dev/null; then fail "hand-made network removed: $DOWN_LOG"; fi
# The network goes only after its workloads are stopped.
RM_AT="$(echo "$DOWN_LOG" | grep -n '^\[network\]\[rm\]' | cut -d: -f1)"
LAST_STOP_AT="$(echo "$DOWN_LOG" | grep -n '^\[stop\]\|^\[rm\]' | tail -n 1 | cut -d: -f1)"
[[ "$RM_AT" -gt "$LAST_STOP_AT" ]] || fail "network removed before its workloads stopped: $DOWN_LOG"
[[ ! -f "$FAKE_STATE/net-cache-net" && -f "$FAKE_STATE/net-hand-net" ]] || fail "network files after down: $(ls "$FAKE_STATE")"
# A network that already exists WITHOUT --internal is never adopted as internal.
printf 'false\n\n' > "$FAKE_STATE/net-cache-net"
if "$DESK" apply "$TMP_DIR/inet.dcf" --state "$INET_DB" >"$TMP_DIR/inet.out" 2>&1; then fail "apply adopted a non-internal network"; fi
grep "network 'cache-net' already exists with internal = false" "$TMP_DIR/inet.out" >/dev/null || fail "mismatch message: $(cat "$TMP_DIR/inet.out")"
if since ---inet-down--- | grep '^\[run\]' >/dev/null; then fail "workloads started on a non-internal network"; fi
rm -f "$FAKE_STATE/net-cache-net" "$FAKE_STATE/net-hand-net"
"$DESK" down --state "$INET_DB" >/dev/null
# Load-time checks: unknown network names and ports on internal-only workloads.
cat > "$TMP_DIR/inet_bad.dcf" <<'DCF'
name = inet-bad
network { networks { "cache-net" { internal = true } } }
workloads = [ { name = valkey, image = "localhost/fake:1", networks = [cahce-net] } ]
DCF
if "$DESK" validate "$TMP_DIR/inet_bad.dcf" >"$TMP_DIR/inet_bad.out" 2>&1; then fail "unknown network accepted"; fi
grep "unknown network 'cahce-net'" "$TMP_DIR/inet_bad.out" >/dev/null || fail "unknown network message: $(cat "$TMP_DIR/inet_bad.out")"
sed 's/networks = \[cahce-net\]/port = 6379, networks = [cache-net]/' "$TMP_DIR/inet_bad.dcf" > "$TMP_DIR/inet_ports.dcf"
if "$DESK" validate "$TMP_DIR/inet_ports.dcf" >"$TMP_DIR/inet_bad.out" 2>&1; then fail "ports on an internal-only workload accepted"; fi
grep 'joins only internal networks' "$TMP_DIR/inet_bad.out" >/dev/null || fail "internal ports message: $(cat "$TMP_DIR/inet_bad.out")"

echo "==> exec health probes of OCI workloads run inside the container (podman exec) on apply"
PROBE_DB="$TMP_DIR/probe/state.db"
cat > "$TMP_DIR/probe.dcf" <<DCF
name = probe-smoke
workloads = [
  { name = valkey, namespace = cache, runtime = oci, image = "localhost/fake:1", health = "exec:valkey-cli ping" }
]
DCF
AGENT_DBS="$AGENT_DBS $PROBE_DB"
mark ---probe---
PATH="$TRAP_BIN:$PATH" "$DESK" apply "$TMP_DIR/probe.dcf" --state "$PROBE_DB" >/dev/null
CID="$(run_cid ---probe--- valkey)"
[[ -n "$CID" ]] || fail "valkey container not started: $(since ---probe---)"
since ---probe--- | grep -Fx "[exec][$CID][valkey-cli][ping]" >/dev/null || fail "apply did not probe through podman exec: $(since ---probe---)"
"$DESK" status --state "$PROBE_DB" | grep 'cache/valkey.*healthy=yes' >/dev/null || fail "valkey not healthy after apply: $("$DESK" status --state "$PROBE_DB")"
no_host_probe "during apply"
"$DESK" down --state "$PROBE_DB" >/dev/null

# One control plane and one worker agent (with the fakes and the valkey-cli trap on its PATH) for
# the agent-side checks below. The agent re-probes running replicas on every refresh pass.
free_ports 3
read -r SRV_PORT WEB_PORT EPH_PORT <<<"$FREE_PORTS"
SRV_URL="http://127.0.0.1:$SRV_PORT"
TOKEN="desk_smoke_token_containers"
W_DB="$TMP_DIR/agent/worker.db"
mkdir -p "$TMP_DIR/agent"
start_server "$SRV_PORT" "$TMP_DIR/server.log" --token "$TOKEN" --state "$TMP_DIR/agent/server.db"
PATH="$FAKE_BIN:$TRAP_BIN:$PATH" start_agent "$W_DB" "$TMP_DIR/agent.log" --server "$SRV_URL" --token "$TOKEN" \
  --name fake-worker --address 127.0.0.1 --interval 250
wait_for 4 out_has 'fake-worker.*status=ready' "$DESK" nodes --server "$SRV_URL" --token "$TOKEN" || fail "fake-worker not ready"
wstatus() { "$DESK" status --state "$W_DB"; }
remote_down() {
  "$DESK" down --yes --server "$SRV_URL" --token "$TOKEN" >/dev/null
  wait_for 6 out_has 'No managed instances.' wstatus || fail "the agent did not stop its replicas"
}

echo "==> exec probes on the agent's refresh pass run inside the container too"
cat > "$TMP_DIR/probe_agent.dcf" <<DCF
name = probe-smoke
workloads = [
  { name = valkey, namespace = cache, runtime = oci, image = "localhost/fake:1", health { kind = exec, cmd = ["valkey-cli", "ping"], interval = 250ms, unhealthy_after = 1 } }
]
DCF
mark ---probe-agent---
"$DESK" apply "$TMP_DIR/probe_agent.dcf" --server "$SRV_URL" --token "$TOKEN" >/dev/null
agent_execs() {
  local cid; cid="$(run_cid ---probe-agent--- valkey)"
  [[ -n "$cid" ]] || return 1
  # One probe when the replica starts, then at least two refresh passes.
  [[ "$(since ---probe-agent--- | grep -cFx "[exec][$cid][valkey-cli][ping]" || true)" -ge 3 ]]
}
wait_for 12 agent_execs || fail "agent refresh did not probe through podman exec: $(since ---probe-agent---)"
no_host_probe "during agent refresh"
wait_for 4 out_has 'cache/valkey.*running.*healthy=yes' wstatus || fail "agent marked valkey unhealthy: $(wstatus)"
# The in-container exit status decides health: a failing `podman exec` turns the replica unhealthy.
touch "$FAKE_STATE/exec-fail"
wait_for 4 out_has 'cache/valkey.*running.*healthy=no' wstatus || fail "failing in-container probe left valkey healthy: $(wstatus)"
rm -f "$FAKE_STATE/exec-fail"
no_host_probe "during agent refresh"
remote_down

echo "==> tcp probes: the agent refresh pass uses the start path's target (published host port, or in the container)"
# web publishes WEB_PORT; its extra replica gets an ephemeral host port, which the fake `podman port`
# reports as EPH_PORT. A listener on each logs every connection, so the probes' targets are visible.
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
python3 "$TMP_DIR/tgt_listen.py" "$TGT_LOG" "$WEB_PORT" "$EPH_PORT" &
TGT_LISTEN_PID=$!
PIDS="$PIDS $TGT_LISTEN_PID"
echo "$WEB_PORT 127.0.0.1:$EPH_PORT" > "$FAKE_STATE/port-map"
cat > "$TMP_DIR/tgt.dcf" <<DCF
name = tgt-smoke
network { networks { "cache-net" { internal = true } } }
workloads = [
  { name = web, namespace = tgt, runtime = oci, image = "localhost/fake:1", replicas = 2, port = $WEB_PORT, health { kind = tcp, port = $WEB_PORT, interval = 250ms, unhealthy_after = 1 } }
  { name = valkey, namespace = tgt, runtime = oci, image = "localhost/fake:1", networks = [cache-net], health { kind = tcp, port = 6379, interval = 250ms, unhealthy_after = 1 } }
]
DCF
mark ---tgt-agent---
"$DESK" apply "$TMP_DIR/tgt.dcf" --server "$SRV_URL" --token "$TOKEN" >/dev/null
tgt_ephemeral() { grep -cx "$EPH_PORT" "$TGT_LOG" 2>/dev/null || true; }
tgt_in_container() {
  local cid; cid="$(run_cid ---tgt-agent--- valkey)"
  [[ -n "$cid" ]] || { echo 0; return; }
  since ---tgt-agent--- | grep -F "[exec][$cid][sh][-c][" | grep -cF '][desk-probe][6379][2]' || true
}
# One probe when each replica starts, then at least two refresh passes.
tgt_probed() { [[ "$(tgt_ephemeral)" -ge 3 && "$(tgt_in_container)" -ge 3 ]]; }
wait_for 12 tgt_probed || true
[[ "$(tgt_ephemeral)" -ge 3 ]] || fail "refresh did not probe web's extra replica at its host port $EPH_PORT ($(tgt_ephemeral) connections): $(sort "$TGT_LOG" 2>/dev/null | uniq -c)"
[[ "$(tgt_in_container)" -ge 3 ]] || fail "valkey's unpublished tcp probe did not run in the container on start and refresh ($(tgt_in_container)): $(since ---tgt-agent--- | grep '^\[exec\]')"
# The extra replica records its host port, and every replica stays healthy across refresh passes.
"$DESK" get instances --state "$W_DB" | grep "tgt/web .*port=$EPH_PORT\$" >/dev/null || fail "web replica 1 host port not recorded: $("$DESK" get instances --state "$W_DB")"
sleep 1
[[ "$(wstatus | grep -c 'tgt/.*running.*healthy=yes')" -eq 3 ]] || fail "a replica turned unhealthy on refresh: $(wstatus)"
# The in-container check decides valkey's health, as for exec probes.
touch "$FAKE_STATE/exec-fail"
wait_for 4 out_has 'tgt/valkey.*running.*healthy=no' wstatus || fail "failing in-container tcp probe left valkey healthy: $(wstatus)"
rm -f "$FAKE_STATE/exec-fail"
remote_down
stop_pid "$TGT_LISTEN_PID"
rm -f "$FAKE_STATE/port-map"

echo "==> config files: rendered, written read-only per revision, mounted into the container, rolled out on change"
CFG_DB="$TMP_DIR/cfg/state.db"
CFG_SECRET="$(printf 'line one\nk3y-%s' "$$")"
KEY_PART="k3y-$$"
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
AGENT_DBS="$AGENT_DBS $CFG_DB"
mark ---cfg---
"$DESK" apply "$TMP_DIR/cfg.dcf" --state "$CFG_DB" >"$TMP_DIR/cfg-apply.out" 2>&1 || fail "config files apply: $(cat "$TMP_DIR/cfg-apply.out")"
RUN1="$(since ---cfg--- | grep '^\[run\].*\[desk.workload=web\]')"
[[ "$(echo "$RUN1" | wc -l)" -eq 1 ]] || fail "expected one web run: $RUN1"
REV1="$(ls "$TMP_DIR/cfg/files/cfg/web")"
[[ "$(echo "$REV1" | wc -l)" -eq 1 ]] || fail "expected one revision directory: $REV1"
ROOT1="$TMP_DIR/cfg/files/cfg/web/$REV1/root"
for f in /etc/searxng/settings.yml /etc/searxng/limiter.toml /etc/app/raw.conf /etc/app/app.json /run/secrets/key; do
  echo "$RUN1" | grep -F "[-v][$ROOT1$f:$f:ro]" >/dev/null || fail "$f not mounted read-only: $RUN1"
done
printf 'use_default_settings: true\nserver:\n  limiter: true\n  port: 8080\n  secret_key: v1\nsearch:\n  formats:\n    - html\n' | cmp - "$ROOT1/etc/searxng/settings.yml" || fail "settings.yml differs: $(cat "$ROOT1/etc/searxng/settings.yml")"
printf '[botdetection]\ntrusted_proxies = ["127.0.0.0/8", "::1"]\n\n[botdetection.ip_limit]\nlink_token = false\n' | cmp - "$ROOT1/etc/searxng/limiter.toml" || fail "limiter.toml differs: $(cat "$ROOT1/etc/searxng/limiter.toml")"
printf 'raw: "as is"\nno = rendering' | cmp - "$ROOT1/etc/app/raw.conf" || fail "raw.conf differs"
printf '{\n  "name": "app",\n  "ports": [\n    8080\n  ]\n}\n' | cmp - "$ROOT1/etc/app/app.json" || fail "app.json differs"
printf '%s' "$CFG_SECRET" | cmp - "$ROOT1/run/secrets/key" || fail "secret file differs"
# Modes: 0644 by default, as declared, 0600 for a secret; owner as declared; the files root is private.
[[ "$(file_mode "$ROOT1/etc/searxng/settings.yml")" == "-rw-r--r--" ]] || fail "settings.yml mode: $(file_mode "$ROOT1/etc/searxng/settings.yml")"
[[ "$(file_mode "$ROOT1/etc/app/raw.conf")" == "-rw-r-----" ]] || fail "raw.conf mode: $(file_mode "$ROOT1/etc/app/raw.conf")"
[[ "$(file_mode "$ROOT1/run/secrets/key")" == "-rw-------" ]] || fail "secret file mode: $(file_mode "$ROOT1/run/secrets/key")"
[[ "$(file_owner "$ROOT1/etc/app/raw.conf")" == "$(id -u):$(id -g)" ]] || fail "raw.conf owner: $(file_owner "$ROOT1/etc/app/raw.conf")"
[[ "$(file_mode "$TMP_DIR/cfg/files")" == "drwx------" ]] || fail "files root mode: $(file_mode "$TMP_DIR/cfg/files")"
# The secret's value never shows in desk's output, status, events or the runtime's arguments.
for out in "$TMP_DIR/cfg-apply.out" "$FAKE_STATE/argv.log"; do
  if grep -F "$KEY_PART" "$out" >/dev/null; then fail "secret value leaked into $out"; fi
done
for sub in "status" "get instances" "get events" "get workloads" "describe web"; do
  read -r -a sub_args <<<"$sub"
  if "$DESK" "${sub_args[@]}" --state "$CFG_DB" 2>&1 | grep -F "$KEY_PART" >/dev/null; then fail "secret value shown by desk $sub"; fi
done
# crun: the bundle's config.json bind-mounts the file read-only.
bundles=("$TMP_DIR"/.desk/bundles/desk-cfg-boxed-*)
BUNDLE="${bundles[0]}"
boxed_srcs=("$TMP_DIR"/cfg/files/cfg/boxed/*/root/etc/boxed.yml)
BOXED_SRC="${boxed_srcs[*]}"
grep -F "{\"destination\":\"/etc/boxed.yml\",\"type\":\"bind\",\"source\":\"$BOXED_SRC\",\"options\":[\"rbind\",\"ro\"]}" "$BUNDLE/config.json" >/dev/null || fail "crun bundle lacks the file mount: $(cat "$BUNDLE/config.json")"
# The same manifest again: nothing to roll out.
mark ---cfg-same---
"$DESK" apply "$TMP_DIR/cfg.dcf" --state "$CFG_DB" >/dev/null
if since ---cfg-same--- | grep '^\[run\]' >/dev/null; then fail "unchanged files restarted a replica"; fi
# A change to one file's content is a new revision: a new replica mounts the new file, the old one
# is removed, and the old revision's directory with it.
OLD_CID="$(echo "$RUN1" | sed -n 's/.*\[--name\]\[\([^]]*\)\].*/\1/p')"
write_cfg_manifest v2
mark ---cfg-v2---
"$DESK" apply "$TMP_DIR/cfg.dcf" --state "$CFG_DB" >/dev/null
RUN2="$(since ---cfg-v2--- | grep '^\[run\].*\[desk.workload=web\]')"
[[ -n "$RUN2" ]] || fail "a file content change did not roll out web"
if since ---cfg-v2--- | grep '^\[run\].*\[desk.workload=boxed\]' >/dev/null; then fail "boxed restarted though its files did not change"; fi
since ---cfg-v2--- | grep -Fx "[rm][-f][$OLD_CID]" >/dev/null || fail "old replica $OLD_CID not removed: $(since ---cfg-v2---)"
REV2="$(ls "$TMP_DIR/cfg/files/cfg/web")"
[[ "$(echo "$REV2" | wc -l)" -eq 1 && "$REV2" != "$REV1" ]] || fail "revision directories after rollout: $REV2 (was $REV1)"
echo "$RUN2" | grep -F "[-v][$TMP_DIR/cfg/files/cfg/web/$REV2/root/etc/searxng/settings.yml:/etc/searxng/settings.yml:ro]" >/dev/null || fail "new replica does not mount the new revision: $RUN2"
grep -x '  secret_key: v2' "$TMP_DIR/cfg/files/cfg/web/$REV2/root/etc/searxng/settings.yml" >/dev/null || fail "new content not written"
# Process workloads have no container to mount files into: refused before anything starts.
printf 'name = cfg-proc\nworkloads = [ { name = p, runtime = process, cmd = [/bin/true], files { "/etc/x" { content = x } } } ]\n' > "$TMP_DIR/cfg-proc.dcf"
if "$DESK" validate "$TMP_DIR/cfg-proc.dcf" >"$TMP_DIR/cfg-proc.out" 2>&1; then fail "files on a process workload validated"; fi
grep -F "runtime = process has none" "$TMP_DIR/cfg-proc.out" >/dev/null || fail "process refusal message: $(cat "$TMP_DIR/cfg-proc.out")"
"$DESK" down --state "$CFG_DB" >/dev/null
[[ ! -e "$TMP_DIR/cfg/files/cfg/web" ]] || fail "desk down left the config files behind: $(ls -R "$TMP_DIR/cfg/files")"

echo "==> config files on an agent: the server resolves the secret for this node only, the agent writes and mounts the files"
CFG_SECRET="$CFG_SECRET" "$DESK" secret set cfg_key --value-env CFG_SECRET --ns cfg --server "$SRV_URL" --token "$TOKEN" >/dev/null
cat > "$TMP_DIR/cfgmn.dcf" <<DCF
name = cfgmn-smoke
workloads = [
  { name = web, namespace = cfg, runtime = oci, image = "localhost/fake:1", files {
    "/etc/app/app.yml" { yaml { greeting = "hello", port = 8080 } }
    "/run/secrets/key" { secret = cfg_key }
  } }
]
DCF
mark ---cfgmn---
"$DESK" apply "$TMP_DIR/cfgmn.dcf" --server "$SRV_URL" --token "$TOKEN" >/dev/null
mn_run() { since ---cfgmn--- | grep '^\[run\].*\[desk.workload=web\]'; }
wait_for 8 mn_run || fail "agent did not start the workload with files"
MN_RUN="$(mn_run)"
mn_keys=("$TMP_DIR"/agent/files/cfg/web/*/root/run/secrets/key)
MN_KEY="${mn_keys[0]}"
[[ -e "$MN_KEY" ]] || fail "agent wrote no secret file"
printf '%s' "$CFG_SECRET" | cmp - "$MN_KEY" || fail "agent secret file differs"
printf 'greeting: hello\nport: 8080\n' | cmp - "$(dirname "$(dirname "$(dirname "$MN_KEY")")")/etc/app/app.yml" || fail "agent yaml file differs"
echo "$MN_RUN" | grep -F "[-v][$MN_KEY:/run/secrets/key:ro]" >/dev/null || fail "agent did not mount the secret file: $MN_RUN"
for out in "$TMP_DIR/server.log" "$TMP_DIR/agent.log" "$FAKE_STATE/argv.log"; do
  if grep -F "$KEY_PART" "$out" >/dev/null; then fail "secret value leaked into $out"; fi
done
remote_down

pass "CONTAINERS SMOKE TEST PASSED!"
