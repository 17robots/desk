#!/usr/bin/env bash
# The HA control plane: two `desk server` replicas sharing one PostgreSQL store and one agent that
# talks only to the standby. A cron schedule fires exactly once per due minute; a `desk exec` job
# reaches the agent through either replica; when the leader is killed while a cron run and an
# exec job are queued for the (paused) agent, the standby takes over and delivers both, once; and
# the old leader, back as a standby, can scale the workload up and down for that agent.
#
# Postgres comes from DESK_HA_PG_URL when it is set (a server this run may create a database on,
# such as CI's service container; needs psql), else from a throwaway podman container of
# docker.io/library/postgres:16. Each run uses its own database, container name and ports, and
# removes them on exit, also when a check fails.
# Usage: scripts/smoke_ha.sh [path/to/desk]
# shellcheck source=smoke_lib.sh
. "$(dirname "$0")/smoke_lib.sh" "$@"
# Run the EXIT trap (cleanup) when interrupted too.
trap 'exit 130' INT
trap 'exit 143' TERM

RUN_ID="$$_${RANDOM}${RANDOM}"
DB="desk_ha_$RUN_ID"
TOKEN="desk_smoke_token_ha_$RUN_ID"
free_ports 4
read -r PG_PORT S1_PORT S2_PORT PROXY_PORT <<<"$FREE_PORTS"
S1="http://127.0.0.1:$S1_PORT"
S2="http://127.0.0.1:$S2_PORT"
PG_CONTAINER=""
PG_ADMIN_URL=""
AGENT_PID=""

ha_cleanup() {
  # A paused agent would never see the TERM the suite's cleanup sends it.
  if [[ -n "$AGENT_PID" ]]; then kill -CONT "$AGENT_PID" 2>/dev/null || true; fi
  if [[ -n "$PG_CONTAINER" ]]; then
    podman rm -f -t 0 "$PG_CONTAINER" >/dev/null 2>&1 || true
  elif [[ -n "$PG_ADMIN_URL" ]]; then
    psql "$PG_ADMIN_URL" -q -c "DROP DATABASE IF EXISTS \"$DB\" WITH (FORCE)" >/dev/null 2>&1 || true
  fi
}
SMOKE_CLEANUP=ha_cleanup

# sql QUERY: runs QUERY on this run's database and prints the rows (unaligned, no headers).
sql() {
  if [[ -n "$PG_CONTAINER" ]]; then
    podman exec "$PG_CONTAINER" psql -U postgres -d "$DB" -Atq -c "$1"
  else
    psql "$DB_URL" -Atq -c "$1"
  fi
}

echo "==> PostgreSQL (database $DB)"
if [[ -n "${DESK_HA_PG_URL:-}" ]]; then
  PG_ADMIN_URL="$DESK_HA_PG_URL"
  wait_for 30 psql "$PG_ADMIN_URL" -Atq -c 'SELECT 1' || fail "cannot reach DESK_HA_PG_URL"
  psql "$PG_ADMIN_URL" -q -c "CREATE DATABASE \"$DB\"" >/dev/null || fail "cannot create database $DB"
  DB_URL="$(python3 -I -c 'import sys, urllib.parse as u; p = u.urlsplit(sys.argv[1]); print(u.urlunsplit(p._replace(path="/" + sys.argv[2])))' "$PG_ADMIN_URL" "$DB")"
else
  command -v podman >/dev/null || fail "set DESK_HA_PG_URL or install podman"
  PG_CONTAINER="desk-ha-smoke-$RUN_ID"
  podman run -d --rm --name "$PG_CONTAINER" -e POSTGRES_PASSWORD=desk -p "127.0.0.1:$PG_PORT:5432" \
    --tmpfs /var/lib/postgresql/data docker.io/library/postgres:16 >/dev/null || fail "cannot start postgres"
  # Over TCP: the server the image runs while it initializes only listens on its Unix socket.
  wait_for 60 podman exec "$PG_CONTAINER" pg_isready -q -h 127.0.0.1 -U postgres || fail "postgres did not come up"
  podman exec "$PG_CONTAINER" psql -U postgres -q -c "CREATE DATABASE \"$DB\"" >/dev/null || fail "cannot create database $DB"
  DB_URL="postgres://postgres:desk@127.0.0.1:$PG_PORT/$DB"
fi

