#!/usr/bin/env bash
# The control plane's security boundaries: agent registration retries, secret references resolved
# on the server, RBAC before resource expansion, roleless tokens, node credentials and heartbeat
# ownership, exec jobs bound to their creator and node, namespace-scoped listings, client token
# precedence, OCI job exit codes on agents, and OIDC-only clusters.
# Usage: scripts/smoke_security.sh [path/to/desk]   (needs curl and python3; podman is not needed)
# shellcheck source=smoke_lib.sh
. "$(dirname "$0")/smoke_lib.sh" "$@"

free_ports 4
read -r PORT PORT2 IDP_PORT PORT3 <<<"$FREE_PORTS"
URL="http://127.0.0.1:$PORT"
TOKEN="sec-master-token"
STATE="$TMP_DIR/srv"
mkdir -p "$STATE"
status_has() { curl -s -H "Authorization: Bearer $2" "$1/api/v1/status" | grep "$3" >/dev/null; }

echo "==> an agent started before the server keeps retrying registration, then heartbeats"
start_agent "$TMP_DIR/w1.db" "$TMP_DIR/w1.log" --server "$URL" --token "$TOKEN" --name w1 --address 127.0.0.1 --cpu 8000 --interval 250
sleep 2
grep 'failed to join' "$TMP_DIR/w1.log" >/dev/null || fail "agent did not report the failed join"
APP_FEED_KEY="feed-value" start_server "$PORT" "$TMP_DIR/server.log" --token "$TOKEN" --state "$STATE/server.db"
wait_for 20 grep 'joined' "$TMP_DIR/w1.log" || fail "agent never joined after the server started"
wait_for 10 sh -c "curl -s -H 'Authorization: Bearer $TOKEN' $URL/api/v1/nodes | grep '\"w1\"' | grep ready" || fail "w1 not ready"

echo "==> secret references are resolved from desk's store and checked against RBAC"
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
# A subject with no role binding at all.
ROLELESS="$("$DESK" token mint nobody --token "$TOKEN" | tail -n 1)"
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

echo "==> a denied apply writes nothing; a preview (diff) writes nothing"
cp "$TMP_DIR/base.dcf" "$TMP_DIR/evil.dcf"
printf 'resources = [ { kind = postgres, name = evil, namespace = prod, spec { version = "16" } } ]\n' >> "$TMP_DIR/evil.dcf"
c="$(http POST "$URL/api/v1/apply" "$MALLORY" "$(manifest_json "$TMP_DIR/evil.dcf")")"
[ "$c" = 403 ] || fail "mallory apply: HTTP $c"
c="$(http POST "$URL/api/v1/diff" "$RITA" "$(manifest_json "$TMP_DIR/evil.dcf")")"
[ "$c" = 200 ] || fail "rita diff: HTTP $c $(cat "$TMP_DIR/body")"
curl -s -H "Authorization: Bearer $TOKEN" "$URL/api/v1/secrets" | grep 'pg-evil-password' >/dev/null && fail "a denied apply or a diff stored prod/pg-evil-password"

echo "==> roleless tokens can't read, self-grant admin, register nodes or answer node endpoints"
for path in status nodes audit events; do
  c="$(http GET "$URL/api/v1/$path" "$ROLELESS")"
  [ "$c" = 403 ] || fail "roleless GET /api/v1/$path: HTTP $c"
done
cat > "$TMP_DIR/escalate.dcf" <<DCF
name = sec
rbac {
  roles = [{ name = owner, namespaces = ["*"], permissions = [admin] }]
  bindings = [{ subject = nobody, role = owner }]
}
workloads = []
DCF
c="$(http POST "$URL/api/v1/apply" "$ROLELESS" "$(manifest_json "$TMP_DIR/escalate.dcf")")"
[ "$c" = 403 ] || fail "roleless self-grant of admin: HTTP $c"
grep 'RBAC denied' "$TMP_DIR/body" >/dev/null || fail "self-grant refusal message: $(cat "$TMP_DIR/body")"
c="$(http POST "$URL/api/v1/nodes/w1/heartbeat" "$ROLELESS" '{"statuses":[]}')"
[ "$c" = 403 ] || fail "roleless heartbeat: HTTP $c"
c="$(http POST "$URL/api/v1/nodes/register" "$ROLELESS" '{"name":"evil-node"}')"
[ "$c" = 403 ] || fail "roleless node registration: HTTP $c"
c="$(http POST "$URL/api/v1/nodes/w1/exec_result" "$ROLELESS" '{"req_id":"exec-1","exit_code":0,"output":"x"}')"
[ "$c" = 403 ] || fail "roleless exec result: HTTP $c"
"$DESK" nodes --server "$URL" --token "$TOKEN" | grep 'evil-node' >/dev/null && fail "roleless token registered a node"

echo "==> namespace-scoped readers see only their own counts and no revision notes"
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

