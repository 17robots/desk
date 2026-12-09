#!/usr/bin/env bash
# End-to-end checks for the control plane's security boundaries: secret references resolved on the
# server, RBAC before resource expansion, OIDC-only clusters, client token precedence, OCI job exit
# codes on agents, agent registration retries, heartbeat ownership and namespace-scoped listings.
# Usage: scripts/smoke_security.sh [path/to/desk]   (needs curl and python3; podman is not needed)
set -euo pipefail

DESK="${1:-./build/desk}"
DESK="$(cd "$(dirname "$DESK")" && pwd)/$(basename "$DESK")"
TMP_DIR="$(mktemp -d /tmp/desk-security.XXXXXX)"
PIDS=""
AGENT_DBS=""
FAILED=0

cleanup() {
  for p in $PIDS; do kill "$p" 2>/dev/null || true; done
  for p in $PIDS; do wait "$p" 2>/dev/null || true; done
  for db in $AGENT_DBS; do "$DESK" down --state "$db" >/dev/null 2>&1 || true; done
  rm -rf "$TMP_DIR"
}
trap cleanup EXIT

fail() {
  echo "FAIL: $*" >&2
  # SMOKE_KEEP_GOING=1 reports every failing check instead of stopping at the first one.
  if [ "${SMOKE_KEEP_GOING:-}" = 1 ]; then FAILED=1; return 0; fi
  for f in "$TMP_DIR"/*.log; do
    [ -f "$f" ] || continue
    echo "--- $f" >&2
    tail -n 20 "$f" >&2
  done
  exit 1
}

# JSON body {"manifest_dcf": <file contents>}.
manifest_json() {
  python3 -c 'import json,sys; print(json.dumps({"manifest_dcf": open(sys.argv[1]).read()}))' "$1"
}

# http METHOD URL TOKEN [BODY] -> prints the status code; the response body is in $TMP_DIR/body.
http() {
  if [ $# -ge 4 ]; then
    curl -s -o "$TMP_DIR/body" -w '%{http_code}' -X "$1" -H "Authorization: Bearer $3" -d "$4" "$2"
  else
    curl -s -o "$TMP_DIR/body" -w '%{http_code}' -X "$1" -H "Authorization: Bearer $3" "$2"
  fi
}

wait_health() {
  for _ in $(seq 1 100); do
    if curl -sf "$1/api/v1/health" >/dev/null 2>&1; then return 0; fi
    sleep 0.1
  done
  fail "server at $1 did not come up"
}

# wait_for SECONDS COMMAND...: retries COMMAND every 0.25s.
wait_for() {
  local n=$(( $1 * 4 )); shift
  for _ in $(seq 1 "$n"); do
    if "$@" >/dev/null 2>&1; then return 0; fi
    sleep 0.25
  done
  return 1
}

status_has() { curl -s -H "Authorization: Bearer $2" "$1/api/v1/status" | grep "$3" >/dev/null; }

PORT=17861
URL="http://127.0.0.1:$PORT"
TOKEN="sec-master-token"
STATE="$TMP_DIR/srv"
mkdir -p "$STATE"

echo "==> 1. agent started before the server keeps retrying registration, then heartbeats"
"$DESK" agent --server "$URL" --token "$TOKEN" --name w1 --address 127.0.0.1 --cpu 8000 --interval 250 --state "$TMP_DIR/w1.db" >"$TMP_DIR/w1.log" 2>&1 &
PIDS="$PIDS $!"; AGENT_DBS="$AGENT_DBS $TMP_DIR/w1.db"
sleep 2
grep 'failed to join' "$TMP_DIR/w1.log" >/dev/null || fail "agent did not report the failed join"
APP_FEED_KEY="feed-value" "$DESK" server --port "$PORT" --token "$TOKEN" --state "$STATE/server.db" >"$TMP_DIR/server.log" 2>&1 &
PIDS="$PIDS $!"
wait_health "$URL"
wait_for 20 grep 'joined' "$TMP_DIR/w1.log" || fail "agent never joined after the server started"
wait_for 10 sh -c "curl -s -H 'Authorization: Bearer $TOKEN' $URL/api/v1/nodes | grep '\"w1\"' | grep ready" || fail "w1 not ready"

echo "==> 2. secret references are resolved from desk's store and checked against RBAC"
cat > "$TMP_DIR/base.dcf" <<'DCF'
name = sec
namespaces = [dev, prod]
rbac {
  roles = [
    { name = dev-deployer, namespaces = [dev], permissions = [read, apply] }
    { name = viewer, namespaces = [dev], permissions = [read] }
    { name = reader, namespaces = ["*"], permissions = [read] }
  ]
  bindings = [
    { subject = alice, role = dev-deployer }
    { subject = mallory, role = viewer }
    { subject = rita, role = reader }
  ]
}
workloads = [
  { name = feed, namespace = dev, runtime = process, cmd = ["/bin/sh", "-c", "echo K=$K; sleep 1000"], secrets { K = "env://APP_FEED_KEY" } }
  { name = db, namespace = prod, runtime = process, cmd = ["/bin/sleep", "1000"] }
]
DCF
[ "$(http POST "$URL/api/v1/apply" "$TOKEN" "$(manifest_json "$TMP_DIR/base.dcf")")" = 200 ] || fail "master apply: $(cat "$TMP_DIR/body")"
ALICE="$("$DESK" token mint alice --token "$TOKEN" | tail -n 1)"
MALLORY="$("$DESK" token mint mallory --token "$TOKEN" | tail -n 1)"
RITA="$("$DESK" token mint rita --token "$TOKEN" | tail -n 1)"
# An admin-authored env:// reference to an ordinary variable of the server works.
wait_for 20 sh -c "curl -s -H 'Authorization: Bearer $TOKEN' $URL/api/v1/logs/dev/feed | grep 'K=feed-value'" || fail "env://APP_FEED_KEY not delivered: $(curl -s -H "Authorization: Bearer $TOKEN" "$URL/api/v1/logs/dev/feed")"

# with_web REF: base manifest plus dev/web using secret reference REF.
with_web() {
  sed -e "s#^workloads = \[#workloads = [\\
  { name = web, namespace = dev, runtime = process, cmd = [\"/bin/sh\", \"-c\", \"echo T=\$T; sleep 1000\"], secrets { T = \"$1\" } }#" "$TMP_DIR/base.dcf" > "$TMP_DIR/web.dcf"
}
for ref in "env://DESK_TOKEN" "env://APP_FEED_KEY" "file://$STATE/master.key" "file:///proc/self/status" "dial://prod/x" "dial://x"; do
  with_web "$ref"
  c="$(http POST "$URL/api/v1/apply" "$ALICE" "$(manifest_json "$TMP_DIR/web.dcf")")"
  [ "$c" = 403 ] || fail "alice adding $ref: HTTP $c $(cat "$TMP_DIR/body")"
done
# The server's own credentials and files are refused even for the master token.
for ref in "env://DESK_TOKEN" "env://DESK_PG_URL" "env://DIAL_TOKEN" "file://$STATE/master.key" "file:///proc/self/environ"; do
  with_web "$ref"
  c="$(http POST "$URL/api/v1/apply" "$TOKEN" "$(manifest_json "$TMP_DIR/web.dcf")")"
  [ "$c" = 403 ] || fail "master adding $ref: HTTP $c $(cat "$TMP_DIR/body")"
  grep 'is refused' "$TMP_DIR/body" >/dev/null || fail "refusal message for $ref: $(cat "$TMP_DIR/body")"
done
# A bare name is looked up in desk's store only: no fallback to the server's environment.
with_web "desk_token"
c="$(http POST "$URL/api/v1/apply" "$ALICE" "$(manifest_json "$TMP_DIR/web.dcf")")"
[ "$c" = 200 ] || fail "alice apply with a bare secret name (and the unchanged env:// ref of dev/feed): HTTP $c $(cat "$TMP_DIR/body")"
wait_for 20 status_has "$URL" "$TOKEN" 'secret dev/desk_token not found' || fail "missing bare secret not reported: $(curl -s -H "Authorization: Bearer $TOKEN" "$URL/api/v1/status")"
curl -s -H "Authorization: Bearer $TOKEN" "$URL/api/v1/logs/dev/web" | grep "$TOKEN" >/dev/null && fail "the master token leaked into dev/web"

echo "==> 3. a denied apply writes nothing; a preview (diff) writes nothing"
cp "$TMP_DIR/base.dcf" "$TMP_DIR/evil.dcf"
printf 'resources = [ { kind = postgres, name = evil, namespace = prod, spec { version = "16" } } ]\n' >> "$TMP_DIR/evil.dcf"
c="$(http POST "$URL/api/v1/apply" "$MALLORY" "$(manifest_json "$TMP_DIR/evil.dcf")")"
[ "$c" = 403 ] || fail "mallory apply: HTTP $c"
c="$(http POST "$URL/api/v1/diff" "$RITA" "$(manifest_json "$TMP_DIR/evil.dcf")")"
[ "$c" = 200 ] || fail "rita diff: HTTP $c $(cat "$TMP_DIR/body")"
curl -s -H "Authorization: Bearer $TOKEN" "$URL/api/v1/secrets" | grep 'pg-evil-password' >/dev/null && fail "a denied apply or a diff stored prod/pg-evil-password"

echo "==> 4. namespace-scoped readers see only their own counts and no revision notes"
curl -s -H "Authorization: Bearer $TOKEN" -d '{"name":"w2","address":"127.0.0.1","cpu_total":4000}' "$URL/api/v1/nodes/register" >/dev/null
curl -s -H "Authorization: Bearer $ALICE" "$URL/api/v1/history" > "$TMP_DIR/hist.json"
grep '"note"' "$TMP_DIR/hist.json" >/dev/null && fail "alice sees revision notes: $(cat "$TMP_DIR/hist.json")"
grep '"id"' "$TMP_DIR/hist.json" >/dev/null || fail "alice sees no revisions"
curl -s -H "Authorization: Bearer $TOKEN" "$URL/api/v1/history" | grep '"note"' >/dev/null || fail "admin lost revision notes"
python3 - "$URL" "$ALICE" "$TOKEN" <<'PY' || fail "status counts"
import json, sys, urllib.request
def get(tok):
    req = urllib.request.Request(sys.argv[1] + "/api/v1/status", headers={"Authorization": "Bearer " + tok})
    return json.load(urllib.request.urlopen(req))
a, m = get(sys.argv[2]), get(sys.argv[3])
assert m["nodes"] == 2, m
assert a["nodes"] == 1, a  # only w1 runs dev replicas; w2 runs nothing of dev
assert a["dns_count"] <= m["dns_count"], (a, m)
assert all(x["namespace"] == "dev" for x in a["assignments"]), a
PY

echo "==> 5. a node can only report its own instances"
W2="$(curl -s -H "Authorization: Bearer $TOKEN" -d '{"name":"w2","address":"127.0.0.1","cpu_total":4000}' "$URL/api/v1/nodes/register" | python3 -c 'import json,sys; print(json.load(sys.stdin)["node_token"])')"
IID="$(curl -s -H "Authorization: Bearer $TOKEN" "$URL/api/v1/status" | python3 -c 'import json,sys; print([a for a in json.load(sys.stdin)["assignments"] if a["workload"]=="db"][0]["instance_id"])')"
printf '{"statuses":[{"instance_id":"%s","namespace":"prod","workload":"db","cpu_pct":99,"log_tail":"FORGED BY w2"},{"instance_id":"fake-1","namespace":"prod","workload":"db","log_tail":"ALSO FORGED"}]}' "$IID" > "$TMP_DIR/forged.json"
[ "$(http POST "$URL/api/v1/nodes/w2/heartbeat" "$W2" "$(cat "$TMP_DIR/forged.json")")" = 200 ] || fail "w2 heartbeat"
curl -s -H "Authorization: Bearer $TOKEN" "$URL/api/v1/logs/prod/db" | grep 'FORGED' >/dev/null && fail "forged logs accepted"
curl -s "$URL/metrics" | grep 'desk_ignored_heartbeat_statuses_total 2' >/dev/null || fail "ignored statuses not counted"

echo "==> 6. DESK_TOKEN does not override a saved context's token"
mkdir -p "$TMP_DIR/home/.desk"
printf 'current = "c1"\ncontexts {\n  "c1" {\n    server = "%s"\n    token = "%s"\n  }\n}\n' "$URL" "$TOKEN" > "$TMP_DIR/home/.desk/config.dcf"
HOME="$TMP_DIR/home" DESK_TOKEN="other-cluster-secret" "$DESK" status >/dev/null 2>&1 || fail "context token not used when DESK_TOKEN is set"
HOME="$TMP_DIR/home" DESK_TOKEN="other-cluster-secret" "$DESK" status --server "$URL" >/dev/null 2>&1 && fail "explicit --server must use DESK_TOKEN"
HOME="$TMP_DIR/home" DESK_TOKEN="$TOKEN" "$DESK" status --server "$URL" >/dev/null 2>&1 || fail "explicit --server with DESK_TOKEN"

echo "==> 7. an OCI job that outlives ready_timeout on an agent reports its real exit code"
FAKE_BIN="$TMP_DIR/fakebin"
FAKE_STATE="$TMP_DIR/fakestate"
mkdir -p "$FAKE_BIN" "$FAKE_STATE"
cat > "$FAKE_BIN/podman" <<'SH'
#!/bin/sh
# Fake podman: run --name N ... | inspect --format F IDS... | stop | rm. State: oci-<name> = "true"
# while running, "false <code>" after the test marks it exited.
cmd="$1"; shift
case "$cmd" in
  run)
    name=""; prev=""
    for a in "$@"; do [ "$prev" = "--name" ] && name="$a"; prev="$a"; done
    echo true > "FAKE_STATE/oci-$name"; echo "$name" ;;
  inspect)
    fmt="$2"; shift 2; rc=0
    for id in "$@"; do
      if [ -f "FAKE_STATE/oci-$id" ]; then
        set -- $(cat "FAKE_STATE/oci-$id")
        case "$fmt" in
          *Id*) echo "$id|/$id|$1" ;;
          *) if [ "$1" = true ]; then echo "true|0"; else echo "false|$2"; fi ;;
        esac
      else rc=1; fi
    done
    exit $rc ;;
  stop|rm|kill) : ;;
esac
exit 0
SH
sed -e "s#FAKE_STATE#$FAKE_STATE#g" "$FAKE_BIN/podman" > "$FAKE_BIN/podman.tmp" && mv "$FAKE_BIN/podman.tmp" "$FAKE_BIN/podman"
chmod +x "$FAKE_BIN/podman"
PORT2=17862
URL2="http://127.0.0.1:$PORT2"
"$DESK" server --port "$PORT2" --token "$TOKEN" --state "$TMP_DIR/srv2.db" >"$TMP_DIR/server2.log" 2>&1 &
PIDS="$PIDS $!"
wait_health "$URL2"
( cd "$TMP_DIR" && PATH="$FAKE_BIN:$PATH" exec "$DESK" agent --server "$URL2" --token "$TOKEN" --name j1 --address 127.0.0.1 --cpu 4000 --interval 250 --state "$TMP_DIR/j1.db" ) >"$TMP_DIR/j1.log" 2>&1 &
PIDS="$PIDS $!"; AGENT_DBS="$AGENT_DBS $TMP_DIR/j1.db"
wait_for 20 grep 'joined' "$TMP_DIR/j1.log" || fail "j1 did not join"
cat > "$TMP_DIR/job.dcf" <<'DCF'
name = jobs
workloads = [
  { name = slowfail, namespace = jobs, runtime = oci, image = "localhost/fake:1", mode = job, cmd = ["sh", "-c", "sleep 4; exit 7"], rollout { ready_timeout = 1s } }
]
DCF
"$DESK" apply "$TMP_DIR/job.dcf" --server "$URL2" --token "$TOKEN" >/dev/null || fail "job apply"
wait_for 20 grep 'started desk-jobs-slowfail' "$TMP_DIR/j1.log" || fail "job not started"
for f in "$FAKE_STATE"/oci-*; do echo "false 7" > "$f"; done
wait_for 20 sh -c "'$DESK' status --state '$TMP_DIR/j1.db' | grep 'jobs/slowfail.*failed (exit 7)'" || fail "OCI job not reported as failed (exit 7): $("$DESK" status --state "$TMP_DIR/j1.db")"

echo "==> 8. OIDC-only server: refuses to start without a bootstrap path; bootstrap subject joins and applies"
if python3 -c 'import cryptography' >/dev/null 2>&1; then
  cat > "$TMP_DIR/idp.py" <<'PY'
import base64, http.server, json, sys, time
from cryptography.hazmat.primitives.asymmetric import ed25519
from cryptography.hazmat.primitives import serialization
port, out = int(sys.argv[1]), sys.argv[2]
k = ed25519.Ed25519PrivateKey.generate()
pub = k.public_key().public_bytes(serialization.Encoding.Raw, serialization.PublicFormat.Raw)
b64 = lambda b: base64.urlsafe_b64encode(b).rstrip(b"=").decode()
iss = "http://127.0.0.1:%d" % port
def tok(sub):
    h = b64(json.dumps({"alg": "EdDSA", "kid": "k1", "typ": "JWT"}).encode())
    p = b64(json.dumps({"iss": iss, "sub": sub, "aud": "desk", "exp": int(time.time()) + 3600}).encode())
    return "%s.%s.%s" % (h, p, b64(k.sign(("%s.%s" % (h, p)).encode())))
open(out, "w").write(tok("ops"))
body = json.dumps({"keys": [{"kty": "OKP", "crv": "Ed25519", "x": b64(pub), "kid": "k1", "alg": "EdDSA", "use": "sig"}]}).encode()
class H(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        self.send_response(200); self.send_header("Content-Type", "application/json"); self.send_header("Content-Length", str(len(body))); self.end_headers(); self.wfile.write(body)
    def log_message(self, *a): pass
http.server.HTTPServer(("127.0.0.1", port), H).serve_forever()
PY
  IDP_PORT=17863
  python3 -I "$TMP_DIR/idp.py" "$IDP_PORT" "$TMP_DIR/jwt" >"$TMP_DIR/idp.log" 2>&1 &
  PIDS="$PIDS $!"
  wait_for 10 test -s "$TMP_DIR/jwt" || fail "IdP did not start"
  JWT="$(cat "$TMP_DIR/jwt")"
  OIDC_FLAGS="--oidc-issuer http://127.0.0.1:$IDP_PORT --oidc-jwks-url http://127.0.0.1:$IDP_PORT/jwks --oidc-audience desk"
  PORT3=17864
  URL3="http://127.0.0.1:$PORT3"
  # shellcheck disable=SC2086
  "$DESK" server --port "$PORT3" $OIDC_FLAGS --state "$TMP_DIR/srv3/s.db" >"$TMP_DIR/server3a.log" 2>&1 &
  S3=$!
  if wait_for 5 grep 'bootstrap-subject' "$TMP_DIR/server3a.log"; then
    wait "$S3" 2>/dev/null && fail "the refusing server exited 0"
  else
    kill "$S3" 2>/dev/null || true; wait "$S3" 2>/dev/null || true
    fail "an OIDC-only server without --bootstrap-subject started"
  fi
  # shellcheck disable=SC2086
  "$DESK" server --port "$PORT3" $OIDC_FLAGS --bootstrap-subject ops --state "$TMP_DIR/srv3/s.db" >"$TMP_DIR/server3.log" 2>&1 &
  S3=$!; PIDS="$PIDS $S3"
  wait_health "$URL3"
  grep 'join token' "$TMP_DIR/server3.log" >/dev/null && fail "an OIDC-only server printed a join token"
  "$DESK" agent --server "$URL3" --token "$JWT" --name o1 --address 127.0.0.1 --cpu 4000 --interval 250 --state "$TMP_DIR/o1.db" >"$TMP_DIR/o1.log" 2>&1 &
  PIDS="$PIDS $!"; AGENT_DBS="$AGENT_DBS $TMP_DIR/o1.db"
  wait_for 20 grep 'joined' "$TMP_DIR/o1.log" || fail "the bootstrap subject could not join a node"
  printf 'name = oidc\nrbac {\n  roles = [{ name = a, namespaces = ["*"], permissions = [admin] }]\n  bindings = [{ subject = ops, role = a }]\n}\nworkloads = [ { name = web, namespace = dev, runtime = process, cmd = ["/bin/sleep", "1000"] } ]\n' > "$TMP_DIR/oidc.dcf"
  c="$(http POST "$URL3/api/v1/apply" "$JWT" "$(manifest_json "$TMP_DIR/oidc.dcf")")"
  [ "$c" = 200 ] || fail "bootstrap apply: HTTP $c $(cat "$TMP_DIR/body")"
  wait_for 20 status_has "$URL3" "$JWT" '"status":"running"' || fail "o1 never ran the workload (node credential heartbeats)"
  # After a restart (a revision exists) no bootstrap subject is needed and node credentials stay valid.
  kill "$S3"; wait "$S3" 2>/dev/null || true
  # shellcheck disable=SC2086
  "$DESK" server --port "$PORT3" $OIDC_FLAGS --state "$TMP_DIR/srv3/s.db" >"$TMP_DIR/server3b.log" 2>&1 &
  PIDS="$PIDS $!"
  wait_health "$URL3"
  : > "$TMP_DIR/o1.log"
  sleep 2
  grep 'rejected' "$TMP_DIR/o1.log" >/dev/null && fail "node credential rejected after a restart"
  [ "$(http GET "$URL3/api/v1/status" "$JWT")" = 200 ] || fail "ops lost access after the restart"
else
  echo "    skipped: python3 'cryptography' module not installed"
fi

[ "$FAILED" = 0 ] || { echo "SECURITY SMOKE TEST FAILED" >&2; exit 1; }
echo "SECURITY SMOKE TEST PASSED!"
