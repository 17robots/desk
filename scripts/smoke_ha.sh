#!/usr/bin/env bash
# The HA control plane: two `desk server` replicas sharing one PostgreSQL store and one agent that
# talks only to the standby. A cron schedule fires exactly once per due minute; a `desk exec` job
# reaches the agent through either replica; when the leader is killed while a cron run and an
# exec job are queued for the (paused) agent, the standby takes over and delivers both, once; and
# the old leader, back as a standby, can scale the workload up and down for that agent. A publish
# and a volume claim whose COMMIT reply the Postgres proxy drops are each kept when the COMMIT
# landed, refused when it did not, and answered 503 when Postgres cannot be asked afterwards; operator
# registrations are shared through either replica. A drain whose publish is lost touches no disk a
# running replica uses, and a placement waiting for its volume says so; one that lands moves the
# volumes after its publish. A session with no application_name that holds or asks for desk's
# advisory locks (an older desk server) is found by the running replicas and keeps a new one from
# starting, one that only ran BEGIN, ROLLBACK or a SELECT does not, and neither can write.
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
# Allow the temporary CSI plugin created below inside $TMP_DIR.
export DESK_CSI_PLUGIN_DIR="$TMP_DIR"
# S1 reaches Postgres through a TCP proxy this script can stop, to cut S1 off from it. The proxy
# reads enough of the PostgreSQL wire protocol to find the statements S1 sends, so it can also make
# the reply to one of S1's COMMITs go missing: armed through the file $FAULT (see `arm`), it acts on
# the next COMMIT of a transaction whose statements match every marker (a regular expression). "landed" forwards that
# COMMIT and drops the connection before the reply reaches S1; "lost" drops it without forwarding
# the COMMIT (Postgres rolls the transaction back); "cut" is "landed" and then refuses S1 every
# connection while $FAULT.cut exists.
FAULT="$TMP_DIR/pgfault"
cat > "$TMP_DIR/pg_proxy.py" <<'PY'
import os, re, socket, struct, sys, threading, time
listen_port, host, port, fault = int(sys.argv[1]), sys.argv[2], int(sys.argv[3]), sys.argv[4]
conns, conns_lock = set(), threading.Lock()

def close_all(*socks):
    for s in socks:
        try:
            s.shutdown(socket.SHUT_RDWR)
        except OSError:
            pass
        try:
            s.close()
        except OSError:
            pass

def armed():
    try:
        with open(fault) as f:
            parts = f.read().rstrip("\n").split("|")
        return parts[0], [re.compile(m.encode()) for m in parts[1:] if m]
    except OSError:
        return None, []

def take(act):
    # Disarms the proxy; false when another connection fired first.
    try:
        os.replace(fault, fault + ".fired")
        return True
    except OSError:
        return False

def statement(tag, body):
    # The SQL of a simple query ('Q') or of a Parse ('P': statement name, then the query).
    if tag == b"Q":
        return body.split(b"\0", 1)[0].strip()
    if tag == b"P":
        parts = body.split(b"\0", 2)
        return parts[1].strip() if len(parts) > 1 else b""
    return None

class Conn:
    def __init__(self, client, upstream):
        self.client, self.upstream = client, upstream
        self.blackhole = False  # replies to S1 are dropped from the armed COMMIT on

    def close(self):
        close_all(self.client, self.upstream)
        with conns_lock:
            conns.discard(self)

    def up(self):
        # S1 -> Postgres, one message at a time: untagged startup messages (an SSL or GSS request
        # first, perhaps), then tagged ones.
        buf, startup, tx, mode = b"", True, None, None
        try:
            while True:
                data = self.client.recv(65536)
                if not data:
                    break
                buf += data
                while True:
                    if startup:
                        if len(buf) < 8:
                            break
                        n = struct.unpack("!I", buf[:4])[0]
                        if len(buf) < n:
                            break
                        msg, buf = buf[:n], buf[n:]
                        if struct.unpack("!I", msg[4:8])[0] not in (80877103, 80877104):
                            startup = False
                        self.upstream.sendall(msg)
                        continue
                    if len(buf) < 5:
                        break
                    n = struct.unpack("!I", buf[1:5])[0]
                    if len(buf) < n + 1:
                        break
                    tag, body, msg, buf = buf[:1], buf[5:n + 1], buf[:n + 1], buf[n + 1:]
                    if mode is not None:
                        # The armed COMMIT's Bind, Execute and Sync follow it to Postgres.
                        self.upstream.sendall(msg)
                        if tag == b"S":
                            self.fire_after(mode)
                            return
                        continue
                    sql = statement(tag, body)
                    if sql is not None and sql.upper() == b"BEGIN":
                        tx = b""
                    elif sql is not None and sql.upper() in (b"COMMIT", b"ROLLBACK"):
                        act, markers = armed()
                        if sql.upper() == b"COMMIT" and act and tx is not None and all(m.search(tx) for m in markers) and take(act):
                            self.blackhole = True
                            if act == "lost":
                                self.close()
                                return
                            if act == "cut":
                                open(fault + ".cut", "w").close()
                            mode = act
                            self.upstream.sendall(msg)
                            if tag == b"Q":
                                self.fire_after(mode)
                                return
                            continue
                        tx = None
                    elif tx is not None:
                        tx += body
                    self.upstream.sendall(msg)
        except OSError:
            pass
        self.close()

    def fire_after(self, mode):
        # Long enough for Postgres to commit; its reply is dropped meanwhile.
        time.sleep(0.5)
        self.close()
        if mode == "cut":
            with conns_lock:
                live = list(conns)
            for c in live:
                c.close()

    def down(self):
        try:
            while True:
                data = self.upstream.recv(65536)
                if not data:
                    break
                if not self.blackhole:
                    self.client.sendall(data)
        except OSError:
            pass
        self.close()