echo "==> two desk servers on it (the first is the leader) and an agent on the standby"
# Replicas share the master key, so each can decrypt secrets and check node credentials.
export DESK_MASTER_KEY
DESK_MASTER_KEY="$(python3 -I -c 'import secrets; print(secrets.token_hex(32))')"
# S1 reaches Postgres through a TCP proxy this script can stop, to cut S1 off from it.
cat > "$TMP_DIR/pg_proxy.py" <<'PY'
import socket, sys, threading
listen_port, host, port = int(sys.argv[1]), sys.argv[2], int(sys.argv[3])
def pump(src, dst):
    try:
        while True:
            data = src.recv(65536)
            if not data:
                break
            dst.sendall(data)
    except OSError:
        pass
    for s in (src, dst):
        try:
            s.shutdown(socket.SHUT_RDWR)
        except OSError:
            pass
srv = socket.socket()
srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
srv.bind(("127.0.0.1", listen_port))
srv.listen(64)
while True:
    client, _ = srv.accept()
    try:
        upstream = socket.create_connection((host, port))
    except OSError:
        client.close()
        continue
    threading.Thread(target=pump, args=(client, upstream), daemon=True).start()
    threading.Thread(target=pump, args=(upstream, client), daemon=True).start()
PY
read -r PG_HOST PG_HOST_PORT S1_DB_URL < <(python3 -I -c 'import sys, urllib.parse as u; p = u.urlsplit(sys.argv[1]); print(p.hostname, p.port or 5432, u.urlunsplit(p._replace(netloc=p.netloc.rsplit("@", 1)[0] + "@127.0.0.1:" + sys.argv[2] if "@" in p.netloc else "127.0.0.1:" + sys.argv[2])))' "$DB_URL" "$PROXY_PORT")
PROXY_PID=""
start_proxy() {
  python3 -I "$TMP_DIR/pg_proxy.py" "$PROXY_PORT" "$PG_HOST" "$PG_HOST_PORT" &
  PROXY_PID=$!
  PIDS="$PIDS $PROXY_PID"
  wait_for 5 python3 -I -c 'import socket, sys; socket.create_connection(("127.0.0.1", int(sys.argv[1]))).close()' "$PROXY_PORT" || fail "the Postgres proxy did not start"
}
stop_proxy() { kill "$PROXY_PID" 2>/dev/null || true; wait "$PROXY_PID" 2>/dev/null || true; }
start_proxy

start_s1() {
  start_server "$S1_PORT" "$TMP_DIR/s1.log" --token "$TOKEN" --node-ttl 60 --state "$TMP_DIR/s1.db" --pg-url "$S1_DB_URL"
  S1_PID=$LAST_PID
}
role_of() { curl -sf "$1/api/v1/health" | grep -o '"ha_role":"[a-z]*"' | cut -d'"' -f4; }
start_s1
wait_for 10 out_has '^leader$' role_of "$S1" || fail "the first server did not become leader"
start_server "$S2_PORT" "$TMP_DIR/s2.log" --token "$TOKEN" --node-ttl 60 --state "$TMP_DIR/s2.db" --pg-url "$DB_URL"
wait_for 10 out_has '^standby$' role_of "$S2" || fail "the second server is not a standby: $(role_of "$S2")"
start_agent "$TMP_DIR/agent.db" "$TMP_DIR/agent.log" --server "$S2" --token "$TOKEN" --name ha-w1 \
  --address 127.0.0.1 --cpu 4000 --interval 250
AGENT_PID=$LAST_PID
# cli URL ARGS...: a desk command against one replica (flags go last, so never use it with `--`).
cli() { local url="$1"; shift; "$DESK" "$@" --server "$url" --token "$TOKEN"; }
wait_for 10 out_has 'ha-w1.*status=ready' cli "$S1" nodes || fail "the leader does not see the node that joined the standby: $(cli "$S1" nodes)"

echo "==> apply on the leader; the agent on the standby runs the workload"
cat > "$TMP_DIR/cluster.dcf" <<DCF
name = ha-smoke
workloads = [
  {
    name = app
    runtime = process
    cmd = [/bin/sh, "-c", "sleep 600"]
    schedules = [{ name = tick, cron = "* * * * *", cmd = [/bin/sh, "-c", "date -u +%H:%M >> $TMP_DIR/cron.log"] }]
  }
]
DCF
cli "$S1" apply "$TMP_DIR/cluster.dcf" | grep 'default/app \[replica 0\] -> node ha-w1' >/dev/null || fail "apply"
wait_for 15 out_has 'running  healthy=yes' cli "$S1" status || fail "the leader never saw the replica healthy: $(cli "$S1" status)"

