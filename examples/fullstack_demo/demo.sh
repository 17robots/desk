#!/usr/bin/env bash
set -euo pipefail

DEMO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DESK_ROOT="$(cd "$DEMO_DIR/../.." && pwd)"
DAM_ROOT="$(cd "$DESK_ROOT/../dam" && pwd)"

DESK="$DESK_ROOT/build/desk"
DAM="$DAM_ROOT/build/dam"
PROV="$DAM_ROOT/build/dam-provider-podman"

STATE_DIR="$DEMO_DIR/.state"
DAM_DB="$STATE_DIR/dam.db"
DESK_DB="$STATE_DIR/desk.db"

mkdir -p "$STATE_DIR"

ms_now() {
  date +%s%3N
}

time_step() {
  local label="$1"
  shift
  local t0 t1
  t0="$(ms_now)"
  "$@" >/dev/null
  t1="$(ms_now)"
  printf "  [timing] %-40s %4d ms\n" "$label" "$((t1 - t0))"
}

cmd_up() {
  local rel="${1:-v1}"

  echo "==> 1. dam auto-launches dam-provider-podman + builds Dockerfile + provisions network/volume (release=$rel)"
  "$DAM" apply "$DEMO_DIR/infra.dcf" --var "demo_dir=$DEMO_DIR" --var "release=$rel" --state "$DAM_DB"

  echo "==> 2. desk stores encrypted secret & deploys OCI container + process workers"
  "$DESK" secret set api_token "demo-secret-token-42" --ns app --state "$DESK_DB"
  "$DESK" apply "$DEMO_DIR/cluster.dcf" --state "$DESK_DB"

  echo "==> 3. Live status & HTTP check"
  "$DESK" status --state "$DESK_DB"
  echo "curl http://127.0.0.1:18080/hello => $(curl -sf http://127.0.0.1:18080/hello)"
  echo ""
  echo "Try:"
  echo "  curl http://127.0.0.1:18080/hello          # hit container (hit counter persists across updates!)"
  echo "  $DEMO_DIR/demo.sh update v2                # update release via dam + rolling update via desk"
  echo "  $DEMO_DIR/demo.sh ui                       # open interactive k9s-style TUI"
  echo "  $DEMO_DIR/demo.sh down                     # tear everything down cleanly"
}

cmd_update() {
  local rel="${1:-v2}"

  echo "==> 1. dam plan & apply (release=$rel)"
  "$DAM" apply "$DEMO_DIR/infra.dcf" --var "demo_dir=$DEMO_DIR" --var "release=$rel" --state "$DAM_DB"

  echo "==> 2. desk rolling update"
  "$DESK" apply "$DEMO_DIR/cluster.dcf" --state "$DESK_DB"
  echo "curl http://127.0.0.1:18080/after-update => $(curl -sf http://127.0.0.1:18080/after-update)"
}

cmd_ui() {
  exec "$DESK" ui --state "$DESK_DB"
}

cmd_down() {
  echo "==> Tearing down desk workloads & dam infrastructure"
  "$DESK" down --state "$DESK_DB" || true
  "$DAM" destroy "$DEMO_DIR/infra.dcf" --state "$DAM_DB" || true
  rm -rf "$STATE_DIR" "$DEMO_DIR/generated"
  echo "All workloads, container image, volume, network, and demo state removed."
}

