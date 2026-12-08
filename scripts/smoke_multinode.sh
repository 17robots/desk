#!/usr/bin/env bash
set -euo pipefail

DESK="${1:-./build/desk}"
TMP_DIR="$(mktemp -d /tmp/desk-multinode.XXXXXX)"
SERVER_DB="$TMP_DIR/server.db"
W1_DB="$TMP_DIR/worker1.db"
W2_DB="$TMP_DIR/worker2.db"
TOKEN="desk_smoke_token_phase2"
PORT="17443"
SERVER_URL="http://127.0.0.1:$PORT"
SRV_PID=""
W1_PID=""
W2_PID=""

cleanup() {
  for p in "$W1_PID" "$W2_PID" "$SRV_PID"; do
    if [[ -n "$p" ]]; then
      kill "$p" 2>/dev/null || true
      wait "$p" 2>/dev/null || true
    fi
  done
  "$DESK" down --state "$W1_DB" >/dev/null 2>&1 || true
  "$DESK" down --state "$W2_DB" >/dev/null 2>&1 || true
  rm -rf "$TMP_DIR"
}
trap cleanup EXIT

echo "==> 1. Start desk control plane server on $SERVER_URL"
"$DESK" server --port "$PORT" --token "$TOKEN" --state "$SERVER_DB" >"$TMP_DIR/server.log" 2>&1 &
SRV_PID=$!
for _ in $(seq 1 40); do
  if curl -sf "$SERVER_URL/api/v1/health" >/dev/null 2>&1; then
    break
  fi
  sleep 0.1
done
curl -sf "$SERVER_URL/api/v1/health" | grep '"status":"ok"' >/dev/null

echo "==> 2. Join two worker node agents (worker-1 [tier=web], worker-2 [tier=jobs])"
"$DESK" agent --server "$SERVER_URL" --token "$TOKEN" --name worker-1 --address 127.0.0.1 \
  --labels "tier = web" --cpu 4000 --interval 250 --state "$W1_DB" >"$TMP_DIR/w1.log" 2>&1 &
W1_PID=$!

"$DESK" agent --server "$SERVER_URL" --token "$TOKEN" --name worker-2 --address 127.0.0.1 \
  --labels "tier = jobs" --cpu 4000 --interval 250 --state "$W2_DB" >"$TMP_DIR/w2.log" 2>&1 &
W2_PID=$!

for _ in $(seq 1 40); do
  if "$DESK" nodes --server "$SERVER_URL" --token "$TOKEN" | grep 'worker-1' >/dev/null && \
     "$DESK" nodes --server "$SERVER_URL" --token "$TOKEN" | grep 'worker-2' >/dev/null; then
    break
  fi
  sleep 0.1
done
"$DESK" nodes --server "$SERVER_URL" --token "$TOKEN" | grep 'worker-1.*status=ready' >/dev/null
"$DESK" nodes --server "$SERVER_URL" --token "$TOKEN" | grep 'worker-2.*status=ready' >/dev/null

echo "==> 3. Remote apply multi-workload cluster (spread + label pinning + before_switch hook)"
cat > "$TMP_DIR/cluster.dcf" <<DCF
name = phase2-cluster
provider = local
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
  }
]
DCF

APPLY_OUT="$("$DESK" apply "$TMP_DIR/cluster.dcf" --server "$SERVER_URL" --token "$TOKEN")"
echo "$APPLY_OUT"
echo "$APPLY_OUT" | grep 'app/worker \[replica 0\] -> node worker-1' >/dev/null
echo "$APPLY_OUT" | grep 'app/worker \[replica 1\] -> node worker-2' >/dev/null
echo "$APPLY_OUT" | grep 'app/batch \[replica 0\] -> node worker-2' >/dev/null

echo "==> 4. Verify worker agents reconcile and report healthy=yes to control plane"
for _ in $(seq 1 40); do
  ST="$("$DESK" status --server "$SERVER_URL" --token "$TOKEN")"
  HEALTHY_COUNT="$(echo "$ST" | grep -c 'running  healthy=yes' || true)"
  if [[ "$HEALTHY_COUNT" -eq 3 ]]; then
    break
  fi
  sleep 0.15
done
"$DESK" status --server "$SERVER_URL" --token "$TOKEN"
[[ "$( "$DESK" status --server "$SERVER_URL" --token "$TOKEN" | grep -c 'running  healthy=yes' )" -eq 3 ]]
grep -q 'migrated' "$TMP_DIR/hook.log"

