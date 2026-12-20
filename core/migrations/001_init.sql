PRAGMA journal_mode = WAL;
PRAGMA synchronous = NORMAL;

CREATE TABLE IF NOT EXISTS revisions (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  cluster_name TEXT NOT NULL,
  cluster_hash TEXT NOT NULL,
  canonical_dcf TEXT NOT NULL,
  created_at INTEGER NOT NULL,
  note TEXT NOT NULL
);

CREATE TABLE IF NOT EXISTS instances (
  id TEXT PRIMARY KEY,
  namespace TEXT NOT NULL,
  workload TEXT NOT NULL,
  replica_index INTEGER NOT NULL,
  runtime TEXT NOT NULL,
  container_id TEXT NOT NULL,
  pid INTEGER NOT NULL,
  spec_hash TEXT NOT NULL,
  status TEXT NOT NULL,
  healthy INTEGER NOT NULL,
  port INTEGER NOT NULL,
  log_path TEXT NOT NULL,
  started_at INTEGER NOT NULL,
  updated_at INTEGER NOT NULL
);
CREATE INDEX IF NOT EXISTS idx_instances_ns_wl ON instances(namespace, workload);

CREATE TABLE IF NOT EXISTS secrets (
  namespace TEXT NOT NULL,
  name TEXT NOT NULL,
  ciphertext TEXT NOT NULL,
  updated_at INTEGER NOT NULL,
  PRIMARY KEY (namespace, name)
);

CREATE TABLE IF NOT EXISTS events (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  namespace TEXT NOT NULL,
  workload TEXT NOT NULL,
  kind TEXT NOT NULL,
  message TEXT NOT NULL,
  created_at INTEGER NOT NULL
);

CREATE TABLE IF NOT EXISTS cluster_auth (
  id INTEGER PRIMARY KEY CHECK (id = 1),
  join_token TEXT NOT NULL,
  created_at INTEGER NOT NULL
);

CREATE TABLE IF NOT EXISTS nodes (
  name TEXT PRIMARY KEY,
  address TEXT NOT NULL,
  labels_dcf TEXT NOT NULL,
  cpu_total INTEGER NOT NULL,
  mem_total INTEGER NOT NULL,
  cpu_used INTEGER NOT NULL,
  mem_used INTEGER NOT NULL,
  status TEXT NOT NULL,
  last_heartbeat INTEGER NOT NULL,
  joined_at INTEGER NOT NULL,
  wg_pubkey TEXT NOT NULL DEFAULT '',
  overlay_ip TEXT NOT NULL DEFAULT ''
);

CREATE TABLE IF NOT EXISTS assignments (
  instance_id TEXT PRIMARY KEY,
  node_name TEXT NOT NULL,
  namespace TEXT NOT NULL,
  workload TEXT NOT NULL,
  replica_index INTEGER NOT NULL,
  spec_hash TEXT NOT NULL,
  workload_dcf TEXT NOT NULL,
  status TEXT NOT NULL,
  healthy INTEGER NOT NULL,
  port INTEGER NOT NULL,
  updated_at INTEGER NOT NULL
);
CREATE INDEX IF NOT EXISTS idx_assignments_node ON assignments(node_name);

CREATE TABLE IF NOT EXISTS dns_records (
  fqdn TEXT NOT NULL,
  address TEXT NOT NULL,
  port INTEGER NOT NULL,
  namespace TEXT NOT NULL,
  workload TEXT NOT NULL,
  updated_at INTEGER NOT NULL,
  PRIMARY KEY (fqdn, address, port)
);

-- One row per cron schedule run, claimed before it fires (unique on the schedule and due_at,
-- the minute it was due) so that a restart cannot fire it twice. ran_at is 0 until it ends;
-- on `desk server`, node is the agent the run went to and dispatched_at when that agent got it.
CREATE TABLE IF NOT EXISTS schedule_runs (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  namespace TEXT NOT NULL,
  workload TEXT NOT NULL,
  schedule_name TEXT NOT NULL,
  exit_code INTEGER NOT NULL,
  output TEXT NOT NULL,
  ran_at INTEGER NOT NULL,
  due_at INTEGER NOT NULL DEFAULT 0,
  node TEXT NOT NULL DEFAULT '',
  dispatched_at INTEGER NOT NULL DEFAULT 0
);
CREATE INDEX IF NOT EXISTS idx_schedule_runs_open ON schedule_runs(ran_at, due_at);
CREATE INDEX IF NOT EXISTS idx_schedule_runs_due ON schedule_runs(due_at);

-- Jobs for node agents on `desk server`: remote `desk exec` commands and cron schedule runs
-- (cron_run is the schedule_runs id). A job is queued, then sent when a heartbeat of its node
-- claims it (once: the claim and the hand-over are one step), then done when that node reports
-- its result. Kept here, not in the server's memory, so a restart loses none; under --pg-url the
-- replicas share desk_node_jobs in Postgres instead.
CREATE TABLE IF NOT EXISTS node_jobs (
  req_id TEXT PRIMARY KEY,
  creator TEXT NOT NULL,
  node_name TEXT NOT NULL,
  instance_id TEXT NOT NULL,
  cmd_json TEXT NOT NULL,
  cron_run INTEGER NOT NULL DEFAULT 0,
  state TEXT NOT NULL,
  exit_code INTEGER NOT NULL DEFAULT -1,
  output TEXT NOT NULL DEFAULT '',
  created_at INTEGER NOT NULL,
  sent_at INTEGER NOT NULL DEFAULT 0,
  finished_at INTEGER NOT NULL DEFAULT 0
);
CREATE INDEX IF NOT EXISTS node_jobs_by_node ON node_jobs (node_name, state);

CREATE TABLE IF NOT EXISTS operators (
  kind TEXT PRIMARY KEY,
  mode TEXT NOT NULL,
  endpoint TEXT NOT NULL,
  schema_dcf TEXT NOT NULL,
  registered_at INTEGER NOT NULL
);

CREATE TABLE IF NOT EXISTS custom_resources (
  namespace TEXT NOT NULL,
  kind TEXT NOT NULL,
  name TEXT NOT NULL,
  spec_dcf TEXT NOT NULL,
  phase TEXT NOT NULL,
  message TEXT NOT NULL,
  children_dcf TEXT NOT NULL,
  updated_at INTEGER NOT NULL,
  PRIMARY KEY (namespace, kind, name)
);

CREATE TABLE IF NOT EXISTS audit_log (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  subject TEXT NOT NULL,
  action TEXT NOT NULL,
  target TEXT NOT NULL,
  outcome TEXT NOT NULL,
  detail TEXT NOT NULL,
  created_at INTEGER NOT NULL
);

CREATE TABLE IF NOT EXISTS revoked_tokens (
  jti TEXT PRIMARY KEY,
  revoked_by TEXT NOT NULL,
  reason TEXT NOT NULL,
  revoked_at INTEGER NOT NULL
);

CREATE TABLE IF NOT EXISTS secret_versions (
  namespace TEXT NOT NULL,
  workload TEXT NOT NULL,
  fingerprint TEXT NOT NULL,
  updated_at INTEGER NOT NULL,
  PRIMARY KEY (namespace, workload)
);
