# Desk Enterprise Production Guide

This guide covers deploying `desk` in regulated, multi-tenant, high-availability enterprise environments.

## 1. High-Availability Control Plane (PostgreSQL + TLS + KMS)

Run 2+ `desk server` replicas (each keeps a local cache in its `--state` store) backed by PostgreSQL 16 with TLS (`sslmode=verify-full`) and external KMS envelope encryption:

```bash
export DESK_KMS_KEY="vault://vault.corp.internal:8200/v1/transit/keys/desk-kek"
export VAULT_TOKEN="hvs...."
# Or AWS KMS:  export DESK_KMS_KEY="aws-kms://arn:aws:kms:us-east-1:123456789012:key/..."
# Or GCP KMS:  export DESK_KMS_KEY="gcp-kms://projects/my-proj/locations/global/keyRings/desk/cryptoKeys/kek"

desk server \
  --bind 0.0.0.0 \
  --port 7443 \
  --pg-url "postgres://desk:pw@pg.corp.internal:5432/desk?sslmode=verify-full" \
  --tls-cert /etc/desk/server.crt \
  --tls-key /etc/desk/server.key \
  --tls-client-ca /etc/desk/client-ca.crt \
  --oidc-issuer "https://idp.corp.internal" \
  --oidc-jwks-url "https://idp.corp.internal/.well-known/jwks.json" \
  --oidc-audience "desk-prod" \
  --policy /etc/desk/org-policy.dcf \
  --audit-webhook "https://siem.corp.internal/api/desk-audit" \
  --otlp-endpoint "https://otel.corp.internal:4318" \
  --ui
```

All replicas need the same `DESK_MASTER_KEY` (and the same `--token`, if any). Agents, `desk` clients and load balancers may talk to any replica:

- Upgrade as [Upgrading](#upgrading) below describes: a replica refuses to start beside an older release it cannot share the database with, and names it.
- One replica holds the PostgreSQL leader lock and runs the background controllers: node health and rescheduling, rollout checks, autoscaling, `dial://` rotation and cron schedules. When it dies its session ends, and another replica takes the lock within about a second.
- Postgres holds what the replicas share: revisions, nodes and their heartbeats, assignments with the status agents report, DNS records, custom resources, persistent volume records, encrypted secrets, revoked tokens, the audit log, cron schedule runs, and the queue of jobs for agents (`desk exec` commands and cron runs). Every replica pulls changes about once a second. A replica that changes assignments (apply, rollback, scale, restart, drain, `down`, rescheduling, autoscaling) publishes the whole new set, custom resources included, so removals reach the other replicas too, together with the new active revision and the secrets the change itself stored (an operator's generated passwords, including those a rollback, scale, drain, autoscale or `dial://` rotation generates again while expanding the cluster), never secrets it pulled from another replica. Before it plans a change, a replica takes in what the others changed since its last pull, so changes made one after another through different replicas build on each other. Publishes are serialized and only succeed when the shared set is still the one that replica last loaded. A change that lost the race to another replica's is not applied and leaves no trace: the replica rolls back what it wrote locally (the revision in its history, events, audit entries, generated secrets, a drain's cordon), reloads the shared state, and the request fails with HTTP 409 asking you to retry it. If Postgres cannot be reached the change is likewise not applied and fails with HTTP 503. If the connection breaks while Postgres commits the change, the replica reads the shared state back on another connection to learn whether the change landed: if it did, the change is kept; if that cannot be told, the replica rolls back its local copy, reloads the shared state (which holds the change if it landed), and the request fails with HTTP 503 saying the outcome is unknown, so check `desk history` and `desk status` before you retry. The leader retries its own rescheduling of a dead node's replicas on its next pass.
- Every session a replica opens to Postgres waits at most 5 seconds for a lock and 30 seconds for a statement, ends a transaction its client left idle after 30 seconds, and has the server probe an idle connection after 10 seconds; the replica drops a connection that does not answer within 45 seconds. A replica that hangs or loses its network in the middle of a change so holds the shared locks for half a minute at most, and a change that waits on one fails with HTTP 503 after a few seconds rather than hanging. Transactions take the shared advisory locks in one order (ascending id, before touching any table), so they cannot deadlock on them.
- Volume records form a shared ledger. Before a replica asks the CSI backend to provision, expand, fence, attach or detach a volume, it catches up with the other replicas and claims the change in Postgres with a compare-and-set on the volume's generation. A claim records the volume in an in-progress phase (`provisioning`, `expanding`, `attaching` or `detaching`) that still names where the volume was and what the change is for; no replica takes an in-progress volume for attached or bound, or acts on it, until the claim is settled. Every write starts a new generation, claims and settles alike, so a replica holding a stale copy is refused (HTTP 409 for `desk volumes expand` and `detach`, an apply or a drain) before it touches the disk, and cannot undo a fence. The same 409 answers a request for a volume another replica's claim has in progress. The replica that claimed a change then settles it with what the backend reported (a mount path, or the old state when the operation failed; an attach that fenced the volume off its old node and then failed records it as detached and `available`, with a `volume_detach` event, never as still on the old node) in the next generation, retrying until Postgres takes it; if another replica took the claim over first, it records a `volume_settle_lost` event instead. A volume record is kept whether or not the change that touched it was, since the disk exists either way. If the connection breaks while Postgres commits a claim, the replica reads the record back on another connection: it goes on with the backend call only if its claim is there. When that cannot be told, it leaves the backend alone, the request fails with HTTP 503, and the replica releases the claim (rolls the volume back to where it was, in a new generation, if its claim is still the latest) once Postgres answers, so no attach or expansion is recorded that never ran. The claim row is the durable record of that release: if the replica dies first, a claim left in progress for more than 10 minutes is taken over by the next replica that needs the volume. That replica asks the backend what became of the disk (EBS `DescribeVolumes`, GCE `disks.get`, or the `status` operation of a `csi-exec` plugin, see below) and records the volume as the backend reports it: attached where it says (`bound`) or nowhere (`available`), at the size it reports, or `failed` (to be provisioned again) when the disk is gone. When the backend cannot say (the `local` and `nfs` drivers, a plugin without `status`, a failed call, or a disk the backend is attaching, detaching, creating or deleting right now), it rolls the volume back to where it was instead. Either way it records a `volume_stale_claim` event (and logs it) naming the change, then makes its own change. Each provision claim carries a provision key (`desk-pv-` and 40 hex digits) that the backend gets as an idempotency key: the EBS `ClientToken`, or the `idempotency_key` of a `csi-exec` plugin's `provision` request; on GCE the disk's name plays that part, and a disk of that name that already exists is adopted (unless it is smaller than asked for). A provision claimed more than 10 minutes ago that never finished (its replica died during the backend call) is started again by the next replica that reconciles the volume under the same key, with a `volume_stale_claim` event, so the disk the first attempt made is adopted rather than made twice; so is a provision that failed, when it is retried for the same size, zone, class and driver. Only a provision claimed by v0.25, which carried no key, still records a `volume_orphan` event with what is known of the disk the first attempt may have left on the backend, so you can find and delete it. A drain fences the node's volumes, and an apply reconciles its volumes, before the new placements are published, so no agent starts a replica on a new node while the volume is still attached to the old one. Replicas pull volume records in the order they were written, using a sequence number Postgres assigns, not the replicas' clocks. A replica plans a volume change under its control-plane lock, marks it in progress, and lets the lock go while it claims the change in Postgres, calls the backend and settles the change, so other requests to that replica do not wait on Postgres or the backend; the in-progress record keeps them off that volume meanwhile. An apply or a drain that needs volume work plans the whole change first, does the volume work with the lock let go, and then plans the change again on what came of it, under the lock, before it is published.
- A `csi-exec` plugin is run as `<plugin> <op>` with the request as JSON in `DESK_CSI_REQUEST`, and answers JSON on standard output. Besides `provision` (which now carries `idempotency_key`: a plugin that honors it returns the volume it already made for that key), `attach`, `detach` and `expand`, it may implement `status`, whose request names the volume (`namespace`, `name`, `provider_id`, `node`, `generation`) and whose answer is `{"ok":true,"exists":true|false,"provider_id":"...","attached_node":"...","size_bytes":N}`. An answer without a boolean `exists` is taken as a plugin without `status`.
- A token revocation, or a secret set or deleted with `desk secret`, is written to the replica's own state store together with a queued copy for Postgres (an outbox in the state store), in one local transaction. The replica sends it at once and answers HTTP 200 when Postgres took it; when Postgres did not, it answers HTTP 202 with `"shared": false` (the CLI prints a warning), and keeps sending its queued writes, in order, every second until Postgres takes them, also across a restart. `desk_ha_outbox_depth` on `/metrics` counts the writes still queued. A queued secret write carries the shared version of the secret it was made on, and Postgres takes it only while the secret is still at that version: when another replica set or deleted the secret since, the queued write is dropped, the newer value is taken on this replica too, a `secret_write_superseded` event records it, and a request still waiting for it answers HTTP 409. So a write that waited in the queue never brings back an older value or a deleted secret; the first write to reach Postgres wins. A write to a secret the replica has never pulled (another replica made it after this one last pulled) is based on the version Postgres holds when the request arrives, read before the replica takes its lock; when Postgres cannot be reached then, it is based on none, so once it is sent it is dropped as superseded if the secret exists by then. When a change whose COMMIT got no answer turns out to have landed, the versions of the secrets it wrote are read again before later writes are based on them. A revoked token is refused by the replica that revoked it at once, and by the others once the revocation reached Postgres.
- Revoked tokens, secrets (deletions too) and assignment status are pulled the same way, in the order Postgres assigned their sequence numbers, so a replica whose clock is behind, or a write that commits long after it was stamped, cannot hide a revocation or a rotated secret from the other replicas. Each replica also checks Postgres for a token's revocation on every request, but its own pulled copy is what refuses the token while Postgres cannot be reached. Nodes are the one table still pulled by time: a live node heartbeats again within seconds, so a row a skewed clock hid is pulled with its next heartbeat.
- A job queued through one replica reaches its node's agent through whichever replica the agent heartbeats to. A heartbeat claims it atomically, so it is handed out once, and only that node may report its result, once. A job no agent has taken yet survives the leader's death; one an agent took is never sent again. Cron jobs are named `pgcron-<run id>` under `--pg-url`; results that agents still report for a v0.23 `cron-<id>` job are not taken for a run.
- Events, audit entries, live metrics and log tails are shared too (see [the audit chain](#3-tamper-evident-audit-chain--siem) for audit entries). Each replica copies the events and audit entries it records to Postgres about once a second, at most 500 of each per pass, so a backlog left by a Postgres outage is worked off over a few seconds (it also copies before it answers `GET /api/v1/events` or `/api/v1/audit`). Every replica lists them from there. Postgres keeps the newest 10,000 events, as the state store of each replica (and of a single `desk server`) does. An agent's live CPU and memory figures and its replicas' log tails are written to Postgres by the replica it heartbeats to (a log tail only when it changed), so `desk logs`, `GET /metrics` and the leader's autoscaler see every agent's, whichever replica it reports to. They are kept for an hour after the last report.
- Out-of-process operator registrations are shared too. `desk operator register|list|rm` with `--server` (or a context) go through `GET`/`POST /api/v1/operators` and `DELETE /api/v1/operators/<kind>`, which only a cluster-wide admin may use; the server fetches and checks the operator's schema, writes the registration to Postgres (a removal leaves a tombstone), and every replica pulls both in the order they were written. A registration whose COMMIT got no answer is answered HTTP 503 saying it may or may not have been taken; registering again is safe. Without `--pg-url` registrations stay in the server's state file, and `--state PATH` still edits a stopped server's file directly. On its first start with Postgres a replica uploads the registrations its state file already holds: a kind Postgres does not have is added, one with the same endpoint is kept, one removed through a running replica stays removed, and one registered at another endpoint stops the replica with a message naming both endpoints rather than pick one (remove the local one with `desk operator rm <kind> --state <file>`, or change the shared one through a running replica, then start it again). The custom resources an operator reconciles, and the secrets it returns, are shared like any other. The secrets it returns are kept, and shared, even when the apply they came with is refused, because the operator may already use them.
- Known limitations: the control-plane lock is still taken for a moment on the request path when a token's RBAC revision changed and to record the audit entry of a refused request. An apply that needs volume work asks its operators twice (once for each plan), and when the volume work changed what the second plan needs, that second plan does any remaining volume work with the lock held. An EBS `ClientToken` is honored for a limited time (about a day) and only for the same parameters: a provision retried later, or with another size or class, gets a new disk or an `IdempotentParameterMismatch` error, which leaves the volume `failed` for you to check. A GCE disk adopted by name keeps its size even when it is larger than asked for. The older-release checks in [Upgrading](#upgrading) cannot see a v0.24 standby that has written nothing in the last two minutes, and a replica stopped less than 30 seconds ago still counts as active. An older release started after the newer one does not run these checks; the newer replicas log it every 10 seconds until you stop it.

`scripts/smoke_ha.sh` runs two replicas on one Postgres with an agent on the standby and kills the leader while jobs are queued. It also races scales through both replicas (each applied or refused without a trace), and checks that a custom resource, its generated secret, a volume (including a record stamped long in the past, and a detach claimed and settled in the next two generations), a secret an operator returned with an apply that was refused, a token revoked through the other replica (including a revocation stamped at t=1, and one queued while the replica could not reach Postgres), a secret queued while cut off that must not overwrite the newer one the other replica set meanwhile, operator registrations (registered, removed and registered again through either replica, and a replica whose state file conflicts refusing to start), events, the audit log (and its verification), log tails and live metrics read the same through either replica. The Postgres proxy one replica talks through follows the wire protocol, so the test also drops the reply to a real COMMIT of a publish and of a volume claim: each is kept when its COMMIT landed, refused when it did not, and answered HTTP 503 when Postgres cannot be asked afterwards, after which both replicas show what Postgres holds. It also checks that the leader raises the required protocol.

### Upgrading

Every release from v0.26 speaks an HA protocol (v0.26 speaks protocol 1; v0.25 and older count as 0), which it records with its claim in `desk_replicas`, and the database records the protocol every replica must speak (`desk_ha_kv` key `protocol_version`). A replica refuses to start, naming what it found, when:

- the database requires a newer protocol than it speaks (a newer release already ran on it, so a downgrade needs a database backup from before);
- an active replica (one that renewed its claim in the last 30 seconds) speaks a protocol older than this release can run beside;
- the PostgreSQL leader lock is held by a session that is not a desk replica of this protocol (a v0.25 server, whose sessions carry no `application_name` of `desk p1`);
- or a server that registers no replica claim (v0.24 and older) wrote an audit entry in the last two minutes.

A running replica checks again about every 10 seconds: it stops (exit status 3) when the database requires a newer protocol than it speaks, and logs an older active replica it sees. The leader raises the required protocol to the lowest one the active replicas speak once they all speak it, and never lowers it.

From v0.25 to v0.26 the upgrade stops the world: v0.25 neither shares operator registrations nor claims volumes with provision keys, so v0.26 does not run beside it. Stop every v0.25 replica, wait 30 seconds (so their claims lapse), then start the v0.26 replicas; each uploads the operator registrations of its own state file on its first start (see above). From v0.26 on, an upgrade within one protocol is rolling: stop one replica, start the new release on its state file, wait until it is healthy, and go on to the next. A release that raises the protocol is also started replica by replica while the older one still runs, as long as it can run beside it; the database requires the new protocol only once every replica speaks it, and from then on the older release refuses to start on it. Stop every v0.24 replica before you start the first v0.25 or later one: v0.24 replicas neither claim volume changes in the shared ledger, nor number the rows they share in the order they wrote them, nor append audit entries to the new chain. The first v0.25 or later replica numbers the rows v0.24 wrote, so none is lost.

### Zero-Downtime Master Key Rotation
```bash
desk secret rewrap --kms-key "aws-kms://arn:aws:kms:us-east-1:123456789012:key/new-kek"
```

## 2. Policy-as-Code Admission Guardrails

Enforce cluster-wide security & supply-chain rules via `--policy /etc/desk/org-policy.dcf` (returns HTTP 422 and logs `denied_policy` on violation):

```dcf
require_read_only_rootfs = true
require_non_root = true
require_no_new_privileges = true
require_sandbox = true
allowed_sandboxes = ["gvisor", "kata", "firecracker"]
require_signed_images = true
require_slsa_provenance = true
allowed_registries = ["ghcr.io/myorg/"]
required_labels = ["owner", "tier"]
max_replicas_per_workload = 50
forbid_host_network = true
```

## 3. Tamper-Evident Audit Chain & SIEM

Every control-plane action is SHA-256 hash-chained (`prev_hash` → `entry_hash`) in the replica's SQLite state store and streamed asynchronously to `--audit-webhook`. Under `--pg-url` each replica also appends its entries, about once a second, to one shared chain in PostgreSQL (appends are serialized, and an entry copied twice is kept once); `desk audit` lists that chain through any replica, and `--verify` checks the replica's own chain and then the shared one:

```bash
desk audit --verify --server https://cp.corp.internal:7443 --token "$DESK_TOKEN"
```

Under `--pg-url` the shared chain this version appends to starts afresh, from `genesis`, on the upgrade from v0.24. The entries v0.24 replicas appended before are kept as a legacy segment. v0.24 replicas did not serialize their appends, so that segment can fork without anyone having tampered with it. `GET /api/v1/audit/verify` checks it as a chain of its own and reports the result under `legacy`; it does not fail the verification.

Each replica copies its entries (and its events) under its own origin: a random name kept in its state store, which only one running process may hold, claimed and renewed in the `desk_replicas` table. Each claim names the host and state file of the process that holds it, and that process keeps an exclusive lock on `<state file>.ha-origin.lock` while it runs. A restarted replica that takes that lock, on the same host and state file as the claim names, has proven its previous process is gone and takes the origin over at once. A replica whose origin was renewed in the last 30 seconds by a process it cannot prove is gone (one started from a copy of the same state store) takes a new origin at once. So does one whose state store is older than what Postgres already holds under its origin (it was restored from a backup), and one whose claim another process took over. Then only the entries it records from then on are copied, never twice under one name. A state store moved to another host or path and started again within 30 seconds of its previous process's last renewal is taken for such a copy, so it takes a new origin too, and the entries the previous process had not copied yet are not copied.

## 4. Multi-Region Progressive Rollouts & Rolling Node Maintenance

```bash
# Check health across global fleet
desk federation status federation.dcf

# Progressive wave rollout (us-east -> eu-west -> ap-south) with automatic rollback on failure
desk federation rollout federation.dcf cluster.dcf

# Zero-downtime PDB-safe rolling maintenance across worker nodes
desk upgrade --server https://us-east.corp.internal:7443 --token "$DESK_TOKEN"
```

## 5. Edge Ingress (HTTP/2 + HTTP/3 + IPv6 Dual-Stack + Multi-Tenant SNI)

```bash
desk ingress \
  --server https://cp.corp.internal:7443 \
  --token "$DESK_TOKEN" \
  --bind :: \
  --port 443 \
  --tls-dir /etc/desk/certs \
  --http2 --http3 \
  --proxy-protocol \
  --acme-auto \
  --rate-limit 1000
```
