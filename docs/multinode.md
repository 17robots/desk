# Multi-Node, Mesh, TLS & GitOps

The same `desk` binary runs the control plane server, worker node agents, multi-node edge ingress, and GitOps controller.

## Control Plane & Worker Agents

Start the control plane server (with SQLite or PostgreSQL state via `--pg-url`):

```bash
desk server --port 7443 --token "$MASTER_TOKEN" --tls-cert cert.pem --tls-key key.pem
```

Join worker nodes with capacity, scheduling labels, embedded live UDP DNS, and automated WireGuard mesh sync:

```bash
desk agent \
  --server https://cp.example.com:7443 \
  --token "$MASTER_TOKEN" \
  --name worker-1 \
  --address 10.0.1.11 \
  --labels "env=prod,az=a,tier=app" \
  --cpu 4000 \
  --memory 4294967296 \
  --dns-port 15353 \
  --mesh-conf /etc/wireguard/wg0.conf
```

Each agent automatically generates and persists a real RFC 7748 X25519 WireGuard keypair, receives a collision-free `10.200.x.y/16` overlay IP from the control plane, serves live round-robin `A` and `SRV` records when `--dns-port` is set, and runs remote `desk exec` commands over its outbound heartbeat pull-channel (no inbound ports required on worker nodes behind NAT).

### Node Credentials

An agent joins with the cluster `--token` (or a token whose subject has `admin` on `"*"`, including an OIDC token). On registration the control plane returns a per-node credential, `dskn.<node>.<hmac>`, derived from the master token (on an OIDC-only server, from a key derived from the cluster master key). The agent then uses it for heartbeats, `desk exec` results and network-policy pulls, and never heartbeats with the join token. Nothing changes on the command line: `desk agent --token "$MASTER_TOKEN"` still works.

If the server is not reachable yet, or rejects the registration, the agent retries with backoff (1s, 2s, 4s ... capped at 30s) until it joins, so agents and the server can start in any order. If the server later rejects a heartbeat's credential (401/403), the agent registers again.

A node credential is bound to its node name:

- It can only heartbeat, register or report exec results for that node.
- Heartbeats only return the secrets referenced by workloads assigned to that node.
- An exec job can only be answered by the node it was dispatched to, and only once.
- The credential is refused on every user endpoint (status, apply, secrets and so on).

For mixed-version upgrades the master token is still accepted on agent endpoints. Rotating the master token invalidates every node credential. Restart the agents with the new token so they re-register and get new credentials.

Exec jobs are bound to the subject that created them. Only that subject (or the master token) can poll the result; anyone else gets `404`.

Re-registering a node (an agent restart) keeps it cordoned if it was cordoned. Run `desk uncordon` to put it back in service.

A heartbeat may only report the instances assigned to the reporting node. Their namespace and workload are taken from the assignment, never from the payload, so one node cannot feed another node's or namespace's logs or CPU metrics (which drive the autoscaler). Other statuses are dropped and counted in `desk_ignored_heartbeat_statuses_total`.

### OIDC-only Clusters

A server started with `--oidc-issuer`/`--oidc-jwks-url` and without `--token` has no master token. To set one up:

1. Start the server with the OIDC subject that may bootstrap the cluster:

   ```bash
   desk server --oidc-issuer https://idp.example.com --oidc-jwks-url https://idp.example.com/jwks \
     --oidc-audience desk --bootstrap-subject ops@example.com   # or DESK_BOOTSTRAP_SUBJECT
   ```

   Without `--token`, without `--bootstrap-subject` and with no applied revision, the server refuses to start and says how to bootstrap.