echo "==> the schedule fires while the agent talks to the standby"
# The minute of the apply is due at once (see docs/workloads.md).
cron_lines() { if [[ -f "$TMP_DIR/cron.log" ]]; then wc -l < "$TMP_DIR/cron.log"; else echo 0; fi; }
cron_more_than() { [[ "$(cron_lines)" -gt "$1" ]]; }
wait_for 20 cron_more_than 0 || fail "the schedule did not fire: $(sql 'SELECT * FROM desk_schedule_runs')"

echo "==> desk exec reaches the agent through either replica"
remote_exec() { "$DESK" exec app --server "$1" --token "$TOKEN" -- /bin/echo "$2"; }
[[ "$(remote_exec "$S1" via-leader)" == via-leader ]] || fail "exec through the leader"
[[ "$(remote_exec "$S2" via-standby)" == via-standby ]] || fail "exec through the standby"

echo "==> kill the leader while a cron run and an exec job wait for the paused agent"
# Pause in the second half of a minute, so the next due run is claimed while the agent is away.
until (( 10#$(date -u +%S) >= 40 )); do sleep 0.5; done
before="$(cron_lines)"
kill -STOP "$AGENT_PID"
c="$(http POST "$S1/api/v1/exec/default/app" "$TOKEN" "{\"cmd\":[\"/bin/sh\",\"-c\",\"echo queued-exec >> $TMP_DIR/exec.log; echo ran-once\"]}")"
[[ "$c" == 200 ]] || fail "queue an exec job on the leader: HTTP $c $(cat "$TMP_DIR/body")"
REQ_ID="$(python3 -I -c 'import json,sys; print(json.load(open(sys.argv[1]))["req_id"])' "$TMP_DIR/body")"
queued_cron() { [[ "$(sql "SELECT count(*) FROM desk_node_jobs WHERE cron_run > 0 AND state = 'queued'")" == 1 ]]; }
wait_for 75 queued_cron || fail "the leader did not queue the next run: $(sql 'SELECT req_id, state FROM desk_node_jobs')"
[[ "$(sql "SELECT state FROM desk_node_jobs WHERE req_id = '$REQ_ID'")" == queued ]] || fail "the exec job is not queued"
kill -KILL "$S1_PID"
wait "$S1_PID" 2>/dev/null || true
wait_for 15 out_has '^leader$' role_of "$S2" || fail "the standby did not take over"
kill -CONT "$AGENT_PID"

echo "==> the new leader delivers both, once"
exec_done() { [[ "$(http GET "$S2/api/v1/exec/result/$REQ_ID" "$TOKEN")" == 200 ]] && grep '"done":true' "$TMP_DIR/body" >/dev/null; }
wait_for 20 exec_done || fail "the queued exec job never finished: $(cat "$TMP_DIR/body")"
grep 'ran-once' "$TMP_DIR/body" >/dev/null || fail "exec output: $(cat "$TMP_DIR/body")"
wait_for 20 cron_more_than "$before" || fail "the queued cron run was lost: $(sql 'SELECT * FROM desk_node_jobs')"

echo "==> the old leader comes back as a standby; scaling through it reaches the agent on the other"
after_failover="$(cron_lines)"
start_s1
wait_for 10 out_has '^standby$' role_of "$S1" || fail "the restarted server is not a standby: $(role_of "$S1")"
agent_replicas() { [[ "$("$DESK" status --state "$TMP_DIR/agent.db" | grep -c 'default/app.*running')" == "$1" ]]; }
cli "$S1" scale app 2 >/dev/null || fail "scale up through the standby"
wait_for 15 agent_replicas 2 || fail "the agent did not start the second replica: $("$DESK" status --state "$TMP_DIR/agent.db")"
cli "$S1" scale app 1 >/dev/null || fail "scale down through the standby"
wait_for 15 agent_replicas 1 || fail "the agent did not stop the removed replica: $("$DESK" status --state "$TMP_DIR/agent.db")"

echo "==> concurrent scales through both replicas: each is applied whole or refused, leaving no trace"
shared_app() { sql "SELECT count(*) FROM desk_assignments WHERE namespace = 'default' AND workload = 'app'"; }
shared_rev_replicas() { sql "SELECT coalesce(substring(v from 'replicas *= *([0-9]+)'), '1') FROM desk_ha_kv WHERE k = 'active_revision'"; }
replica_app() { [[ "$(cli "$1" status | grep -c 'default/app')" == "$2" ]]; }
# notes URL NOTE: how many revisions in a replica's own history carry NOTE.
notes() {
  [[ "$(http GET "$1/api/v1/history" "$TOKEN")" == 200 ]] || fail "history of $1: $(cat "$TMP_DIR/body")"
  python3 -I -c 'import json,sys; print(sum(r["note"] == sys.argv[2] for r in json.load(open(sys.argv[1]))["revisions"]))' "$TMP_DIR/body" "$2"
}
# S1 always scales to 3 and S2 to 2, values neither used before: each replica's history must hold
# exactly one such revision per scale it applied, and none for one it was refused.
[[ "$(notes "$S1" 'scale default/app -> 3')" == 0 && "$(notes "$S2" 'scale default/app -> 2')" == 0 ]] || fail "race notes already in use"
shared_revs_before="$(sql 'SELECT count(*) FROM desk_revisions')"
won1=0; won2=0; refused=0; rounds=0
while (( rounds < 6 || (refused == 0 && rounds < 10) )); do
  rounds=$((rounds + 1))
  cli "$S1" scale app 3 >"$TMP_DIR/race1.$rounds" 2>&1 & r1=$!
  cli "$S2" scale app 2 >"$TMP_DIR/race2.$rounds" 2>&1 & r2=$!
  if wait "$r1"; then won1=$((won1 + 1)); else grep -q 'retry' "$TMP_DIR/race1.$rounds" || fail "scale through S1: $(cat "$TMP_DIR/race1.$rounds")"; refused=$((refused + 1)); fi
  if wait "$r2"; then won2=$((won2 + 1)); else grep -q 'retry' "$TMP_DIR/race2.$rounds" || fail "scale through S2: $(cat "$TMP_DIR/race2.$rounds")"; refused=$((refused + 1)); fi
  want="$(shared_rev_replicas)"
  [[ "$(shared_app)" == "$want" ]] || fail "round $rounds: $(shared_app) shared assignments for a revision of $want replicas"
done
applied=$((won1 + won2))
[[ "$applied" -gt 0 ]] || fail "no concurrent scale was applied"
[[ "$refused" -gt 0 ]] || fail "no scale was refused in $rounds rounds, so the refusal path went unchecked"
[[ "$(notes "$S1" 'scale default/app -> 3')" == "$won1" ]] || fail "S1 applied $won1 scales but its history holds $(notes "$S1" 'scale default/app -> 3')"
[[ "$(notes "$S2" 'scale default/app -> 2')" == "$won2" ]] || fail "S2 applied $won2 scales but its history holds $(notes "$S2" 'scale default/app -> 2')"
[[ "$(sql 'SELECT count(*) FROM desk_revisions')" == $((shared_revs_before + applied)) ]] || fail "$applied scales applied, but $(( $(sql 'SELECT count(*) FROM desk_revisions') - shared_revs_before )) shared revisions"
want="$(shared_rev_replicas)"
wait_for 10 replica_app "$S1" "$want" || fail "S1 shows $(cli "$S1" status | grep -c 'default/app') replicas, not $want"
wait_for 10 replica_app "$S2" "$want" || fail "S2 shows $(cli "$S2" status | grep -c 'default/app') replicas, not $want"
wait_for 15 agent_replicas "$want" || fail "the agent runs $("$DESK" status --state "$TMP_DIR/agent.db" | grep -c 'default/app.*running') replicas, not $want"
echo "    $applied of $((rounds * 2)) scales applied, $refused refused without a trace; both replicas and the agent agree on $want"
cli "$S2" scale app 1 >/dev/null || fail "scale back down"
wait_for 15 agent_replicas 1 || fail "the agent did not go back to one replica"

echo "==> a custom resource and a volume applied through one replica show on the other"
cat "$TMP_DIR/cluster.dcf" > "$TMP_DIR/cluster2.dcf"
cat >> "$TMP_DIR/cluster2.dcf" <<DCF
resources = [{ kind = postgres, name = db, spec { runtime = process, cmd = [/bin/sh, "-c", "echo ha-log-marker; sleep 600"] } }]
volumes {
  data {
    driver = local
    size = 1GiB
  }
}
DCF
cli "$S1" apply "$TMP_DIR/cluster2.dcf" >"$TMP_DIR/apply2.out" 2>&1 || fail "apply with a resource and a volume: $(cat "$TMP_DIR/apply2.out")"
# get_has URL PATH TEXT: GET PATH on a replica answers 200 with TEXT in its body.
get_has() { [[ "$(http GET "$1$2" "$TOKEN")" == 200 ]] && grep -F -- "$3" "$TMP_DIR/body" >/dev/null; }
wait_for 10 get_has "$S2" /api/v1/resources '"name":"db"' || fail "S2 does not list the custom resource: $(cat "$TMP_DIR/body")"
wait_for 10 get_has "$S2" /api/v1/secrets '"name":"pg-db-password"' || fail "S2 does not have the operator's secret: $(cat "$TMP_DIR/body")"
wait_for 10 get_has "$S2" /api/v1/volumes '"size_bytes":1073741824' || fail "S2 does not list the volume: $(cat "$TMP_DIR/body")"
[[ "$(http POST "$S2/api/v1/volumes/expand" "$TOKEN" '{"namespace":"default","name":"data","size_bytes":2147483648}')" == 200 ]] || fail "expand through S2: $(cat "$TMP_DIR/body")"
wait_for 10 get_has "$S1" /api/v1/volumes '"size_bytes":2147483648' || fail "S1 does not see the expansion made through S2: $(cat "$TMP_DIR/body")"
wait_for 15 out_has 'default/pg-db.*running' "$DESK" status --state "$TMP_DIR/agent.db" || fail "the agent does not run the resource's workload"
# A volume record written with a timestamp long past (a fence stamped before a slow CSI call) still
# reaches both replicas: they pull records in the order they were written.
sql "UPDATE desk_volumes SET attached_node = 'ha-ghost', phase = 'bound', generation = generation + 1, updated_at = 1, seq = nextval('desk_volumes_seq') WHERE name = 'data'" >/dev/null
for url in "$S1" "$S2"; do
  wait_for 10 get_has "$url" /api/v1/volumes '"attached_node":"ha-ghost"' || fail "$url missed a volume record stamped in the past: $(cat "$TMP_DIR/body")"
done
gen="$(sql "SELECT generation FROM desk_volumes WHERE name = 'data'")"
[[ "$(http POST "$S1/api/v1/volumes/detach" "$TOKEN" '{"namespace":"default","name":"data"}')" == 200 ]] || fail "detach through S1: $(cat "$TMP_DIR/body")"
[[ "$(sql "SELECT generation, attached_node FROM desk_volumes WHERE name = 'data'")" == "$((gen + 2))|" ]] || fail "the detach is not claimed and settled in the next two generations: $(sql "SELECT generation, attached_node FROM desk_volumes WHERE name = 'data'")"
wait_for 10 get_has "$S2" /api/v1/volumes '"phase":"available"' || fail "S2 does not see the detach made through S1: $(cat "$TMP_DIR/body")"

echo "==> secrets an operator returned are kept when the apply they came with is refused"
# The operator's workload asks for more CPU than any node has, so the apply cannot be scheduled.
cat > "$TMP_DIR/vault_operator.py" <<'PY'
import http.server, json, sys

class Handler(http.server.BaseHTTPRequestHandler):
    def reply(self, code, body, ctype):
        self.send_response(code)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        self.reply(200, b"size: u16 = 1\n", "text/plain") if self.path == "/schema" else self.reply(404, b"", "text/plain")

    def do_POST(self):
        req = json.loads(self.rfile.read(int(self.headers.get("Content-Length", "0"))) or b"{}")
        wl = 'name = "vault-%s"\nruntime = process\ncmd = [/bin/sh, "-c", "sleep 600"]\nresources { cpu_millicores = 64000 }\n' % req.get("name", "x")
        out = {"phase": "Ready", "workloads": [wl], "secrets": [{"name": "vault-%s-token" % req.get("name", "x"), "value": "issued-by-the-operator"}]}
        self.reply(200, json.dumps(out).encode(), "application/json")

    def log_message(self, *args):
        pass

http.server.HTTPServer(("127.0.0.1", int(sys.argv[1])), Handler).serve_forever()
PY
free_ports 1
OP_PORT="$FREE_PORTS"
python3 -I "$TMP_DIR/vault_operator.py" "$OP_PORT" &
PIDS="$PIDS $!"
wait_for 5 curl -sf "http://127.0.0.1:$OP_PORT/schema" >/dev/null || fail "the operator did not start"
"$DESK" operator register vault "http://127.0.0.1:$OP_PORT" --state "$TMP_DIR/s1.db" >/dev/null || fail "register the operator on S1"
cat "$TMP_DIR/cluster2.dcf" > "$TMP_DIR/cluster3.dcf"
sed -i 's/^resources = \[/resources = [{ kind = vault, name = kv, spec { size = 2 } }, /' "$TMP_DIR/cluster3.dcf"
grep -q 'kind = vault' "$TMP_DIR/cluster3.dcf" || fail "cluster3.dcf has no vault resource"
revs_before="$(sql 'SELECT count(*) FROM desk_revisions')"
if cli "$S1" apply "$TMP_DIR/cluster3.dcf" >"$TMP_DIR/apply3.out" 2>&1; then fail "an apply that cannot be scheduled went through: $(cat "$TMP_DIR/apply3.out")"; fi
[[ "$(sql 'SELECT count(*) FROM desk_revisions')" == "$revs_before" ]] || fail "the refused apply left a revision"
get_has "$S1" /api/v1/secrets '"name":"vault-kv-token"' || fail "S1 dropped the secret the operator returned: $(cat "$TMP_DIR/body") (apply: $(cat "$TMP_DIR/apply3.out"))"
wait_for 10 get_has "$S2" /api/v1/secrets '"name":"vault-kv-token"' || fail "S2 does not have the operator's secret: $(cat "$TMP_DIR/body")"
get_has "$S1" /api/v1/resources '"name":"kv"' && fail "the refused apply left its custom resource"

echo "==> events, the audit log, logs and live metrics read the same through either replica"
# The agent reports to S2 only; S1 serves its logs and metrics from Postgres.
wait_for 20 get_has "$S1" /api/v1/logs/default/pg-db 'ha-log-marker' || fail "S1 does not serve the log tail the agent sent to S2: $(cat "$TMP_DIR/body")"
wait_for 20 get_has "$S2" /api/v1/logs/default/pg-db 'ha-log-marker' || fail "S2 does not serve the agent's log tail: $(cat "$TMP_DIR/body")"
metrics_has() { curl -sf "$1/metrics" | grep -F 'desk_instance_memory_mib{namespace="default",workload="pg-db"' >/dev/null; }
wait_for 20 metrics_has "$S1" || fail "S1 has no live metrics of the agent that reports to S2"
wait_for 20 metrics_has "$S2" || fail "S2 has no live metrics of its agent"
# Events recorded by each replica (S1 applied the resource, S2 scaled during the race).
for url in "$S1" "$S2"; do
  wait_for 10 get_has "$url" /api/v1/events '"kind":"resource"' || fail "$url does not show the resource event recorded on S1: $(cat "$TMP_DIR/body")"
  wait_for 10 get_has "$url" /api/v1/events '"message":"scale default/app -> 1"' || fail "$url does not show the scale event recorded on S2: $(cat "$TMP_DIR/body")"
  # Audit entries of S1 (the apply) and of S2 (the volume expansion), on one verified chain.
  wait_for 10 get_has "$url" /api/v1/audit '"action":"apply"' || fail "$url does not show S1's apply in the audit log: $(cat "$TMP_DIR/body")"
  wait_for 10 get_has "$url" /api/v1/audit '"action":"volume_expand"' || fail "$url does not show S2's volume expansion in the audit log: $(cat "$TMP_DIR/body")"
  get_has "$url" /api/v1/audit/verify '"ok":true' || fail "$url: the shared audit chain does not verify: $(cat "$TMP_DIR/body")"
done
# An entry as a v0.24 replica appended it (segment 0, chained on its own view of the log) is
# verified as a legacy segment of its own, apart from the chain this version appends to.
sql "INSERT INTO desk_audit_log (subject, action, target, outcome, detail, created_at, prev_hash, entry_hash) VALUES ('v0.24', 'apply', 'c', 'ok', '', 1, 'forked', 'forked')" >/dev/null
get_has "$S2" /api/v1/audit/verify '"ok":true' || fail "a legacy entry fails the shared chain: $(cat "$TMP_DIR/body")"
grep -F '"legacy":{"ok":false' "$TMP_DIR/body" >/dev/null || fail "the forked legacy entry is not reported: $(cat "$TMP_DIR/body")"
[[ "$(sql "SELECT count(*) FROM desk_replicas")" == 2 ]] || fail "the two replicas do not hold one origin each: $(sql 'SELECT * FROM desk_replicas')"
[[ "$(sql "SELECT count(DISTINCT origin) FROM desk_audit_log WHERE segment = 1")" == 2 ]] || fail "the shared chain does not hold both replicas' entries: $(sql 'SELECT origin, count(*) FROM desk_audit_log GROUP BY origin')"
echo "==> a token revoked through one replica is refused by the other, whatever its timestamp"
mint() { "$DESK" token mint "$1" --token "$TOKEN" | tail -n 1; }
status_of() { http GET "$1/api/v1/nodes" "$2"; }
refused() { [[ "$(status_of "$1" "$2")" == 401 ]]; }
T1="$(mint ha-revoke-1)"
T2="$(mint ha-revoke-2)"
for t in "$T1" "$T2"; do [[ "$(status_of "$S2" "$t")" != 401 ]] || fail "S2 refuses a fresh token: $(cat "$TMP_DIR/body")"; done
cli "$S1" token revoke "$(cut -d. -f4 <<<"$T1")" --reason smoke >/dev/null || fail "revoke a token through S1"
wait_for 5 refused "$S2" "$T1" || fail "S2 accepts the token revoked through S1"
# Backdated: the row as a replica whose clock is far behind, or whose commit came long after it
# took the time, writes it.
sql "UPDATE desk_revoked_tokens SET revoked_at = 1" >/dev/null
refused "$S2" "$T1" || fail "S2 accepts the revoked token once its row is backdated"
sql "INSERT INTO desk_revoked_tokens (jti, revoked_by, reason, revoked_at, seq) SELECT '$(cut -d. -f4 <<<"$T2")', 'smoke', 'skewed', 1, nextval('desk_revoked_tokens_seq')" >/dev/null
wait_for 5 refused "$S2" "$T2" || fail "S2 accepts a token whose revocation is stamped at t=1"
# Each replica keeps its own copy of the revocation (it is refused even when Postgres cannot be
# asked): with the shared rows gone, only a revocation both replicas pulled still refuses them.
sleep 3
sql "DELETE FROM desk_revoked_tokens" >/dev/null
for url in "$S1" "$S2"; do
  for t in "$T1" "$T2"; do refused "$url" "$t" || fail "$url did not pull a revocation (HTTP $(status_of "$url" "$t"))"; done
done

echo "==> a replica restarted at once takes its origin back and copies at once"
replicas_before="$(sql 'SELECT count(*) FROM desk_replicas')"
kill -KILL "$S1_PID"
wait "$S1_PID" 2>/dev/null || true
start_s1
cli "$S1" token revoke fast-restart-marker --reason fast-restart >/dev/null || fail "revoke through the restarted S1"
copied_marker() { [[ "$(sql "SELECT count(*) FROM desk_audit_log WHERE action = 'token_revoke' AND target = 'fast-restart-marker'")" == 1 ]]; }
wait_for 10 copied_marker || fail "the restarted S1 does not copy its audit entries: $(sql 'SELECT origin, nonce, seen_at, holder FROM desk_replicas')"
[[ "$(sql 'SELECT count(*) FROM desk_replicas')" == "$replicas_before" ]] || fail "the restarted S1 took a new origin: $(sql 'SELECT origin, holder FROM desk_replicas')"
get_has "$S1" /api/v1/audit/verify '"ok":true' || fail "the shared audit chain does not verify after the restart: $(cat "$TMP_DIR/body")"

echo "==> a token revoked while S1 cannot reach Postgres is queued, then refused by S2"
T3="$(mint ha-revoke-3)"
[[ "$(status_of "$S2" "$T3")" != 401 ]] || fail "S2 refuses a fresh token"
stop_proxy
c="$(http POST "$S1/api/v1/tokens/revoke" "$TOKEN" "{\"jti\":\"$(cut -d. -f4 <<<"$T3")\",\"reason\":\"pg-down\"}")"
if [[ "$c" != 202 ]] || ! grep -F '"shared":false' "$TMP_DIR/body" >/dev/null; then
  fail "a revocation S1 could not share answered HTTP $c: $(cat "$TMP_DIR/body")"
fi
refused "$S1" "$T3" || fail "S1 does not refuse the token it revoked"
outbox_depth() { curl -sf "$S1/metrics" | grep -E "^desk_ha_outbox_depth $1\$" >/dev/null; }
outbox_depth 1 || fail "S1 does not report the queued revocation: $(curl -sf "$S1/metrics" | grep outbox)"
start_proxy
wait_for 30 refused "$S2" "$T3" || fail "S2 never received the revocation S1 queued (HTTP $(status_of "$S2" "$T3"))"
wait_for 5 outbox_depth 0 || fail "S1 still reports queued writes: $(curl -sf "$S1/metrics" | grep outbox)"

echo "==> a secret S1 queued while cut off does not overwrite the newer one S2 set meanwhile"
stop_proxy
c="$(http POST "$S1/api/v1/secrets" "$TOKEN" '{"namespace":"default","name":"ha-race","value":"from-s1"}')"
[[ "$c" == 202 ]] || fail "a secret S1 could not share answered HTTP $c: $(cat "$TMP_DIR/body")"
c="$(http POST "$S2/api/v1/secrets" "$TOKEN" '{"namespace":"default","name":"ha-race","value":"from-s2"}')"
[[ "$c" == 200 ]] || fail "S2 could not set the secret: HTTP $c: $(cat "$TMP_DIR/body")"
newer="$(sql "SELECT seq || '|' || ciphertext FROM desk_secrets WHERE namespace = 'default' AND name = 'ha-race'")"
start_proxy
wait_for 30 outbox_depth 0 || fail "S1 never settled its queued secret: $(curl -sf "$S1/metrics" | grep outbox)"
[[ "$(sql "SELECT seq || '|' || ciphertext FROM desk_secrets WHERE namespace = 'default' AND name = 'ha-race'")" == "$newer" ]] || fail "S1's older queued value overwrote S2's newer one"
wait_for 10 get_has "$S1" /api/v1/events '"kind":"secret_write_superseded"' || fail "S1 does not report the superseded write: $(cat "$TMP_DIR/body")"

echo "==> the new leader fires the next minute's run too"
wait_for 75 cron_more_than "$after_failover" || fail "no run after the failover: $(sql 'SELECT * FROM desk_schedule_runs')"
sleep 3

echo "==> nothing was lost or run twice"
[[ "$(grep -c queued-exec "$TMP_DIR/exec.log")" == 1 ]] || fail "the queued exec job ran $(grep -c queued-exec "$TMP_DIR/exec.log") times"
runs="$(sql "SELECT count(*) FROM desk_schedule_runs")"
ok_runs="$(sql "SELECT count(*) FROM desk_schedule_runs WHERE ran_at > 1 AND exit_code = 0")"
span="$(sql "SELECT (max(due_at) - min(due_at)) / 60 + 1 FROM desk_schedule_runs")"
[[ "$ok_runs" == "$runs" ]] || fail "not every run finished ok: $(sql 'SELECT * FROM desk_schedule_runs')"
[[ "$runs" == "$span" ]] || fail "$runs runs over $span due minutes: $(sql 'SELECT due_at FROM desk_schedule_runs ORDER BY due_at')"
[[ "$(cron_lines)" == "$runs" ]] || fail "the agent ran $(cron_lines) cron commands for $runs due minutes: $(cat "$TMP_DIR/cron.log")"
# cron.log holds the wall-clock minute each command ran, not its due minute: the run that waited
# for the paused agent can run in the same minute as the next one. Once per due minute is proven
# above: one row per due minute (unique index), every row closed ok by its node exactly once, and
# as many commands run as rows.
[[ "$(sql "SELECT count(*) FROM desk_node_jobs WHERE state <> 'done'")" == 0 ]] || fail "jobs left over: $(sql 'SELECT req_id, state FROM desk_node_jobs')"

pass "HA SMOKE TEST PASSED! ($runs cron runs over $span minutes, leader failover)"