cmd_bench() {
  DEV_PID=""
  cleanup_bench() {
    if [[ -n "${DEV_PID:-}" ]]; then
      kill "$DEV_PID" 2>/dev/null || true
      wait "$DEV_PID" 2>/dev/null || true
    fi
    "$DESK" down --state "$DESK_DB" >/dev/null 2>&1 || true
    "$DAM" destroy "$DEMO_DIR/infra.dcf" --state "$DAM_DB" >/dev/null 2>&1 || true
    rm -rf "$STATE_DIR" "$DEMO_DIR/generated"
  }
  trap cleanup_bench EXIT

  echo "=== Binary Footprint ==="
  ls -lh "$DESK" "$DAM" "$PROV" | awk '{printf "  %-42s %s\n", $9, $5}'

  echo ""
  echo "=== End-to-End Lifecycle & Latency Benchmark ==="

  time_step "dam validate infra.dcf" "$DAM" validate "$DEMO_DIR/infra.dcf" --var "demo_dir=$DEMO_DIR"
  time_step "dam graph infra.dcf" "$DAM" graph "$DEMO_DIR/infra.dcf"
  time_step "dam apply v1 (Dockerfile+net+vol+dcf)" "$DAM" apply "$DEMO_DIR/infra.dcf" --var "demo_dir=$DEMO_DIR" --var release=v1 --state "$DAM_DB"
  time_step "dam plan (idempotent, live Podman)" "$DAM" plan "$DEMO_DIR/infra.dcf" --var "demo_dir=$DEMO_DIR" --var release=v1 --state "$DAM_DB"

  "$DESK" secret set api_token "demo-secret-token-42" --ns app --state "$DESK_DB" >/dev/null
  time_step "desk validate cluster.dcf" "$DESK" validate "$DEMO_DIR/cluster.dcf"
  time_step "desk apply v1 (1 OCI + 2 proc + probe)" "$DESK" apply "$DEMO_DIR/cluster.dcf" --state "$DESK_DB"
  time_step "desk diff (idempotent)" "$DESK" diff "$DEMO_DIR/cluster.dcf" --state "$DESK_DB"
  time_step "desk status" "$DESK" status --state "$DESK_DB"
  time_step "desk ui --once" "$DESK" ui --once --state "$DESK_DB"

  echo ""
  echo "=== Live Responses Before & After Rolling Update (Persistent Volume Counter) ==="
  echo "  v1 req 1: $(curl -sf http://127.0.0.1:18080/v1-a)"
  echo "  v1 req 2: $(curl -sf http://127.0.0.1:18080/v1-b)"

  time_step "dam plan v2 (detects update, 0 drift)" "$DAM" plan "$DEMO_DIR/infra.dcf" --var "demo_dir=$DEMO_DIR" --var release=v2 --state "$DAM_DB"
  time_step "dam apply v2 (update app_env.dcf)" "$DAM" apply "$DEMO_DIR/infra.dcf" --var "demo_dir=$DEMO_DIR" --var release=v2 --state "$DAM_DB"
  time_step "desk apply v2 (rolling OCI update)" "$DESK" apply "$DEMO_DIR/cluster.dcf" --state "$DESK_DB"
  echo "  v2 req 3: $(curl -sf http://127.0.0.1:18080/v2-a)"

  time_step "desk rollback (back to v1 OCI)" "$DESK" rollback --state "$DESK_DB"
  echo "  rb req 4: $(curl -sf http://127.0.0.1:18080/after-rollback)"

  echo ""
  echo "=== Live desk dev Reverse Proxy Benchmark (50 HTTP requests) ==="
  "$DESK" dev "$DEMO_DIR/cluster.dcf" --state "$DESK_DB" --port 18088 >"$STATE_DIR/dev.log" 2>&1 &
  DEV_PID=$!
  for _ in $(seq 1 40); do
    if curl -sf http://127.0.0.1:18088/_desk/health >/dev/null 2>&1; then break; fi
    sleep 0.05
  done
  local t0 t1
  t0="$(ms_now)"
  for _ in $(seq 1 50); do
    curl -sf http://127.0.0.1:18088/_desk/health >/dev/null
  done
  t1="$(ms_now)"
  printf "  [timing] 50x GET /_desk/health via desk dev     %4d ms (%.2f ms/req)\n" "$((t1 - t0))" "$(awk "BEGIN{print ($t1-$t0)/50}")"

  t0="$(ms_now)"
  for _ in $(seq 1 20); do
    curl -sf http://127.0.0.1:18088/proxy-check >/dev/null
  done
  t1="$(ms_now)"
  printf "  [timing] 20x proxied requests -> OCI container  %4d ms (%.2f ms/req)\n" "$((t1 - t0))" "$(awk "BEGIN{print ($t1-$t0)/20}")"

  kill "$DEV_PID" 2>/dev/null || true
  wait "$DEV_PID" 2>/dev/null || true
  DEV_PID=""

  echo ""
  echo "=== Teardown ==="
  time_step "desk down (stop OCI + 2 workers)" "$DESK" down --state "$DESK_DB"
  time_step "dam destroy (rm image+net+vol+files)" "$DAM" destroy "$DEMO_DIR/infra.dcf" --state "$DAM_DB"
}

case "${1:-up}" in
  up)     cmd_up "${2:-v1}" ;;
  update) cmd_update "${2:-v2}" ;;
  ui)     cmd_ui ;;
  bench)  cmd_bench ;;
  down)   cmd_down ;;
  *)
    echo "Usage: $0 {up [release]|update <release>|ui|bench|down}"
    exit 1
    ;;
esac
