# desk

**DCF-native container & workload orchestrator** written in pure **Dyn**.

`desk` replaces sprawling Kubernetes YAML + Helm templates with typed, composable [DCF 0.5](https://17robots.github.io/dcf/) manifests (`use` / `extend` + `.schema.dcf` validation) compiled into a single native binary.

## Features (Phases 1–3 + Built-in TUI)

- **DCF-first manifests:** Workload-centric `.dcf` files validated against embedded `schemas/*.schema.dcf` (`cluster`, `workload`, `probe`, `rbac`, `resource`).
- **Custom Resources & Operators:**
  - Built-in reference **`postgres` operator** (schema-validated CRD → managed workload + auto-generated AEAD password secret + persistent volume).
  - Out-of-process **HTTP Operator plugins** (`desk operator register <kind> <http://endpoint>` speaking `GET /schema` + `POST /reconcile`).
- **`kubectl`-style CLI + `~/.desk/config.dcf` Contexts:**
  - `desk context set|use|list|current`, `desk get <workloads|instances|pods|nodes|resources|secrets|dns|events|operators|all>`, `desk describe <target>`, `desk exec <workload> -- <cmd>`.
- **Built-in `k9s`-style interactive TUI (`desk ui` / `desk top`):**
  - Full-screen terminal dashboard using `std/terminal` with live auto-refresh, tab switching (`1-6`/`Tab`), describe drawer (`Enter`/`d`), and log tailing (`l`) — works on both local and remote multi-node clusters.
- **Two `RuntimeDriver` implementations:**
  - `process`: native POSIX process groups with log capture & graceful drain (`SIGTERM` → `SIGKILL`).
  - `oci`: auto-detects `podman`, `docker`, or `nerdctl` for OCI containers.
- **Multi-node control plane & worker agents (`desk server` + `desk agent`):**
  - Bearer-token authenticated HTTP API (`/api/v1/nodes`, `/api/v1/apply`, `/api/v1/status`, `/api/v1/dns`, `/api/v1/resources`, `/api/v1/events`, `/api/v1/down`).
  - Pull-based node agent reconciliation loop with heartbeat health reporting & automatic crash restart.
  - Bin-packing + anti-affinity spread + node label-selector scheduler.
  - Cluster service discovery DNS records (`<workload>.<namespace>.cluster.local`).
- **Rollout hooks & Cron schedules:** `rollout.before_switch` pre-cutover migration hooks + 5-field cron expression evaluator.
- **SQLite `StateStore` (WAL mode) & Encrypted Secrets:** Full revision history, `desk rollback`, ChaCha20-Poly1305 AEAD secrets at rest (`0600` `master.key`), `http`/`tcp`/`exec` health probes, and local HTTP ingress (`desk dev`).

## Quick Start

```bash
# Validate schemas and examples
just schemas

# Run unit tests & build ./build/desk
just test
just build

# Validate and inspect a composed cluster manifest
./build/desk validate examples/prod_cluster.dcf
./build/desk resolve examples/prod_cluster.dcf

# Apply the zero-config local demo and serve ingress on http://127.0.0.1:8080
./build/desk dev examples/local.dcf
```

## CLI Reference

| Command | Description |
| --- | --- |
| `desk ui\|top [--once]` | Built-in interactive `k9s`-style terminal dashboard |
| `desk get <type> [--ns NS]` | List `workloads`, `instances`/`pods`, `nodes`, `resources`, `dns`, `events`, `secrets`, `operators`, or `all` |
| `desk describe <target>` | Detailed view of a workload, node (`node/NAME`), or custom resource (`postgres/NAME`) |
| `desk exec <workload> -- <cmd>` | Run a command inside a running workload instance |
| `desk context list\|set\|use\|current` | Manage cluster contexts in `~/.desk/config.dcf` |
| `desk operator list\|register\|rm` | Manage built-in & external HTTP CRD/Operator plugins |
| `desk validate <cluster.dcf>` | Validate manifest against DCF schemas & semantic rules |
| `desk resolve <cluster.dcf>` | Print flattened canonical DCF with defaults applied |
| `desk diff <cluster.dcf>` | Show desired-vs-actual plan (`create`, `update`, `scale`, `delete`) |
| `desk apply <cluster.dcf>` | Reconcile workloads, verify health probes, record revision |
| `desk status` | Inspect active revision, live instances, health, and ports |
| `desk history` | List stored cluster revisions |
| `desk logs <workload> [--ns NS] [--tail N]` | Read instance logs |
| `desk rollback [rev]` | Restore a previous revision and reconcile |
| `desk down` | Gracefully stop all managed workloads |
| `desk secret set\|get\|list\|rm` | Manage ChaCha20-Poly1305 encrypted secrets |
| `desk dev <cluster.dcf>` | Apply cluster and run local HTTP ingress reverse proxy |
| `desk server [--port 7443]` | Run multi-node control plane API server |
| `desk agent --server URL --token TOK --name NODE` | Join cluster as a worker node agent |
| `desk nodes [--server URL --token TOK]` | List registered cluster nodes and capacity |
| `desk dns [--server URL --token TOK]` | List cluster service discovery DNS records |
