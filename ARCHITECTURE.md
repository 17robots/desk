# Desk Architecture

`desk` is structured around clean internal seams so a zero-config single-node developer workflow scales cleanly to multi-node fleets, operators, and HA control planes:

1. **Manifest & Schema Layer (`schemas/`, `core/spec*.dyn`)**
   - Canonical `.schema.dcf` schemas are embedded into the binary via `schemas/embed.dyn` (single source of truth).
   - Composed manifests (`use` / `extend`) are validated, default-resolved, semantically checked, and fingerprinted with SHA-256 template hashes (so pure scaling avoids unnecessary restarts).
2. **`StateStore` (`core/store.dyn`, `core/crypto.dyn`)**
   - Default backend: embedded SQLite (the system `libsqlite3`, WAL mode) storing revisions, live instances, audit events, and ChaCha20-Poly1305 AEAD-encrypted secrets (using a 0600 `master.key`).
   - HA control planes: `desk server --pg-url` (or `DESK_PG_URL`) keeps cluster state in Postgres (`core/ha_postgres.dyn`).
3. **Runtimes (`core/runtime.dyn`, `core/runtime_oci.dyn`)**
   - `runtime_start` / `runtime_inspect` / `runtime_stop` / `runtime_exec` dispatch on the workload's `runtime`.
   - `process`: spawns workloads in isolated POSIX process groups with redirected log files and graceful `SIGTERM` → `SIGKILL` draining.
   - `oci`: auto-detects `podman`, `docker`, or `nerdctl` for OCI containers with memory limits, port bindings, env/secret injection, and host volumes; `crun`/`runc` bundles and containerd (`ctr`) are handled in `core/runtime_oci.dyn`.
4. **Planner, Probes, Reconciler & Ingress (`core/plan.dyn`, `core/probe.dyn`, `core/reconciler*.dyn`, `core/ingress*.dyn`)**
   - Computes deterministic desired-vs-actual plans (`Create`, `Update`, `Scale`, `Delete`, `Unchanged`).
   - Runs `http`, `tcp`, and `exec` readiness probes before cutting over rolling updates. The start/rollout path and every agent refresh pass share one entry point (`run_instance_probe`), so a replica is always probed at the same target: exec probes of container workloads run inside the container (`podman exec`); `tcp`/`http` probes dial the replica's published host port on `127.0.0.1` (its own ephemeral port for extra/surge replicas), or, for a port the container does not publish, run inside the container through the runtime CLI (`resolve_probe_target`). `desk exec` uses the same per-runtime exec argv (`container_exec_argv`: `podman`/`docker`/`nerdctl`/`crun`/`runc exec`, `ctr -n desk tasks exec`) and never runs a container instance's command on the host.
   - Serves built-in local HTTP reverse proxy routing (`Host` + longest `path` prefix) in `desk dev`.
5. **Multi-Node, Operators & Extensions**
   - **Multi-node (`desk server` + `desk agent`):** mTLS control plane API, bin-packing scheduler, WireGuard mesh, embedded DNS, auto-ACME TLS.
   - **Operators & Providers:** Out-of-process binaries exposing `GET /schema` (`.schema.dcf` CRD registration) and `POST /reconcile`, reconciling `cluster.resources` into managed workloads/volumes/secrets.