2. Join agents with an OIDC token of that subject (later: of any subject with `admin` on `"*"`): `desk agent --server URL --token "$OIDC_JWT" --name worker-1`. Until the first revision exists, the bootstrap subject may register nodes. The agent receives a node credential and heartbeats with it, so the short-lived OIDC token is only needed to join. Node credentials are signed with a key derived from the cluster master key (`master.key`, 0600, created in the state directory on first start, or `DESK_MASTER_KEY` shared by HA replicas), so they survive restarts.
3. Apply the first manifest as that subject. Give it (or another subject) `admin` on `namespaces = ["*"]` in the manifest's `rbac` block: after the first revision, the bootstrap subject has no special rights and normal RBAC applies, and `--bootstrap-subject` may be dropped.

An OIDC server that already stored a join token (every earlier version generated one when `--token` was not given) keeps using it, so existing agents and node credentials stay valid after an upgrade.

Configure a reusable CLI context in `~/.desk/config.dcf`:

```bash
desk context set prod --server https://cp.example.com:7443 --token "$MASTER_TOKEN"
desk context use prod
desk nodes
desk apply deploy/prod.dcf
desk exec api -- /bin/sh -c "id"
desk logs -f api
```

## Scheduling, Self-Healing, Secret Rotation & Auto-Rollback

- Workloads spread across healthy worker nodes respecting CPU/memory capacity, label selectors, and anti-affinity.
- When a worker misses heartbeats past `--node-ttl` (default `30`s), the control plane marks it `not_ready` and automatically reschedules its replicas onto surviving nodes.
- Rotating a cluster secret (`desk secret set ...`) folds the new secret digest into `spec_hash` and automatically rolls only the workloads referencing that secret.
- `desk cordon <node>`, `desk uncordon <node>`, and `desk drain <node>` handle zero-downtime maintenance.
- `desk rollout status` reports rollout progress and automatic rollback state if a revision fails readiness checks before `ready_timeout`.

## WireGuard Mesh, Live UDP DNS & Network Policies

Every joined worker node has a real X25519 public key and persistent `10.200.x.y` overlay IP. Declare L3/L4 isolation directly on workloads (`allow_from = ["api", "admin/migrator"]`) or via cluster `network_policies`:

```bash
desk dns
desk mesh
desk mesh config worker-1 > /etc/wireguard/wg0.conf
desk netpol --nft
```

## Edge Ingress (HTTP/1.1, WebSocket, SSE & ACME TLS)

Run the multi-node edge reverse proxy with full header forwarding, full-duplex WebSocket (`101 Switching Protocols`), unbuffered SSE (`text/event-stream`), automatic upstream failover retry across healthy replicas, and built-in RFC 8555 ACME v2 HTTP-01 TLS provisioning:

```bash
desk ingress \
  --server https://cp.example.com:7443 \
  --token "$MASTER_TOKEN" \
  --port 443 \
  --acme-domain app.example.com \
  --acme-email ops@example.com
```

## Signed RBAC Tokens

Declare roles and bindings in `cluster.dcf`:

```dcf
rbac {
  roles = [
    { name = deployer, namespaces = [app], permissions = [read, apply] }
    { name = viewer, namespaces = [app], permissions = [read] }
  ]
  bindings = [
    { subject = "ci-bot", role = deployer }
  ]
}
```

Mint an HMAC-signed per-subject token:

```bash
desk token mint ci-bot --token "$MASTER_TOKEN"
```

Every request with a subject token is checked against the namespaces in that subject's roles. Adding `env://` or `file://` secret references needs a cluster-wide admin, and references to the server's own credentials and state directory are refused for everyone (see [CONFIG.md, Secret References](CONFIG.md#secret-references)). Changes made by `desk apply` are authorized against the currently active `rbac` block, not the submitted one. Cluster-wide operations (`desk nodes`, `desk down`, `desk drain`, the audit log) need a role on `namespaces = ["*"]`. Subjects named `admin` or `root` have no implicit privileges. See [CONFIG.md §5](CONFIG.md#5-role-based-access-control-rbac) for the full rules.

## GitOps Sync Controller

Continuously reconcile a cluster directly from a Git repository:

```bash
desk gitops deploy/prod.dcf
# Or run a single sync pass in CI:
desk gitops deploy/prod.dcf --once
```
