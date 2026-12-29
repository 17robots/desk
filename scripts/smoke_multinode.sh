#!/usr/bin/env bash
# A control plane with two worker agents on this host: scheduling (spread, label pinning, the
# before_switch hook), the WireGuard mesh and overlay IPAM, DNS records and the agents' UDP DNS
# server, network policies, cordon across re-registration, cross-namespace secret references,
# remote exec and logs, the edge ingress (HTTP headers, SSE, WebSocket), secret rotation without
# a re-apply, remote down, and rescheduling off a dead node.
# Usage: scripts/smoke_multinode.sh [path/to/desk]
# shellcheck source=smoke_lib.sh
. "$(dirname "$0")/smoke_lib.sh" "$@"

TOKEN="desk_smoke_token_multinode"
free_ports 5
read -r PORT ING_PORT DNS_PORT APP_PORT DB_PORT <<<"$FREE_PORTS"
URL="http://127.0.0.1:$PORT"
W1_DB="$TMP_DIR/worker1.db"
W2_DB="$TMP_DIR/worker2.db"
# Workload processes an agent killed with -9 leaves behind (paths are unique to this run).
kill_apps() { pkill -f "$TMP_DIR/app_server.py" 2>/dev/null || true; }
SMOKE_CLEANUP=kill_apps
# Runs a desk command against the control plane (flags go last, so never use it with `--`).
cli() { "$DESK" "$@" --server "$URL" --token "$TOKEN"; }
nodes_has() { cli nodes 2>/dev/null | grep -- "$1" >/dev/null; }

echo "==> control plane and two worker agents (worker-1 tier=web with the DNS server, worker-2 tier=jobs)"
start_server "$PORT" "$TMP_DIR/server.log" --token "$TOKEN" --node-ttl 4 --state "$TMP_DIR/server.db"
curl -sf "$URL/api/v1/health" | grep '"status":"ok"' >/dev/null || fail "health"
start_worker1() {
  start_agent "$W1_DB" "$TMP_DIR/$1" --server "$URL" --token "$TOKEN" --name worker-1 --address 127.0.0.1 \
    --labels "tier = web" --cpu 4000 --interval 250 --dns-port "$DNS_PORT" \
    --wg-key "$TMP_DIR/wg-node1.key" --mesh-conf "$TMP_DIR/wg-node1.conf"
  W1_PID=$LAST_PID
}
start_worker1 w1.log
start_agent "$W2_DB" "$TMP_DIR/w2.log" --server "$URL" --token "$TOKEN" --name worker-2 --address 127.0.0.1 \
  --labels "tier = jobs" --cpu 4000 --interval 250 \
  --wg-key "$TMP_DIR/wg-node2.key" --mesh-conf "$TMP_DIR/wg-node2.conf"
W2_PID=$LAST_PID
wait_for 4 nodes_has 'worker-1.*status=ready' || fail "worker-1 not ready"
wait_for 4 nodes_has 'worker-2.*status=ready' || fail "worker-2 not ready"

echo "==> WireGuard X25519 mesh and overlay IPAM"
MESH_OUT="$(cli mesh)"
echo "$MESH_OUT"
for want in worker-1 worker-2 "overlay=10.200." "pubkey="; do
  echo "$MESH_OUT" | grep -- "$want" >/dev/null || fail "mesh output lacks $want"
done
echo "$MESH_OUT" | grep -i "PLACEHOLDER" >/dev/null && fail "mesh output contains a placeholder"
wait_for 6 grep -q "PublicKey = " "$TMP_DIR/wg-node1.conf" || true
grep -q "PrivateKey = " "$TMP_DIR/wg-node1.conf" || fail "wg-node1.conf has no PrivateKey"
grep -q "PublicKey = " "$TMP_DIR/wg-node1.conf" || fail "wg-node1.conf has no peer PublicKey"
grep -qi "PLACEHOLDER" "$TMP_DIR/wg-node1.conf" && fail "wg-node1.conf contains a placeholder"