echo "==> 5. Verify cluster DNS service discovery records"
"$DESK" dns --server "$SERVER_URL" --token "$TOKEN" | grep 'worker.app.cluster.local -> 127.0.0.1:' >/dev/null
"$DESK" dns --server "$SERVER_URL" --token "$TOKEN" | grep 'batch.app.cluster.local -> 127.0.0.1:' >/dev/null

echo "==> 6. Remote down drains both worker agents cleanly"
"$DESK" down --server "$SERVER_URL" --token "$TOKEN" | grep 'cleared 3 scheduled assignment' >/dev/null
for _ in $(seq 1 30); do
  if "$DESK" status --state "$W1_DB" | grep 'No managed instances.' >/dev/null && \
     "$DESK" status --state "$W2_DB" | grep 'No managed instances.' >/dev/null; then
    break
  fi
  sleep 0.15
done
"$DESK" status --state "$W1_DB" | grep 'No managed instances.' >/dev/null
"$DESK" status --state "$W2_DB" | grep 'No managed instances.' >/dev/null

http_code() {
  # usage: http_code METHOD PATH TOKEN [BODY]
  local method="$1" path="$2" tok="$3" body="${4:-}"
  if [[ -n "$body" ]]; then
    curl -s -o "$TMP_DIR/http_body" -w '%{http_code}' -X "$method" -H "Authorization: Bearer $tok" \
      -H 'Content-Type: application/json' --data "$body" "$SERVER_URL$path" || true
  else
    curl -s -o "$TMP_DIR/http_body" -w '%{http_code}' -X "$method" -H "Authorization: Bearer $tok" "$SERVER_URL$path" || true
  fi
}

