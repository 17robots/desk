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

echo "MULTI-NODE SMOKE TEST PASSED!"