echo "==> remote apply: spread, label pinning, the before_switch hook and a cron schedule"
cat > "$TMP_DIR/cluster.dcf" <<DCF
name = multinode
network {
  dns_domain = cluster.local
}
workloads = [
  {
    name = worker
    namespace = app
    runtime = process
    cmd = [/bin/sh, "-c", "echo running && sleep 60"]
    replicas = 2
    resources {
      cpu_millicores = 500
      memory = 128MiB
    }
    rollout {
      before_switch = [/bin/sh, "-c", "echo migrated >> $TMP_DIR/hook.log"]
    }
  }
  {
    name = batch
    namespace = app
    runtime = process
    cmd = [/bin/sh, "-c", "echo batch && sleep 60"]
    replicas = 1
    resources {
      cpu_millicores = 250
      memory = 128MiB
    }
    labels {
      tier = jobs
    }
    env {
      CRON_MARK = from-env
    }
    schedules = [{ name = tick, cron = "* * * * *", cmd = [/bin/sh, "-c", "echo \$CRON_MARK >> $TMP_DIR/cron.log"] }]
  }
]
DCF
APPLY_OUT="$(cli apply "$TMP_DIR/cluster.dcf")"
echo "$APPLY_OUT"
echo "$APPLY_OUT" | grep 'app/worker \[replica 0\] -> node worker-1' >/dev/null || fail "worker replica 0 placement"
echo "$APPLY_OUT" | grep 'app/worker \[replica 1\] -> node worker-2' >/dev/null || fail "worker replica 1 placement"
echo "$APPLY_OUT" | grep 'app/batch \[replica 0\] -> node worker-2' >/dev/null || fail "batch not pinned to tier=jobs"

echo "==> agents reconcile and report healthy=yes to the control plane"
healthy3() { [[ "$(cli status | grep -c 'running  healthy=yes')" -eq 3 ]]; }
wait_for 6 healthy3 || fail "expected 3 healthy replicas: $(cli status)"
grep -q 'migrated' "$TMP_DIR/hook.log" || fail "before_switch hook did not run"

echo "==> the server sends a due cron run to the agent holding the workload"
wait_for 15 grep -q 'from-env' "$TMP_DIR/cron.log" || fail "the cron schedule did not run on an agent"
cron_recorded() { cli get events | grep "cron 'tick' -> ok=true exit=0" >/dev/null; }
wait_for 5 cron_recorded || fail "the cron run's result was not recorded: $(cli get events)"

echo "==> cluster DNS service discovery records"
cli dns > "$TMP_DIR/dns.out"
grep 'worker.app.cluster.local -> 127.0.0.1:' "$TMP_DIR/dns.out" >/dev/null || fail "no DNS record for worker"
grep 'batch.app.cluster.local -> 127.0.0.1:' "$TMP_DIR/dns.out" >/dev/null || fail "no DNS record for batch"

echo "==> remote down requires --yes on non-TTY and drains both worker agents with --yes"
rc=0
cli down >/dev/null 2>&1 || rc=$?
[[ "$rc" -eq 2 ]] || fail "remote down without --yes should exit 2 (got $rc)"
cli down --yes | grep 'cleared 3 scheduled assignment' >/dev/null || fail "remote down"
drained() {
  "$DESK" status --state "$W1_DB" | grep 'No managed instances.' >/dev/null &&
    "$DESK" status --state "$W2_DB" | grep 'No managed instances.' >/dev/null
}
wait_for 5 drained || fail "agents still run replicas after down"

echo "==> re-registration keeps a cordoned node cordoned"
cli cordon worker-1 >/dev/null
stop_pid "$W1_PID"
start_worker1 w1b.log
wait_for 4 grep 'joined' "$TMP_DIR/w1b.log" || true
sleep 0.6
nodes_has 'worker-1.*status=cordoned' || fail "worker-1 lost its cordon on re-registration"
cli uncordon worker-1 >/dev/null
nodes_has 'worker-1.*status=ready' || fail "worker-1 not ready after uncordon"