srv = socket.socket()
srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
srv.bind(("127.0.0.1", listen_port))
srv.listen(64)
while True:
    client, _ = srv.accept()
    if os.path.exists(fault + ".cut"):
        close_all(client)
        continue
    try:
        upstream = socket.create_connection((host, port))
    except OSError:
        client.close()
        continue
    c = Conn(client, upstream)
    with conns_lock:
        conns.add(c)
    threading.Thread(target=c.up, daemon=True).start()
    threading.Thread(target=c.down, daemon=True).start()
PY
read -r PG_HOST PG_HOST_PORT S1_DB_URL < <(python3 -I -c 'import sys, urllib.parse as u; p = u.urlsplit(sys.argv[1]); print(p.hostname, p.port or 5432, u.urlunsplit(p._replace(netloc=p.netloc.rsplit("@", 1)[0] + "@127.0.0.1:" + sys.argv[2] if "@" in p.netloc else "127.0.0.1:" + sys.argv[2])))' "$DB_URL" "$PROXY_PORT")
PROXY_PID=""
start_proxy() {
  python3 -I "$TMP_DIR/pg_proxy.py" "$PROXY_PORT" "$PG_HOST" "$PG_HOST_PORT" "$FAULT" &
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
S2_PID=$LAST_PID
wait_for 10 out_has '^standby$' role_of "$S2" || fail "the second server is not a standby: $(role_of "$S2")"
start_agent "$TMP_DIR/agent.db" "$TMP_DIR/agent.log" --server "$S2" --token "$TOKEN" --name ha-w1 \
  --address 127.0.0.1 --cpu 4000 --interval 250
AGENT_PID=$LAST_PID
# cli URL ARGS...: a desk command against one replica (flags go last, so never use it with `--`).
cli() { local url="$1"; shift; "$DESK" "$@" --server "$url" --token "$TOKEN"; }
wait_for 10 out_has 'ha-w1.*status=ready' cli "$S1" nodes || fail "the leader does not see the node that joined the standby: $(cli "$S1" nodes)"
# Both replicas speak protocol 1, so the leader makes the database require it (docs/ENTERPRISE.md).
protocol_required() { [[ "$(sql "SELECT ver FROM desk_ha_kv WHERE k = 'protocol_version'")" == 1 ]]; }
wait_for 25 protocol_required || fail "the leader did not raise the required protocol: $(sql "SELECT * FROM desk_ha_kv WHERE k = 'protocol_version'")"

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
# S1 always scales to 3 (never used before) and S2 to 2 (used once on line 326 and now synced to
# every replica's full history): each replica's history must gain exactly one such revision per
# scale it applied, and none for one it was refused.
wait_for 5 test "$(notes "$S2" 'scale default/app -> 2')" -eq 1 2>/dev/null || true
n2_before="$(notes "$S2" 'scale default/app -> 2')"
[[ "$(notes "$S1" 'scale default/app -> 3')" == 0 && "$n2_before" -le 1 ]] || fail "race notes already in use (s1_3=$(notes "$S1" 'scale default/app -> 3'), s2_2=$n2_before)"
shared_revs_before="$(sql 'SELECT count(*) FROM desk_revisions')"
# race_pair OUT1 OUT2 [LOCK_MS]: fire concurrent scale POSTs to S1 (replicas=3) and S2 (replicas=2)
# over pre-connected sockets released together by a barrier. When LOCK_MS > 0, hold desk's
# placements lock (7357003) briefly so both replicas finish cp_catch_up_locked on the same version
# and deterministically collide at ha_publish_placements regardless of proxy latency or host speed.
race_pair() {
  local out1="$1" out2="$2" lock_ms="${3:-0}"
  local holder=""
  if (( lock_ms > 0 )); then
    local sleep_s
    sleep_s="$(python3 -I -c 'import sys; print(f"{int(sys.argv[1])/1000:.3f}")' "$lock_ms")"
    if [[ -n "$PG_CONTAINER" ]]; then
      podman exec -e PGAPPNAME=desk-smoke-race "$PG_CONTAINER" psql -U postgres -d "$DB" -Atq \
        -c "BEGIN; SELECT pg_advisory_xact_lock(7357003); SELECT pg_sleep($sleep_s); COMMIT" >/dev/null 2>&1 &
    else
      PGAPPNAME=desk-smoke-race psql "$DB_URL" -Atq \
        -c "BEGIN; SELECT pg_advisory_xact_lock(7357003); SELECT pg_sleep($sleep_s); COMMIT" >/dev/null 2>&1 &
    fi
    holder=$!
    race_locked() { [[ "$(sql "SELECT count(*) FROM pg_locks l JOIN pg_stat_activity a ON a.pid = l.pid WHERE l.locktype = 'advisory' AND l.granted AND l.objid = 7357003 AND a.application_name = 'desk-smoke-race'")" == 1 ]]; }
    wait_for 5 race_locked || fail "race helper did not acquire placements lock 7357003"
  fi
  python3 -I - "$S1" "$S2" "$TOKEN" "$out1" "$out2" <<'PY'
import http.client, json, sys, threading, urllib.parse
s1, s2, token, out1, out2 = sys.argv[1:6]
barrier = threading.Barrier(2)
codes = [0, 0]
def run(idx, base, replicas, out_path):
  u = urllib.parse.urlsplit(base)
  conn = http.client.HTTPConnection(u.hostname, u.port, timeout=15)
  conn.connect()
  body = json.dumps({"namespace": "default", "workload": "app", "replicas": replicas}).encode()
  headers = {"Authorization": f"Bearer {token}", "Content-Type": "application/json"}
  barrier.wait()
  conn.request("POST", "/api/v1/scale", body=body, headers=headers)
  resp = conn.getresponse()
  data = resp.read().decode("utf-8", "replace")
  conn.close()
  codes[idx] = resp.status
  with open(out_path, "w") as f:
    f.write(data)
t1 = threading.Thread(target=run, args=(0, s1, 3, out1))
t2 = threading.Thread(target=run, args=(1, s2, 2, out2))
t1.start(); t2.start(); t1.join(); t2.join()
print(codes[0], codes[1])
PY
  if [[ -n "$holder" ]]; then wait "$holder" || true; fi
}
won1=0; won2=0; refused=0; rounds=0
while (( rounds < 6 || (refused == 0 && rounds < 10) )); do
  rounds=$((rounds + 1))
  lock_ms=0
  if (( rounds >= 4 && refused == 0 )); then lock_ms=500; fi
  read -r c1 c2 <<<"$(race_pair "$TMP_DIR/race1.$rounds" "$TMP_DIR/race2.$rounds" "$lock_ms")"
  if [[ "$c1" == 200 ]]; then won1=$((won1 + 1)); else [[ "$c1" == 409 ]] && grep -q 'retry' "$TMP_DIR/race1.$rounds" || fail "scale through S1 (HTTP $c1): $(cat "$TMP_DIR/race1.$rounds")"; refused=$((refused + 1)); fi
  if [[ "$c2" == 200 ]]; then won2=$((won2 + 1)); else [[ "$c2" == 409 ]] && grep -q 'retry' "$TMP_DIR/race2.$rounds" || fail "scale through S2 (HTTP $c2): $(cat "$TMP_DIR/race2.$rounds")"; refused=$((refused + 1)); fi
  want="$(shared_rev_replicas)"
  [[ "$(shared_app)" == "$want" ]] || fail "round $rounds: $(shared_app) shared assignments for a revision of $want replicas"
done
applied=$((won1 + won2))
[[ "$applied" -gt 0 ]] || fail "no concurrent scale was applied"
[[ "$refused" -gt 0 ]] || fail "no scale was refused in $rounds rounds, so the refusal path went unchecked"
[[ "$(notes "$S1" 'scale default/app -> 3')" == "$won1" ]] || fail "S1 applied $won1 scales but its history holds $(notes "$S1" 'scale default/app -> 3')"
[[ "$(notes "$S2" 'scale default/app -> 2')" == $((n2_before + won2)) ]] || fail "S2 applied $won2 scales (+$n2_before prior) but its history holds $(notes "$S2" 'scale default/app -> 2')"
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

echo "==> a change whose COMMIT got no answer is kept if it landed, refused if not, and 503 when that cannot be told"
# arm MODE REGEX...: the proxy acts on S1's next COMMIT whose transaction matches every REGEX.
arm() { local IFS='|'; rm -f "$FAULT.fired"; printf '%s\n' "$*" > "$FAULT.tmp" && mv "$FAULT.tmp" "$FAULT"; }
fired() { [[ -f "$FAULT.fired" ]] || fail "the proxy never saw the armed COMMIT ($(cat "$FAULT" 2>/dev/null))"; rm -f "$FAULT.fired"; }
reconnect() { rm -f "$FAULT.cut"; }
scale_s1() { http POST "$S1/api/v1/scale" "$TOKEN" "{\"namespace\":\"default\",\"workload\":\"app\",\"replicas\":$1}"; }
# A publish (the placements' lock, 7357003, and the revision it makes active).
arm landed 'pg_advisory_xact_lock\(7357003\)' 'replicas *= *4\b'
c="$(scale_s1 4)"; fired
[[ "$c" == 200 ]] || fail "a publish that landed answered HTTP $c: $(cat "$TMP_DIR/body")"
[[ "$(shared_rev_replicas)" == 4 && "$(notes "$S1" 'scale default/app -> 4')" == 1 ]] || fail "the landed publish is not kept once: $(shared_rev_replicas) shared replicas"
revs="$(sql 'SELECT count(*) FROM desk_revisions')"
arm lost 'pg_advisory_xact_lock\(7357003\)' 'replicas *= *5\b'
c="$(scale_s1 5)"; fired
if [[ "$c" != 503 ]] || ! grep -F 'was not applied' "$TMP_DIR/body" >/dev/null; then fail "a publish that did not land answered HTTP $c: $(cat "$TMP_DIR/body")"; fi
[[ "$(shared_rev_replicas)" == 4 && "$(sql 'SELECT count(*) FROM desk_revisions')" == "$revs" && "$(notes "$S1" 'scale default/app -> 5')" == 0 ]] || fail "the publish that did not land left a trace"
arm cut 'pg_advisory_xact_lock\(7357003\)' 'replicas *= *6\b'
c="$(scale_s1 6)"; fired
if [[ "$c" != 503 ]] || ! grep -F 'is not known' "$TMP_DIR/body" >/dev/null; then fail "a publish whose outcome cannot be learned answered HTTP $c: $(cat "$TMP_DIR/body")"; fi
[[ "$(shared_rev_replicas)" == 6 ]] || fail "the publish was meant to land: $(shared_rev_replicas) shared replicas"
reconnect
wait_for 15 replica_app "$S1" 6 || fail "S1 does not reload the publish that landed: $(cli "$S1" status | grep -c 'default/app') replicas"
[[ "$(sql 'SELECT count(*) FROM desk_revisions')" == $((revs + 1)) ]] || fail "the publish that landed is not one shared revision"
cli "$S2" scale app 1 >/dev/null || fail "scale back down"
wait_for 15 agent_replicas 1 || fail "the agent did not go back to one replica"
# A volume claim (the volumes' lock, 7357005, and the size it claims).
vol() { sql "SELECT size_bytes || '|' || phase || '|' || claim FROM desk_volumes WHERE name = 'data'"; }
vol_is() { [[ "$(vol)" == "$1" ]]; }
expand_s1() { http POST "$S1/api/v1/volumes/expand" "$TOKEN" "{\"namespace\":\"default\",\"name\":\"data\",\"size_bytes\":$1}"; }
arm landed 'pg_advisory_xact_lock\(7357005\)' 3221225472
c="$(expand_s1 3221225472)"; fired
[[ "$c" == 200 && "$(vol)" == '3221225472|available|' ]] || fail "a claim that landed: HTTP $c $(cat "$TMP_DIR/body"), shared $(vol)"
gen="$(sql "SELECT generation FROM desk_volumes WHERE name = 'data'")"
arm lost 'pg_advisory_xact_lock\(7357005\)' 4294967296
c="$(expand_s1 4294967296)"; fired
[[ "$c" == 503 ]] || fail "a claim that did not land answered HTTP $c: $(cat "$TMP_DIR/body")"
[[ "$(vol)" == '3221225472|available|' && "$(sql "SELECT generation FROM desk_volumes WHERE name = 'data'")" == "$gen" ]] || fail "the claim that did not land left a trace: $(vol)"
if ! get_has "$S1" /api/v1/volumes '"size_bytes":3221225472' || grep -F '"phase":"expanding"' "$TMP_DIR/body" >/dev/null; then fail "S1 does not show the volume as it is shared: $(cat "$TMP_DIR/body")"; fi
arm cut 'pg_advisory_xact_lock\(7357005\)' 5368709120
c="$(expand_s1 5368709120)"; fired
[[ "$c" == 503 ]] || fail "a claim whose outcome cannot be learned answered HTTP $c: $(cat "$TMP_DIR/body")"
[[ "$(vol)" == "3221225472|expanding|"* ]] || fail "the claim was meant to land: $(vol)"
reconnect
# S1 releases the claim it could not confirm, and the backend was never asked to grow the volume.
wait_for 20 vol_is '3221225472|available|' || fail "S1 did not release its unconfirmed claim: $(vol)"
released() { get_has "$1" /api/v1/volumes '"size_bytes":3221225472' && grep -F '"phase":"available"' "$TMP_DIR/body" >/dev/null; }
for url in "$S1" "$S2"; do
  wait_for 10 released "$url" || fail "$url does not show the released claim: $(cat "$TMP_DIR/body")"
done
[[ "$(expand_s1 4294967296)" == 200 && "$(vol)" == '4294967296|available|' ]] || fail "the volume is not usable after the released claim: $(cat "$TMP_DIR/body"), shared $(vol)"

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
# Registered through one replica, removed through the other, registered again: each change reaches
# both, and only an admin may make one.
[[ "$(http GET "$S1/api/v1/operators" not-a-token)" == 401 ]] || fail "operator registrations listed without a token: $(cat "$TMP_DIR/body")"
cli "$S1" operator register vault "http://127.0.0.1:$OP_PORT" >/dev/null || fail "register the operator through S1"
[[ "$(sql "SELECT endpoint FROM desk_operators WHERE kind = 'vault' AND NOT deleted")" == "http://127.0.0.1:$OP_PORT" ]] || fail "the registration is not shared: $(sql 'SELECT * FROM desk_operators')"
wait_for 10 out_has "^vault .*endpoint=http://127.0.0.1:$OP_PORT" cli "$S2" operator list || fail "S2 does not list the operator registered through S1: $(cli "$S2" operator list)"
cli "$S2" operator rm vault >/dev/null || fail "remove the operator through S2"
wait_for 10 get_has "$S1" /api/v1/operators '"operators":[]' || fail "S1 still has the operator removed through S2: $(cat "$TMP_DIR/body")"
cli "$S2" operator register vault "http://127.0.0.1:$OP_PORT" >/dev/null || fail "register the operator again through S2"
wait_for 10 get_has "$S1" /api/v1/operators '"kind":"vault"' || fail "S1 does not have the operator registered again through S2: $(cat "$TMP_DIR/body")"
# A replica started on Postgres for the first time, whose own state file registers that kind at
# another endpoint, refuses to start and names both rather than pick one.
"$DESK" operator register vault "http://localhost:$OP_PORT" --state "$TMP_DIR/s3.db" >/dev/null || fail "register the operator in a third state file"
free_ports 1
S3_PORT="$FREE_PORTS"
if timeout 30 "$DESK" server --port "$S3_PORT" --token "$TOKEN" --state "$TMP_DIR/s3.db" --pg-url "$DB_URL" >"$TMP_DIR/s3.log" 2>&1; then fail "a replica with a conflicting registration started"; fi
grep -F "kind 'vault' is registered at http://localhost:$OP_PORT in this state store and at http://127.0.0.1:$OP_PORT in PostgreSQL" "$TMP_DIR/s3.log" >/dev/null || fail "the refusal does not name both registrations: $(cat "$TMP_DIR/s3.log")"
[[ "$(sql "SELECT endpoint FROM desk_operators WHERE kind = 'vault'")" == "http://127.0.0.1:$OP_PORT" ]] || fail "the refused replica changed the shared registration"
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
metrics_has() { curl -sf -H "Authorization: Bearer $TOKEN" "$1/metrics" | grep -F 'desk_instance_memory_mib{namespace="default",workload="pg-db"' >/dev/null; }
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
outbox_depth() { curl -sf -H "Authorization: Bearer $TOKEN" "$S1/metrics" | grep -E "^desk_ha_outbox_depth $1\$" >/dev/null; }
outbox_depth 1 || fail "S1 does not report the queued revocation: $(curl -sf -H "Authorization: Bearer $TOKEN" "$S1/metrics" | grep outbox)"
start_proxy
wait_for 30 refused "$S2" "$T3" || fail "S2 never received the revocation S1 queued (HTTP $(status_of "$S2" "$T3"))"
wait_for 5 outbox_depth 0 || fail "S1 still reports queued writes: $(curl -sf -H "Authorization: Bearer $TOKEN" "$S1/metrics" | grep outbox)"

echo "==> a secret S1 queued while cut off does not overwrite the newer one S2 set meanwhile"
stop_proxy
c="$(http POST "$S1/api/v1/secrets" "$TOKEN" '{"namespace":"default","name":"ha-race","value":"from-s1"}')"
[[ "$c" == 202 ]] || fail "a secret S1 could not share answered HTTP $c: $(cat "$TMP_DIR/body")"
c="$(http POST "$S2/api/v1/secrets" "$TOKEN" '{"namespace":"default","name":"ha-race","value":"from-s2"}')"
[[ "$c" == 200 ]] || fail "S2 could not set the secret: HTTP $c: $(cat "$TMP_DIR/body")"
newer="$(sql "SELECT seq || '|' || ciphertext FROM desk_secrets WHERE namespace = 'default' AND name = 'ha-race'")"
start_proxy
wait_for 30 outbox_depth 0 || fail "S1 never settled its queued secret: $(curl -sf -H "Authorization: Bearer $TOKEN" "$S1/metrics" | grep outbox)"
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

echo "==> a drain whose publish is lost leaves every disk where it was; one that lands moves them after"
# A csi-exec plugin that logs each operation with its request, and two workloads that mount its
# volumes, placed on ha-w1 before a second node joins.
cat > "$TMP_DIR/csi.sh" <<'SH'
#!/bin/sh
printf '%s %s\n' "$1" "$DESK_CSI_REQUEST" >> "$(dirname "$0")/csi_ops.log"
echo '{"ok":true,"provider_id":"smoke-vol"}'
SH
chmod +x "$TMP_DIR/csi.sh"
: > "$TMP_DIR/csi_ops.log"
cat > "$TMP_DIR/cluster4.dcf" <<DCF
name = ha-smoke
workloads = [
  { name = store, runtime = process, cmd = [/bin/sh, "-c", "sleep 600"], volumes = ["vdata:/data:1GiB"] },
  { name = cache, runtime = process, cmd = [/bin/sh, "-c", "sleep 600"], volumes = ["vdata2:/data:1GiB"] }
]
volumes {
  vdata { driver = csi-exec, csi_plugin = "csi.sh", size = 1GiB }
  vdata2 { driver = csi-exec, csi_plugin = "csi.sh", size = 1GiB }
}
DCF
cli "$S1" apply "$TMP_DIR/cluster4.dcf" >"$TMP_DIR/apply4.out" 2>&1 || fail "apply the volume workloads: $(cat "$TMP_DIR/apply4.out")"
# pv NAME: where volume NAME is, its phase and generation.
pv() { sql "SELECT attached_node || '|' || phase || '|' || generation FROM desk_volumes WHERE name = '$1'"; }
pv_on() { [[ "$(pv "$1")" == "$2|bound|"* ]]; }
runs_on() { "$DESK" status --state "$1" | grep "default/$2.*running" >/dev/null; }
for v in vdata vdata2; do pv_on "$v" ha-w1 || fail "$v is not attached to ha-w1 after the apply: $(pv "$v")"; done
for w in store cache; do wait_for 15 runs_on "$TMP_DIR/agent.db" "$w" || fail "ha-w1 does not run $w: $("$DESK" status --state "$TMP_DIR/agent.db")"; done
start_agent "$TMP_DIR/agent2.db" "$TMP_DIR/agent2.log" --server "$S1" --token "$TOKEN" --name ha-w2 \
  --address 127.0.0.1 --cpu 4000 --interval 250
wait_for 10 out_has 'ha-w2.*status=ready' cli "$S2" nodes || fail "the second node did not join: $(cli "$S2" nodes)"
# vdata2's provision failed (as far as the records say): cache waits for it, and says why.
sql "UPDATE desk_volumes SET phase = 'failed', attached_node = '', generation = generation + 1, seq = nextval('desk_volumes_seq') WHERE name = 'vdata2'" >/dev/null
waiting='default/cache  node=ha-w1  waiting_for_volume (volume default/vdata2 failed to provision and will be provisioned again)'
for url in "$S1" "$S2"; do
  wait_for 10 out_has "$waiting" cli "$url" status || fail "$url does not show cache waiting for its volume: $(cli "$url" status)"
done
get_has "$S2" /api/v1/status '"status":"waiting_for_volume","reason":"volume default/vdata2 failed to provision' || fail "the status API has no reason: $(cat "$TMP_DIR/body")"
vdata_before="$(pv vdata)"
ops_before="$(wc -l < "$TMP_DIR/csi_ops.log")"
# The drain needs vdata2 provisioned first, so it is planned twice; the second plan's publish is
# lost. vdata, which has to move off ha-w1, is not touched: store keeps running with its disk.
arm lost 'pg_advisory_xact_lock\(7357003\)' 'ha-w2'
c="$(http POST "$S1/api/v1/nodes/ha-w1/drain" "$TOKEN" '{}')"; fired
if [[ "$c" != 503 ]] || ! grep -F 'was not applied' "$TMP_DIR/body" >/dev/null; then fail "a drain whose publish was lost answered HTTP $c: $(cat "$TMP_DIR/body")"; fi
new_ops="$(tail -n +"$((ops_before + 1))" "$TMP_DIR/csi_ops.log")"
grep -E '^provision .*"name":"vdata2"' <<<"$new_ops" >/dev/null || fail "the drain did not provision vdata2 before its publish: $new_ops"
grep -F '"name":"vdata"' <<<"$new_ops" && fail "the refused drain touched vdata: $new_ops"
[[ "$(pv vdata)" == "$vdata_before" ]] || fail "the refused drain changed vdata's record: $vdata_before -> $(pv vdata)"
runs_on "$TMP_DIR/agent.db" store || fail "store stopped on ha-w1: $("$DESK" status --state "$TMP_DIR/agent.db")"
runs_on "$TMP_DIR/agent2.db" store && fail "the refused drain started store on ha-w2"
out_has 'ha-w1.*status=ready' cli "$S2" nodes || fail "the refused drain left ha-w1 cordoned: $(cli "$S2" nodes)"
# vdata2 was attached to ha-w2 for the plan that lost (no replica used it there): the leader moves
# it to ha-w1, where cache waits for it.
wait_for 45 pv_on vdata2 ha-w1 || fail "the leader did not move vdata2 to the replica waiting for it: $(pv vdata2)"
wait_for 15 runs_on "$TMP_DIR/agent.db" cache || fail "cache does not run on ha-w1 again: $("$DESK" status --state "$TMP_DIR/agent.db")"
ops_before="$(wc -l < "$TMP_DIR/csi_ops.log")"
[[ "$(http POST "$S1/api/v1/nodes/ha-w1/drain" "$TOKEN" '{}')" == 200 ]] || fail "drain ha-w1: $(cat "$TMP_DIR/body")"
for v in vdata vdata2; do wait_for 15 pv_on "$v" ha-w2 || fail "$v did not move with the drain: $(pv "$v")"; done
new_ops="$(tail -n +"$((ops_before + 1))" "$TMP_DIR/csi_ops.log")"
grep -E '^detach .*"name":"vdata".*"node":"ha-w1"' <<<"$new_ops" >/dev/null || fail "vdata was not fenced off ha-w1: $new_ops"
for w in store cache; do wait_for 15 runs_on "$TMP_DIR/agent2.db" "$w" || fail "ha-w2 does not run $w: $("$DESK" status --state "$TMP_DIR/agent2.db")"; done
wait_for 15 out_has 'ha-w1.*status=cordoned' cli "$S2" nodes || fail "ha-w1 is not cordoned: $(cli "$S2" nodes)"

echo "==> an older desk server's sessions are found by its locks, not by what clients run, and its writes are refused"
# desk v0.25 and older set no application_name on their sessions; this release and psql set one,
# but many client libraries do not.
out="$(sql "SET application_name = ''; UPDATE desk_ha_kv SET updated_at = updated_at WHERE k = 'protocol_version'" 2>&1)" && fail "a write from a session with no application name went through: $out"
grep -F 'refuses writes from sessions that set no application_name' <<<"$out" >/dev/null || fail "the refused write does not say why: $out"
[[ "$(sql "SET application_name = 'desk-admin'; UPDATE desk_ha_kv SET updated_at = updated_at WHERE k = 'protocol_version' RETURNING k")" == protocol_version ]] || fail "a session that names itself cannot write"
# psql_in: psql on this run's database, reading statements from standard input.
psql_in() {
  if [[ -n "$PG_CONTAINER" ]]; then
    podman exec -i "$PG_CONTAINER" psql -U postgres -d "$DB" -Atq
  else
    psql "$DB_URL" -Atq
  fi
}
# idle_session NAME SQL...: a session with no application name that runs each SQL, then waits,
# idle and outside any transaction, until NAME is ended (`end_session NAME`).
idle_session() {
  local name="$1"; shift
  { printf '%s\n' "SET application_name = '';" "$@"; for _ in $(seq 600); do [[ -f "$TMP_DIR/$name.done" ]] && break; sleep 0.2; done; } | psql_in >/dev/null 2>&1 &
  PIDS="$PIDS $!"
  eval "SESSION_$name=$!"
}
end_session() { touch "$TMP_DIR/$1.done"; local pid; eval "pid=\$SESSION_$1"; stop_pid "$pid"; }
# idle_with STATEMENT: such a session sits idle after STATEMENT.
idle_with() { [[ "$(sql "SELECT count(*) FROM pg_stat_activity WHERE datname = current_database() AND application_name = '' AND state = 'idle' AND query = '$1'")" == 1 ]]; }
no_unnamed() { [[ "$(sql "SELECT count(*) FROM pg_stat_activity WHERE datname = current_database() AND application_name = '' AND backend_type = 'client backend'")" == 0 ]]; }
# start_s4 STATE [ENV...]: a third replica; succeeds once it is a standby.
free_ports 1
S4_PORT="$FREE_PORTS"
S4="http://127.0.0.1:$S4_PORT"
start_s4() {
  local state="$1"; shift
  env "$@" "$DESK" server --port "$S4_PORT" --token "$TOKEN" --state "$TMP_DIR/$state" --pg-url "$DB_URL" >"$TMP_DIR/$state.log" 2>&1 &
  S4_PID=$!
  PIDS="$PIDS $S4_PID"
}
s4_gone() { ! kill -0 "$S4_PID" 2>/dev/null; }
# A connection pool's reset (BEGIN, ROLLBACK) and an exporter reading the audit log are no desk
# server: a replica starts beside them, and the running ones say nothing.
idle_session pool "BEGIN;" "ROLLBACK;"
idle_session exporter "SELECT count(*) FROM desk_audit_log;"
wait_for 10 idle_with 'ROLLBACK;' || fail "the pool-like session is not idle: $(sql "SELECT application_name, state, query FROM pg_stat_activity WHERE datname = current_database()")"
wait_for 10 idle_with 'SELECT count(*) FROM desk_audit_log;' || fail "the exporter-like session is not idle"
start_s4 s5.db
wait_for 20 out_has '^standby$' role_of "$S4" || fail "a replica did not start beside unnamed client sessions: $(cat "$TMP_DIR/s5.db.log")"
sleep 3
s4_gone && fail "the replica stopped beside unnamed client sessions: $(cat "$TMP_DIR/s5.db.log")"
grep -F 'older desk server' "$TMP_DIR/s5.db.log" "$TMP_DIR/s1.log" "$TMP_DIR/s2.log" && fail "a client session was taken for an older desk server"
stop_pid "$S4_PID"
end_session pool
end_session exporter
# An idle standby of an older release asks for the leader lock every second on its main session.
idle_session standby "SELECT pg_try_advisory_lock(7357001);"
wait_for 10 idle_with 'SELECT pg_try_advisory_lock(7357001);' || fail "the old-standby-like session is not idle"
warned() { grep -F 'looks like an older desk server' "$TMP_DIR/s1.log" "$TMP_DIR/s2.log" >/dev/null; }
wait_for 15 warned || fail "neither running replica reports the old standby's session"
start_s4 s4.db
wait_for 30 s4_gone || fail "a replica started beside an older standby's session"
grep -F "a session that looks like an older desk server's" "$TMP_DIR/s4.db.log" | grep -F "last ran a desk advisory lock call" | grep -F "idle, last statement 'SELECT pg_try_advisory_lock(7357001);'" >/dev/null || fail "the refusal does not name the session: $(cat "$TMP_DIR/s4.db.log")"
# DESK_HA_ALLOW_LEGACY_SESSIONS=1 lets it start, with a warning.
start_s4 s6.db DESK_HA_ALLOW_LEGACY_SESSIONS=1
wait_for 20 out_has '^standby$' role_of "$S4" || fail "the override did not let the replica start: $(cat "$TMP_DIR/s6.db.log")"
grep -F 'starting anyway' "$TMP_DIR/s6.db.log" >/dev/null || fail "the override does not warn: $(cat "$TMP_DIR/s6.db.log")"
stop_pid "$S4_PID"
end_session standby
wait_for 10 no_unnamed || fail "unnamed sessions are left open"
# The running replicas, whose sessions name themselves, still write.
[[ "$(http POST "$S2/api/v1/secrets" "$TOKEN" '{"namespace":"default","name":"after-legacy","value":"v"}')" == 200 ]] || fail "S2 cannot write after the check: $(cat "$TMP_DIR/body")"
wait_for 10 get_has "$S1" /api/v1/secrets '"name":"after-legacy"' || fail "S1 does not see S2's write: $(cat "$TMP_DIR/body")"
# Last, with both replicas stopped: an unnamed session that holds desk's leader lock (an older
# leader) keeps a replica from starting.
stop_pid "$S1_PID"
stop_pid "$S2_PID"
idle_session leader "SELECT pg_advisory_lock(7357001);"
holds_leader_lock() { [[ "$(sql "SELECT count(*) FROM pg_locks l JOIN pg_stat_activity a ON a.pid = l.pid WHERE l.locktype = 'advisory' AND l.granted AND l.objid = 7357001 AND a.application_name = ''")" == 1 ]]; }
wait_for 15 holds_leader_lock || fail "the unnamed session did not take the leader lock: $(sql "SELECT pid, objid, granted FROM pg_locks WHERE locktype = 'advisory'")"
start_s4 s7.db
wait_for 30 s4_gone || fail "a replica started while an unnamed session holds the leader lock"
grep -F 'refusing to start' "$TMP_DIR/s7.db.log" | grep -F 'backend pid' >/dev/null || fail "the refusal does not name the lock holder: $(cat "$TMP_DIR/s7.db.log")"
end_session leader

pass "HA SMOKE TEST PASSED! ($runs cron runs over $span minutes, leader failover)"