echo "==> a node credential is scoped to its own node: heartbeats, instances and exec results"
# Registering with the cluster token returns the node's credential, which is not an API token.
c="$(http POST "$URL/api/v1/nodes/register" "$TOKEN" '{"name":"w2","address":"127.0.0.1","cpu_total":4000}')"
[ "$c" = 200 ] || fail "w2 registration: HTTP $c"
W2="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["node_token"])' "$TMP_DIR/body")"
[[ "$W2" == dskn.w2.* ]] || fail "node credential format: $W2"
c="$(http POST "$URL/api/v1/nodes/w2/heartbeat" "$W2" '{"statuses":[]}')"
[ "$c" = 200 ] || fail "w2 heartbeat with its own credential: HTTP $c"
c="$(http POST "$URL/api/v1/nodes/w1/heartbeat" "$W2" '{"statuses":[]}')"
[ "$c" = 403 ] || fail "w2's credential heartbeated as w1: HTTP $c"
for path in status manifest; do
  c="$(http GET "$URL/api/v1/$path" "$W2")"
  [ "$c" = 403 ] || fail "a node credential read /api/v1/$path: HTTP $c"
done
# A node can only report its own instances.
IID="$(curl -s -H "Authorization: Bearer $TOKEN" "$URL/api/v1/status" | python3 -c 'import json,sys; print([a for a in json.load(sys.stdin)["assignments"] if a["workload"]=="db"][0]["instance_id"])')"
printf '{"statuses":[{"instance_id":"%s","namespace":"prod","workload":"db","cpu_pct":99,"log_tail":"FORGED BY w2"},{"instance_id":"fake-1","namespace":"prod","workload":"db","log_tail":"ALSO FORGED"}]}' "$IID" > "$TMP_DIR/forged.json"
[ "$(http POST "$URL/api/v1/nodes/w2/heartbeat" "$W2" "$(cat "$TMP_DIR/forged.json")")" = 200 ] || fail "w2 heartbeat"
curl -s -H "Authorization: Bearer $TOKEN" "$URL/api/v1/logs/prod/db" | grep 'FORGED' >/dev/null && fail "forged logs accepted"
c="$(curl -s -o /dev/null -w '%{http_code}' "$URL/metrics")"
[ "$c" = 401 ] || fail "unauthenticated /metrics returned HTTP $c (expected 401)"
curl -s -H "Authorization: Bearer $TOKEN" "$URL/metrics" | grep 'desk_ignored_heartbeat_statuses_total 2' >/dev/null || fail "ignored statuses not counted"
# Exec jobs are bound to their creator and to the node that runs them (dev/feed runs on w1).
c="$(http POST "$URL/api/v1/exec/dev/feed" "$TOKEN" '{"cmd":["/bin/echo","exec-ok"]}')"
[ "$c" = 200 ] || fail "exec job: HTTP $c $(cat "$TMP_DIR/body")"
REQ_ID="$(sed -e 's/.*"req_id":"\([^"]*\)".*/\1/' "$TMP_DIR/body")"
[[ "$REQ_ID" == exec-* ]] || fail "exec job id: $REQ_ID"
# w2 cannot answer w1's job: a forged result on its own endpoint is ignored, w1's endpoint refuses it ...
c="$(http POST "$URL/api/v1/nodes/w2/exec_result" "$W2" "{\"req_id\":\"$REQ_ID\",\"exit_code\":0,\"output\":\"forged\"}")"
[ "$c" = 200 ] || fail "w2 exec result on its own endpoint: HTTP $c"
grep '"ok":false' "$TMP_DIR/body" >/dev/null || fail "w2's forged exec result was accepted: $(cat "$TMP_DIR/body")"
c="$(http POST "$URL/api/v1/nodes/w1/exec_result" "$W2" "{\"req_id\":\"$REQ_ID\",\"exit_code\":0,\"output\":\"forged\"}")"
[ "$c" = 403 ] || fail "w2 answered on w1's endpoint: HTTP $c"
# ... other subjects cannot read the result, and the creator gets the real output.
c="$(http GET "$URL/api/v1/exec/result/$REQ_ID" "$ROLELESS")"
[ "$c" = 404 ] || fail "another subject read the exec result: HTTP $c"
exec_done() { [ "$(http GET "$URL/api/v1/exec/result/$REQ_ID" "$TOKEN")" = 200 ] && grep '"done":true' "$TMP_DIR/body" >/dev/null; }
wait_for 6 exec_done || fail "exec job never finished: $(cat "$TMP_DIR/body")"
grep 'exec-ok' "$TMP_DIR/body" >/dev/null || fail "exec output: $(cat "$TMP_DIR/body")"
grep 'forged' "$TMP_DIR/body" >/dev/null && fail "forged exec result accepted"

echo "==> DESK_TOKEN does not override a saved context's token"
mkdir -p "$TMP_DIR/home/.desk"
printf 'current = "c1"\ncontexts {\n  "c1" {\n    server = "%s"\n    token = "%s"\n  }\n}\n' "$URL" "$TOKEN" > "$TMP_DIR/home/.desk/config.dcf"
HOME="$TMP_DIR/home" DESK_TOKEN="other-cluster-secret" "$DESK" status >/dev/null 2>&1 || fail "context token not used when DESK_TOKEN is set"
HOME="$TMP_DIR/home" DESK_TOKEN="other-cluster-secret" "$DESK" status --server "$URL" >/dev/null 2>&1 && fail "explicit --server must use DESK_TOKEN"
HOME="$TMP_DIR/home" DESK_TOKEN="$TOKEN" "$DESK" status --server "$URL" >/dev/null 2>&1 || fail "explicit --server with DESK_TOKEN"

echo "==> an OCI job that outlives ready_timeout on an agent reports its real exit code"
install_fake_runtimes
URL2="http://127.0.0.1:$PORT2"
start_server "$PORT2" "$TMP_DIR/server2.log" --token "$TOKEN" --state "$TMP_DIR/srv2.db"
PATH="$FAKE_BIN:$PATH" start_agent "$TMP_DIR/j1.db" "$TMP_DIR/j1.log" --server "$URL2" --token "$TOKEN" --name j1 --address 127.0.0.1 --cpu 4000 --interval 250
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
wait_for 20 sh -c "PATH='$FAKE_BIN:$PATH' '$DESK' status --state '$TMP_DIR/j1.db' | grep 'jobs/slowfail.*failed (exit 7)'" || fail "OCI job not reported as failed (exit 7): $(PATH="$FAKE_BIN:$PATH" "$DESK" status --state "$TMP_DIR/j1.db")"

echo "==> OIDC-only server: refuses to start without a bootstrap path; bootstrap subject joins and applies"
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
  python3 -I "$TMP_DIR/idp.py" "$IDP_PORT" "$TMP_DIR/jwt" >"$TMP_DIR/idp.log" 2>&1 &
  PIDS="$PIDS $!"
  wait_for 10 test -s "$TMP_DIR/jwt" || fail "IdP did not start"
  JWT="$(cat "$TMP_DIR/jwt")"
  OIDC_FLAGS=(--oidc-issuer "http://127.0.0.1:$IDP_PORT" --oidc-jwks-url "http://127.0.0.1:$IDP_PORT/jwks" --oidc-audience desk)
  URL3="http://127.0.0.1:$PORT3"
  "$DESK" server --port "$PORT3" "${OIDC_FLAGS[@]}" --state "$TMP_DIR/srv3/s.db" >"$TMP_DIR/server3a.log" 2>&1 &
  S3=$!
  if wait_for 5 grep 'bootstrap-subject' "$TMP_DIR/server3a.log"; then
    wait "$S3" 2>/dev/null && fail "the refusing server exited 0"
  else
    stop_pid "$S3"
    fail "an OIDC-only server without --bootstrap-subject started"
  fi
  start_server "$PORT3" "$TMP_DIR/server3.log" "${OIDC_FLAGS[@]}" --bootstrap-subject ops --state "$TMP_DIR/srv3/s.db"
  S3=$LAST_PID
  grep 'join token' "$TMP_DIR/server3.log" >/dev/null && fail "an OIDC-only server printed a join token"
  start_agent "$TMP_DIR/o1.db" "$TMP_DIR/o1.log" --server "$URL3" --token "$JWT" --name o1 --address 127.0.0.1 --cpu 4000 --interval 250
  wait_for 20 grep 'joined' "$TMP_DIR/o1.log" || fail "the bootstrap subject could not join a node"
  printf 'name = oidc\nrbac {\n  roles = [{ name = a, namespaces = ["*"], permissions = [admin] }]\n  bindings = [{ subject = ops, role = a }]\n}\nworkloads = [ { name = web, namespace = dev, runtime = process, cmd = ["/bin/sleep", "1000"] } ]\n' > "$TMP_DIR/oidc.dcf"
  c="$(http POST "$URL3/api/v1/apply" "$JWT" "$(manifest_json "$TMP_DIR/oidc.dcf")")"
  [ "$c" = 200 ] || fail "bootstrap apply: HTTP $c $(cat "$TMP_DIR/body")"
  wait_for 20 status_has "$URL3" "$JWT" '"status":"running"' || fail "o1 never ran the workload (node credential heartbeats)"
  # After a restart (a revision exists) no bootstrap subject is needed and node credentials stay valid.
  stop_pid "$S3"
  start_server "$PORT3" "$TMP_DIR/server3b.log" "${OIDC_FLAGS[@]}" --state "$TMP_DIR/srv3/s.db"
  : > "$TMP_DIR/o1.log"
  sleep 2
  grep 'rejected' "$TMP_DIR/o1.log" >/dev/null && fail "node credential rejected after a restart"
  [ "$(http GET "$URL3/api/v1/status" "$JWT")" = 200 ] || fail "ops lost access after the restart"
else
  echo "    skipped: python3 'cryptography' module not installed"
fi

pass "SECURITY SMOKE TEST PASSED!"