echo "==> cross-namespace secret refs reach agents; missing secrets block the replica"
"$DESK" secret set db_password s3cr3t-from-prod --ns prod --server "$URL" --token "$TOKEN" >/dev/null
cat > "$TMP_DIR/secrets.dcf" <<DCF
name = multinode
workloads = [
  {
    name = reader
    namespace = app
    runtime = process
    cmd = [/bin/sh, "-c", "echo PW=\$PW && sleep 60"]
    labels { tier = web }
    secrets { PW = "prod/db_password" }
  }
  {
    name = broken
    namespace = app
    runtime = process
    cmd = [/bin/sh, "-c", "echo should-not-run && sleep 60"]
    labels { tier = web }
    secrets { PW = "prod/missing_secret" }
  }
]
DCF
cli apply "$TMP_DIR/secrets.dcf" >/dev/null
wait_for 9 grep -r 'PW=s3cr3t-from-prod' "$TMP_DIR/logs" || fail "the cross-namespace secret did not reach the replica"
grep "not starting .*broken.*prod/missing_secret" "$TMP_DIR/w1b.log" >/dev/null || fail "agent did not refuse the replica with a missing secret"
grep -r 'should-not-run' "$TMP_DIR/logs" >/dev/null 2>&1 && fail "replica with a missing secret started"

echo "==> an HTTP + WebSocket + SSE workload on both nodes"
cat >"$TMP_DIR/app_server.py" <<'PY'
import base64, hashlib, os, socket, struct, sys, threading

PORT = int(os.environ["PORT"])
GREETING = os.environ.get("API_GREETING", "unset")
WS_MAGIC = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"

print(f"app-boot greeting={GREETING} port={PORT}", flush=True)

def handle_client(conn):
    try:
        data = b""
        while b"\r\n\r\n" not in data:
            chunk = conn.recv(4096)
            if not chunk:
                return
            data += chunk
        hdr_block = data.split(b"\r\n\r\n", 1)[0].decode("latin1")
        lines = hdr_block.split("\r\n")
        parts = lines[0].split(" ")
        path = parts[1] if len(parts) > 1 else "/"
        headers = {}
        for ln in lines[1:]:
            if ":" in ln:
                k, v = ln.split(":", 1)
                headers[k.strip().lower()] = v.strip()

        if path == "/ws" and headers.get("upgrade", "").lower() == "websocket":
            ws_key = headers.get("sec-websocket-key", "")
            accept = base64.b64encode(hashlib.sha1((ws_key + WS_MAGIC).encode()).digest()).decode()
            resp = (
                "HTTP/1.1 101 Switching Protocols\r\n"
                "Upgrade: websocket\r\n"
                "Connection: Upgrade\r\n"
                f"Sec-WebSocket-Accept: {accept}\r\n\r\n"
            )
            conn.sendall(resp.encode())
            # Read one client-masked RFC 6455 text frame and echo it back unmasked
            h = conn.recv(2)
            if len(h) < 2:
                return
            plen = h[1] & 0x7f
            masked = (h[1] & 0x80) != 0
            mask = conn.recv(4) if masked else b"\x00\x00\x00\x00"
            payload = bytearray()
            while len(payload) < plen:
                c = conn.recv(plen - len(payload))
                if not c:
                    break
                payload.extend(c)
            if masked:
                for i in range(len(payload)):
                    payload[i] ^= mask[i % 4]
            reply = b"ws-echo:" + bytes(payload)
            frame = bytes([0x81, len(reply)]) + reply
            conn.sendall(frame)
            return

        if path == "/sse":
            hdr = (
                "HTTP/1.1 200 OK\r\n"
                "Content-Type: text/event-stream\r\n"
                "Cache-Control: no-cache\r\n"
                "Connection: close\r\n\r\n"
            )
            conn.sendall(hdr.encode())
            conn.sendall(f"data: sse-1-{GREETING}\n\n".encode())
            conn.sendall(f"data: sse-2-{GREETING}\n\n".encode())
            return

        custom = headers.get("x-custom-test", "")
        xfp = headers.get("x-forwarded-proto", "")
        body = f"greeting={GREETING};custom={custom};xfp={xfp}\n".encode()
        resp = (
            f"HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\n"
            f"Content-Length: {len(body)}\r\nConnection: close\r\n\r\n"
        ).encode() + body
        conn.sendall(resp)
    finally:
        try:
            conn.close()
        except Exception:
            pass

srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEPORT, 1)
srv.bind(("127.0.0.1", PORT))
srv.listen(32)
while True:
    c, _ = srv.accept()
    threading.Thread(target=handle_client, args=(c,), daemon=True).start()
PY
"$DESK" secret set api_greeting hello-v1 --server "$URL" --token "$TOKEN" >/dev/null
cat >"$TMP_DIR/app.dcf" <<DCF
name = multinode
workloads {
  app {
    runtime = process
    cmd = "python3 $TMP_DIR/app_server.py"
    replicas = 2
    port = $APP_PORT
    env {
      PORT = "$APP_PORT"
    }
    secrets {
      API_GREETING = api_greeting
    }
    health = "/health"
    ingress = "http://*/"
  }
  db {
    runtime = process
    cmd = [/bin/sh, "-c", "sleep 300"]
    replicas = 1
    port = $DB_PORT
    allow_from = "app"
  }
}
DCF
cli apply "$TMP_DIR/app.dcf" >/dev/null
app_up() {
  local st; st="$(cli status 2>/dev/null)" || return 1
  [[ "$(echo "$st" | grep "default/app" | grep -c "running")" -ge 2 ]] && echo "$st" | grep "healthy=yes" >/dev/null
}
wait_for 10 app_up || fail "app replicas not running and healthy: $(cli status)"

echo "==> declarative network policies"
NP_OUT="$(cli netpol)"
echo "$NP_OUT" | grep "default/db" >/dev/null || fail "netpol lacks default/db: $NP_OUT"
echo "$NP_OUT" | grep "table inet desk_netpol" >/dev/null || fail "netpol lacks the nftables table: $NP_OUT"

echo "==> worker-1's UDP DNS server resolves app.default.cluster.local"
python3 - "$DNS_PORT" <<'PY' || fail "UDP DNS lookup"
import socket, struct, sys
port = int(sys.argv[1])
def encode_name(name):
    out = b""
    for p in name.split("."):
        out += bytes([len(p)]) + p.encode()
    return out + b"\x00"
txid = 0x4242
hdr = struct.pack("!HHHHHH", txid, 0x0100, 1, 0, 0, 0)
q = hdr + encode_name("app.default.cluster.local") + struct.pack("!HH", 1, 1)
s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
s.settimeout(3.0)
s.sendto(q, ("127.0.0.1", port))
resp, _ = s.recvfrom(512)
rid, flags, qd, an, ns, ar = struct.unpack("!HHHHHH", resp[:12])
assert rid == txid, f"bad txid {rid}"
assert (flags & 0x0f) == 0, f"DNS error rcode={flags & 0x0f}"
assert an >= 1, f"expected >=1 A answer, got {an}"
PY

echo "==> remote desk exec and desk logs over the pull channel"
"$DESK" exec app --server "$URL" --token "$TOKEN" -- /bin/sh -c "echo remote-exec-works" | grep "remote-exec-works" >/dev/null || fail "remote exec"
cli logs app | grep "app-boot greeting=hello-v1" >/dev/null || fail "remote logs"

