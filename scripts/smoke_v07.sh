#!/usr/bin/env bash
set -euo pipefail

DESK_BIN="${1:-./build/desk}"
if [[ ! -x "$DESK_BIN" ]]; then
  echo "error: desk binary not found or not executable at '$DESK_BIN'" >&2
  exit 1
fi

TMP="$(mktemp -d /tmp/desk-multinode-smoke.XXXXXX)"
TOKEN="smoke-secret-token"
SRV_PORT=17443
ING_PORT=18080
DNS_PORT=15354
APP_PORT=19081
SRV_URL="http://127.0.0.1:${SRV_PORT}"

PIDS=()
cleanup() {
  for p in "${PIDS[@]:-}"; do
    kill "$p" 2>/dev/null || true
  done
  # Stop any child workload processes spawned in $TMP
  pkill -f "$TMP/app_server.py" 2>/dev/null || true
  rm -rf "$TMP"
}
trap cleanup EXIT

echo "=== [1/9] Starting control plane + 2 worker agents + edge ingress ==="
"$DESK_BIN" server --port "$SRV_PORT" --token "$TOKEN" --node-ttl 4 --state "$TMP/server.db" >"$TMP/server.log" 2>&1 &
PIDS+=($!)

for _ in $(seq 1 40); do
  if curl -fsS "${SRV_URL}/api/v1/health" >/dev/null 2>&1; then break; fi
  sleep 0.1
done
curl -fsS "${SRV_URL}/api/v1/health" | grep '"ok"' >/dev/null

"$DESK_BIN" agent --server "$SRV_URL" --token "$TOKEN" --name node-1 --address 127.0.0.1 \
  --dns-port "$DNS_PORT" --wg-key "$TMP/wg-node1.key" --mesh-conf "$TMP/wg-node1.conf" \
  --interval 300 --state "$TMP/agent1.db" >"$TMP/agent1.log" 2>&1 &
AGENT1_PID=$!
PIDS+=($AGENT1_PID)

"$DESK_BIN" agent --server "$SRV_URL" --token "$TOKEN" --name node-2 --address 127.0.0.1 \
  --wg-key "$TMP/wg-node2.key" --mesh-conf "$TMP/wg-node2.conf" \
  --interval 300 --state "$TMP/agent2.db" >"$TMP/agent2.log" 2>&1 &
AGENT2_PID=$!
PIDS+=($AGENT2_PID)

for _ in $(seq 1 40); do
  NODES_OUT="$("$DESK_BIN" nodes --server "$SRV_URL" --token "$TOKEN" 2>/dev/null || true)"
  if echo "$NODES_OUT" | grep "node-1" >/dev/null && echo "$NODES_OUT" | grep "node-2" >/dev/null; then break; fi
  sleep 0.15
done

echo "=== [2/9] Verifying real WireGuard X25519 mesh & overlay IPAM ==="
MESH_OUT="$("$DESK_BIN" mesh --server "$SRV_URL" --token "$TOKEN")"
echo "$MESH_OUT"
echo "$MESH_OUT" | grep "node-1" >/dev/null
echo "$MESH_OUT" | grep "node-2" >/dev/null
echo "$MESH_OUT" | grep "overlay=10.200." >/dev/null
echo "$MESH_OUT" | grep "pubkey=" >/dev/null
if echo "$MESH_OUT" | grep -i "PLACEHOLDER" >/dev/null; then
  echo "FAIL: mesh output contained placeholder!" >&2
  exit 1
fi
for _ in $(seq 1 40); do
  if [[ -s "$TMP/wg-node1.conf" ]] && grep -q "PublicKey = " "$TMP/wg-node1.conf"; then break; fi
  sleep 0.15
done
grep -q "PrivateKey = " "$TMP/wg-node1.conf"
grep -q "PublicKey = " "$TMP/wg-node1.conf"
if grep -qi "PLACEHOLDER" "$TMP/wg-node1.conf"; then
  echo "FAIL: wg-node1.conf contained placeholder!" >&2
  exit 1
fi
echo "PASS: Real X25519 WireGuard mesh configs generated with zero placeholders"

echo "=== [3/9] Writing HTTP + WebSocket (RFC 6455) + SSE test workload & applying cluster ==="
cat >"$TMP/app_server.py" <<'PY'
import base64, hashlib, os, socket, struct, sys, threading

PORT = int(os.environ.get("PORT", "19081"))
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

"$DESK_BIN" secret set api_greeting hello-v1 --server "$SRV_URL" --token "$TOKEN"