echo "==> 7. Node credentials: agents join with the cluster token, node endpoints reject other tokens"
ROLELESS="$("$DESK" token mint mallory --token "$TOKEN" | tail -n 1)"
[[ "$(http_code POST /api/v1/nodes/worker-1/heartbeat "$ROLELESS" '{"statuses":[]}')" == "403" ]]
[[ "$(http_code POST /api/v1/nodes/register "$ROLELESS" '{"name":"evil-node"}')" == "403" ]]
[[ "$(http_code POST /api/v1/nodes/worker-1/exec_result "$ROLELESS" '{"req_id":"exec-1","exit_code":0,"output":"x"}')" == "403" ]]
"$DESK" nodes --server "$SERVER_URL" --token "$TOKEN" | grep 'evil-node' >/dev/null && { echo "roleless token registered a node"; exit 1; }
# Re-registering with the cluster token returns this node's credential ...
[[ "$(http_code POST /api/v1/nodes/register "$TOKEN" '{"name":"worker-1","address":"127.0.0.1","labels_dcf":"tier = web","cpu_total":4000}')" == "200" ]]
W1_CRED="$(sed -e 's/.*"node_token":"\([^"]*\)".*/\1/' "$TMP_DIR/http_body")"
[[ "$W1_CRED" == dskn.worker-1.* ]]
# ... which works for worker-1's heartbeat only, and is not an API token.
[[ "$(http_code POST /api/v1/nodes/worker-1/heartbeat "$W1_CRED" '{"statuses":[]}')" == "200" ]]
[[ "$(http_code POST /api/v1/nodes/worker-2/heartbeat "$W1_CRED" '{"statuses":[]}')" == "403" ]]
[[ "$(http_code GET /api/v1/status "$W1_CRED")" == "403" ]]
[[ "$(http_code GET /api/v1/manifest "$W1_CRED")" == "403" ]]

echo "==> 8. RBAC: roleless tokens can't read, self-grant admin or wipe namespaces"
[[ "$(http_code GET /api/v1/status "$ROLELESS")" == "403" ]]
[[ "$(http_code GET /api/v1/nodes "$ROLELESS")" == "403" ]]
[[ "$(http_code GET /api/v1/audit "$ROLELESS")" == "403" ]]
[[ "$(http_code GET /api/v1/events "$ROLELESS")" == "403" ]]
cat > "$TMP_DIR/escalate.dcf" <<DCF
name = phase2-cluster
rbac {
  roles = [{ name = owner, namespaces = ["*"], permissions = [admin] }]
  bindings = [{ subject = mallory, role = owner }]
}
workloads = []
DCF
ESC_BODY="$(python3 -c 'import json,sys; print(json.dumps({"manifest_dcf": open(sys.argv[1]).read()}))' "$TMP_DIR/escalate.dcf")"
[[ "$(http_code POST /api/v1/apply "$ROLELESS" "$ESC_BODY")" == "403" ]]
grep 'RBAC denied' "$TMP_DIR/http_body" >/dev/null

echo "==> 9. Re-registration keeps a cordoned node cordoned"
"$DESK" cordon worker-1 --server "$SERVER_URL" --token "$TOKEN" >/dev/null
kill "$W1_PID"; wait "$W1_PID" 2>/dev/null || true
"$DESK" agent --server "$SERVER_URL" --token "$TOKEN" --name worker-1 --address 127.0.0.1 \
  --labels "tier = web" --cpu 4000 --interval 250 --state "$W1_DB" >"$TMP_DIR/w1b.log" 2>&1 &
W1_PID=$!
for _ in $(seq 1 40); do
  grep 'joined' "$TMP_DIR/w1b.log" >/dev/null 2>&1 && break
  sleep 0.1
done
sleep 0.6
"$DESK" nodes --server "$SERVER_URL" --token "$TOKEN" | grep 'worker-1.*status=cordoned' >/dev/null
"$DESK" uncordon worker-1 --server "$SERVER_URL" --token "$TOKEN" >/dev/null
"$DESK" nodes --server "$SERVER_URL" --token "$TOKEN" | grep 'worker-1.*status=ready' >/dev/null

echo "==> 10. Cross-namespace secret refs reach agents; missing secrets block the replica"
"$DESK" secret set db_password s3cr3t-from-prod --ns prod --server "$SERVER_URL" --token "$TOKEN" >/dev/null
cat > "$TMP_DIR/secrets.dcf" <<DCF
name = phase2-cluster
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
"$DESK" apply "$TMP_DIR/secrets.dcf" --server "$SERVER_URL" --token "$TOKEN" >/dev/null
for _ in $(seq 1 60); do
  grep -r 'PW=s3cr3t-from-prod' "$TMP_DIR/logs" >/dev/null 2>&1 && break
  sleep 0.15
done
grep -r 'PW=s3cr3t-from-prod' "$TMP_DIR/logs" >/dev/null
grep "not starting .*broken.*prod/missing_secret" "$TMP_DIR/w1b.log" >/dev/null
grep -r 'should-not-run' "$TMP_DIR/logs" >/dev/null 2>&1 && { echo "replica with a missing secret started"; exit 1; }

echo "==> 11. Exec jobs are bound to their creator and to the node that runs them"
[[ "$(http_code POST /api/v1/exec/app/reader "$TOKEN" '{"cmd":["/bin/echo","exec-ok"]}')" == "200" ]]
REQ_ID="$(sed -e 's/.*"req_id":"\([^"]*\)".*/\1/' "$TMP_DIR/http_body")"
[[ "$REQ_ID" == exec-* ]]
# worker-2 cannot answer worker-1's job (forged result is ignored) ...
W2_CRED="$(curl -s -X POST -H "Authorization: Bearer $TOKEN" --data '{"name":"worker-2","address":"127.0.0.1","labels_dcf":"tier = jobs","cpu_total":4000}' "$SERVER_URL/api/v1/nodes/register" | sed -e 's/.*"node_token":"\([^"]*\)".*/\1/')"
[[ "$(http_code POST /api/v1/nodes/worker-2/exec_result "$W2_CRED" "{\"req_id\":\"$REQ_ID\",\"exit_code\":0,\"output\":\"forged\"}")" == "200" ]]
grep '"ok":false' "$TMP_DIR/http_body" >/dev/null
[[ "$(http_code POST /api/v1/nodes/worker-1/exec_result "$W2_CRED" "{\"req_id\":\"$REQ_ID\",\"exit_code\":0,\"output\":\"forged\"}")" == "403" ]]
# ... other subjects cannot read the result, and the creator gets the real output.
[[ "$(http_code GET "/api/v1/exec/result/$REQ_ID" "$ROLELESS")" == "404" ]]
for _ in $(seq 1 40); do
  [[ "$(http_code GET "/api/v1/exec/result/$REQ_ID" "$TOKEN")" == "200" ]] && grep '"done":true' "$TMP_DIR/http_body" >/dev/null && break
  sleep 0.15
done
grep '"done":true' "$TMP_DIR/http_body" >/dev/null
grep 'exec-ok' "$TMP_DIR/http_body" >/dev/null
grep 'forged' "$TMP_DIR/http_body" >/dev/null && { echo "forged exec result accepted"; exit 1; }
"$DESK" down --server "$SERVER_URL" --token "$TOKEN" >/dev/null

echo "MULTI-NODE SMOKE TEST PASSED!"