echo "==> edge ingress: HTTP headers, SSE streaming, WebSocket upgrade"
"$DESK" ingress --server "$URL" --token "$TOKEN" --port "$ING_PORT" --interval 250 >"$TMP_DIR/ingress.log" 2>&1 &
PIDS="$PIDS $!"
wait_for 4 curl -fsS "http://127.0.0.1:${ING_PORT}/_desk/health" || fail "ingress did not come up"
HTTP_OUT="$(curl -fsS -H "X-Custom-Test: header-ok" "http://127.0.0.1:${ING_PORT}/hello")"
for want in "greeting=hello-v1" "custom=header-ok" "xfp=http"; do
  echo "$HTTP_OUT" | grep "$want" >/dev/null || fail "ingress HTTP response lacks $want: $HTTP_OUT"
done
SSE_OUT="$(curl -fsS "http://127.0.0.1:${ING_PORT}/sse")"
echo "$SSE_OUT" | grep "data: sse-1-hello-v1" >/dev/null || fail "SSE event 1: $SSE_OUT"
echo "$SSE_OUT" | grep "data: sse-2-hello-v1" >/dev/null || fail "SSE event 2: $SSE_OUT"
python3 - "$ING_PORT" <<'PY' || fail "WebSocket through the ingress"
import base64, os, socket, sys
port = int(sys.argv[1])
key = base64.b64encode(os.urandom(16)).decode()
s = socket.create_connection(("127.0.0.1", port), timeout=5)
req = (
    "GET /ws HTTP/1.1\r\n"
    f"Host: 127.0.0.1:{port}\r\n"
    "Upgrade: websocket\r\n"
    "Connection: Upgrade\r\n"
    f"Sec-WebSocket-Key: {key}\r\n"
    "Sec-WebSocket-Version: 13\r\n\r\n"
)
s.sendall(req.encode())
resp = b""
while b"\r\n\r\n" not in resp:
    c = s.recv(4096)
    assert c, "closed before 101"
    resp += c
assert b"101 Switching Protocols" in resp, f"expected 101, got {resp!r}"
msg = b"hello-websocket"
mask = b"\x12\x34\x56\x78"
masked = bytes(msg[i] ^ mask[i % 4] for i in range(len(msg)))
frame = bytes([0x81, 0x80 | len(msg)]) + mask + masked
s.sendall(frame)
h = s.recv(2)
assert len(h) == 2 and h[0] == 0x81, f"bad ws frame header {h!r}"
plen = h[1] & 0x7f
body = s.recv(plen)
assert body == b"ws-echo:hello-websocket", f"unexpected ws echo {body!r}"
s.close()
PY

echo "==> secret rotation reloads the workload without a re-apply"
"$DESK" secret set api_greeting hello-v2 --server "$URL" --token "$TOKEN" >/dev/null
both_reloaded() {
  [[ "$(grep -c 'started desk-default-app-' "$TMP_DIR/w1b.log" 2>/dev/null || echo 0)" -ge 2 ]] &&
    [[ "$(grep -c 'started desk-default-app-' "$TMP_DIR/w2.log" 2>/dev/null || echo 0)" -ge 2 ]] &&
    out_has "greeting=hello-v2" curl -fsS "http://127.0.0.1:${ING_PORT}/hello"
}
wait_for 10 both_reloaded || fail "workload did not reload after the secret rotation"

echo "==> a dead node is detected and its replicas rescheduled onto the survivor"
kill -9 "$W2_PID" 2>/dev/null || true
healed() {
  nodes_has 'worker-2.*not_ready' && [[ "$(cli status 2>/dev/null | grep "default/app" | grep -c "node=worker-1")" -ge 2 ]]
}
wait_for 14 healed || fail "dead worker-2 was not detected and rescheduled onto worker-1: $(cli nodes; cli status)"
curl -fsS "http://127.0.0.1:${ING_PORT}/hello" | grep "greeting=hello-v2" >/dev/null || fail "traffic lost after rescheduling"

pass "MULTI-NODE SMOKE TEST PASSED!"
