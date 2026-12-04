# desk

**DCF-native container & workload orchestrator** written in pure **Dyn**.

`desk` replaces sprawling Kubernetes YAML + Helm templates with typed, composable [DCF 0.5](https://17robots.github.io/dcf/) manifests (`use` / `extend` + `.schema.dcf` validation) compiled into a single native binary.

## Features (Phase 1 MVP)

- **DCF-first manifests:** Workload-centric `.dcf` files validated against embedded `schemas/*.schema.dcf` (`cluster`, `workload`, `probe`, `rbac`, `resource`).
- **Two `RuntimeDriver` implementations:**
  - `process`: native POSIX process groups with log capture & graceful drain (`SIGTERM` → `SIGKILL`).
  - `oci`: auto-detects `podman`, `docker`, or `nerdctl` for OCI containers.
- **SQLite `StateStore` (WAL mode):** Full revision history, `desk rollback`, desired-vs-actual diffing, and audit events.
- **Encrypted secrets at rest:** ChaCha20-Poly1305 AEAD (`desk secret set/get/list/rm`) injected only at workload launch.
- **Health probes:** Native `http`, `tcp`, and `exec` readiness probes.
- **Built-in local HTTP ingress:** `desk dev` applies your cluster and serves host + longest-prefix path routing on `:8080`.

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
