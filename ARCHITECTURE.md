# Desk Architecture

`desk` is structured around clean internal seams so a zero-config single-node developer workflow scales cleanly to multi-node fleets, operators, and HA control planes:

1. **Manifest & Schema Layer (`schemas/`, `core/spec.dyn`)**
   - Canonical `.schema.dcf` schemas are embedded into the binary via `schemas/embed.dyn` (single source of truth).
   - Composed manifests (`use` / `extend`) are validated, default-resolved, semantically checked, and fingerprinted with SHA-256 template hashes (so pure scaling avoids unnecessary restarts).
2. **`StateStore` (`core/store.dyn`, `core/crypto.dyn`)**
   - Default backend: embedded SQLite (`vendor/sqlite`, WAL mode) storing revisions, live instances, audit events, and ChaCha20-Poly1305 AEAD-encrypted secrets (using a 0600 `master.key`).
   - Phase 3 seam: drop in Postgres or Raft-replicated SQLite for HA control planes.
3. **`RuntimeDriver` (`core/runtime.dyn`)**
   - `ProcessDriver`: spawns workloads in isolated POSIX process groups with redirected log files and graceful `SIGTERM` → `SIGKILL` draining.
   - `OciCliDriver`: auto-detects `podman`, `docker`, or `nerdctl` for OCI containers with memory limits, port bindings, env/secret injection, and host volumes.
4. **Planner, Probes, Reconciler & Ingress (`core/plan.dyn`, `core/probe.dyn`, `core/reconciler.dyn`, `core/ingress.dyn`)**
   - Computes deterministic desired-vs-actual plans (`Create`, `Update`, `Scale`, `Delete`, `Unchanged`).
   - Runs `http`, `tcp`, and `exec` readiness probes before cutting over rolling updates; exec probes of container workloads run inside the container (`podman exec`), on start and on every agent refresh.
   - Serves built-in local HTTP reverse proxy routing (`Host` + longest `path` prefix) in `desk dev`.
5. **Phase 2 & 3 Extensibility Seams**
   - **Multi-node (`desk server` + `desk agent`):** mTLS control plane API, bin-packing scheduler, WireGuard mesh, embedded DNS, auto-ACME TLS.
   - **Operators & Providers:** Out-of-process binaries exposing `GET /schema` (`.schema.dcf` CRD registration) and `POST /reconcile`, reconciling `cluster.resources` into managed workloads/volumes/secrets.