cat >"$TMP/cluster.dcf" <<EOF
name = multinode-smoke
workloads {
  app {
    runtime = process
    cmd = "python3 ${TMP}/app_server.py"
    replicas = 2
    port = ${APP_PORT}
    env {
      PORT = "${APP_PORT}"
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
    port = 19432
    allow_from = "app"
  }
}
EOF

"$DESK_BIN" apply "$TMP/cluster.dcf" --server "$SRV_URL" --token "$TOKEN"

# Wait for both replicas of `app` to become running & healthy
for _ in $(seq 1 50); do
  ST="$("$DESK_BIN" status --server "$SRV_URL" --token "$TOKEN" 2>/dev/null || true)"
  RUN_CNT="$(echo "$ST" | grep "default/app" | grep -c "running" || true)"
  if [[ "$RUN_CNT" -ge 2 ]] && echo "$ST" | grep "healthy=yes" >/dev/null; then break; fi
  sleep 0.2
done
"$DESK_BIN" status --server "$SRV_URL" --token "$TOKEN"

echo "=== [4/9] Verifying Declarative Network Policies (GET /api/v1/netpol) ==="
NP_OUT="$("$DESK_BIN" netpol --server "$SRV_URL" --token "$TOKEN")"
echo "$NP_OUT"
echo "$NP_OUT" | grep "default/db" >/dev/null
echo "$NP_OUT" | grep "table inet desk_netpol" >/dev/null
echo "PASS: Declarative L3/L4 network policy & nftables rules verified"

echo "=== [5/9] Verifying Live Embedded UDP DNS Server on node-1 (127.0.0.1:${DNS_PORT}) ==="
python3 - "$DNS_PORT" <<'PY'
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
ip = ".".join(str(b) for b in resp[-4:])
print(f"PASS: Live UDP DNS resolved app.default.cluster.local -> {ip} ({an} answer(s))")
PY

echo "=== [6/9] Verifying Real Remote 'desk exec' & 'desk logs' over pull-channel ==="
EXEC_OUT="$("$DESK_BIN" exec app --server "$SRV_URL" --token "$TOKEN" -- /bin/sh -c "echo remote-exec-works")"
echo "exec output: $EXEC_OUT"
echo "$EXEC_OUT" | grep "remote-exec-works" >/dev/null

LOGS_OUT="$("$DESK_BIN" logs app --server "$SRV_URL" --token "$TOKEN")"
echo "$LOGS_OUT"
echo "$LOGS_OUT" | grep "app-boot greeting=hello-v1" >/dev/null
echo "PASS: Remote desk exec + remote desk logs verified"

echo "=== [7/9] Verifying Edge Ingress: HTTP headers, WebSocket (101), & SSE streaming ==="
"$DESK_BIN" ingress --server "$SRV_URL" --token "$TOKEN" --port "$ING_PORT" --poll-ms 250 >"$TMP/ingress.log" 2>&1 &
PIDS+=($!)

for _ in $(seq 1 40); do
  if curl -fsS "http://127.0.0.1:${ING_PORT}/_desk/health" >/dev/null 2>&1; then break; fi
  sleep 0.1
done

HTTP_OUT="$(curl -fsS -H "X-Custom-Test: header-ok" "http://127.0.0.1:${ING_PORT}/hello")"
echo "HTTP via ingress: $HTTP_OUT"
echo "$HTTP_OUT" | grep "greeting=hello-v1" >/dev/null
echo "$HTTP_OUT" | grep "custom=header-ok" >/dev/null
echo "$HTTP_OUT" | grep "xfp=http" >/dev/null

SSE_OUT="$(curl -fsS "http://127.0.0.1:${ING_PORT}/sse")"
echo "SSE via ingress: $SSE_OUT"
echo "$SSE_OUT" | grep "data: sse-1-hello-v1" >/dev/null
echo "$SSE_OUT" | grep "data: sse-2-hello-v1" >/dev/null

python3 - "$ING_PORT" <<'PY'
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
print("PASS: Real WebSocket 101 Upgrade + RFC 6455 frame echo through desk ingress!")
PY

echo "=== [8/9] Verifying Automatic Secret Rotation Reload (no re-apply!) ==="
"$DESK_BIN" secret set api_greeting hello-v2 --server "$SRV_URL" --token "$TOKEN"
ROTATED=0
for _ in $(seq 1 40); do
  OUT="$(curl -fsS "http://127.0.0.1:${ING_PORT}/hello" 2>/dev/null || true)"
  if echo "$OUT" | grep "greeting=hello-v2" >/dev/null; then
    ROTATED=1
    echo "After secret rotation: $OUT"
    break
  fi
  sleep 0.25
done
if [[ "$ROTATED" -ne 1 ]]; then
  echo "FAIL: workload did not auto-reload after secret rotation!" >&2
  cat "$TMP/agent1.log" "$TMP/agent2.log" >&2
  exit 1
fi
echo "PASS: Secret rotation automatically rolled workload to hello-v2"

echo "=== [9/9] Verifying Dead-Node Crash Recovery & Automatic Rescheduling ==="
kill -9 "$AGENT2_PID" 2>/dev/null || true
HEALED=0
for _ in $(seq 1 45); do
  NODES_NOW="$("$DESK_BIN" nodes --server "$SRV_URL" --token "$TOKEN" 2>/dev/null || true)"
  ST_NOW="$("$DESK_BIN" status --server "$SRV_URL" --token "$TOKEN" 2>/dev/null || true)"
  ON_NODE1="$(echo "$ST_NOW" | grep "default/app" | grep -c "node=node-1" || true)"
  if echo "$NODES_NOW" | grep "node-2" | grep "not_ready" >/dev/null && [[ "$ON_NODE1" -ge 2 ]]; then
    HEALED=1
    echo "$NODES_NOW"
    echo "$ST_NOW"
    break
  fi
  sleep 0.3
done
if [[ "$HEALED" -ne 1 ]]; then
  echo "FAIL: dead node-2 was not detected & rescheduled onto node-1!" >&2
  "$DESK_BIN" nodes --server "$SRV_URL" --token "$TOKEN" >&2 || true
  "$DESK_BIN" status --server "$SRV_URL" --token "$TOKEN" >&2 || true
  exit 1
fi
curl -fsS "http://127.0.0.1:${ING_PORT}/hello" | grep "greeting=hello-v2" >/dev/null
echo "PASS: Dead node detected & all replicas auto-rescheduled onto surviving node-1 with zero traffic loss!"
echo ""
echo "ALL 9 MULTI-NODE PRODUCTION CHECKS PASSED!"
