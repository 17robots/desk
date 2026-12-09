# desk

**DCF-native container & workload orchestrator** written in pure [Dyn](https://github.com/17robots/dyn).

Single ~1.3 MB native binary uniting local dev hot-reload, Kubernetes-scale multi-node scheduling (`O(N + R log N)`), AEAD-encrypted secrets, CRD operators, built-in k9s-style TUI, WireGuard mesh, RBAC, GitOps, multi-node edge ingress, and PostgreSQL HA control-plane leader election — with zero YAML/Helm sprawl and full `dcf lsp` autocomplete.

> Works **100% standalone** on a laptop, bare-metal servers, or any cloud VMs — and pairs seamlessly with [`dam`](../dam) when you want DCF-native IaC too.

---

## Highlights

- **Typed DCF Manifests + `dcf lsp`:** Embedded `.schema.dcf` validation with `use`/`extend` composition (no Helm/Kustomize YAML). Run `desk schemas` or `desk init` for instant editor autocomplete & diagnostics.
- **Workloads, Canary Rollouts & Supply-Chain Verification:** OCI containers (`podman`/`docker`/`nerdctl`) and native POSIX processes; `mode = service | daemon | job`; `init_cmd`; `security { run_as_non_root, read_only_rootfs, drop_caps }`; weighted **canary traffic splitting with 5xx circuit-breaker auto-rollback**; pull-time **Ed25519 `verify_key` image verification** (local `.draw/*.sig.json` + OCI 1.1 registry with Bearer auth); HTTP/TCP/exec probes; rolling surge updates & instant `desk rollback`.
- **Kubernetes-Scale Scheduler, HPA & Disruption Budgets:** Binary min-heap bin-packing + anti-affinity scheduler (10,000 pods across 1,000 nodes in <15ms), native TLS 1.3 `desk server` + `desk agent`, live **CPU & memory HPA with cooldown** (`target_cpu`, `target_memory_mib`, `cooldown`), **Pod Disruption Budgets (`min_available`)** enforced on `desk drain`, self-healing node-failure rescheduling, and Karpenter-style `--node-provider` cloud VM auto-provisioning.
- **Control-Plane HA, Audit & Encrypted Backups:** PostgreSQL HA leader election (`--pg-url`), **immutable RBAC audit log** (`desk audit`, `GET /api/v1/audit`), **S3-backed AEAD-encrypted volume snapshots** (`desk snapshot push / restore`), Prometheus `GET /metrics`, built-in `desk ui` (k9s-style TUI), and remote `desk logs`/`exec`/`scale`/`restart`/`history`/`rollback`.
- **Security, L3/L4 Policies & Streaming TLS Ingress:** AEAD-encrypted secrets with automatic zero-reapply rotation reload, signed HMAC-SHA256 per-subject RBAC tokens (`desk token mint`), declarative L3/L4 network policies (`desk netpol --apply`, `desk agent --enforce-netpol`), multi-node edge load balancer (`desk ingress`) supporting **HTTP/HTTPS + WS/WSS + SSE + in-place live TLS cert hot-reload & ACME renewal**, embedded UDP DNS, and real X25519 WireGuard mesh (`desk mesh`).
- **Operators / CRDs & Declarative Bindings:** Built-in `postgres` & `redis` CRDs + external HTTP operators (including `dam-operator-bridge` for AWS/GCP/Cloudflare) + one-line `bind = ["postgres.main"]` auto-wiring.

---

## Quickstart

```bash
# Build & install to ~/.local/bin/desk (+ install schemas for dcf lsp)
just install

# Upgrade later to the newest release (SHA-256 verified; mise installs use `mise upgrade`)
desk self-update            # or: desk self-update --check, desk self-update 1.2.3

# Scaffold or convert an existing Docker Compose app
desk init cluster.dcf
# or: desk import docker-compose.yml -o cluster.dcf

# Validate, preview diff, and run locally with hot-reload + ingress + autoscaler
desk validate cluster.dcf
desk diff cluster.dcf
desk dev cluster.dcf --port 8080

# Inspect & manage
desk get all
desk ui
desk logs web --ns app -f
desk scale web 3 --ns app
desk history && desk rollback 1
desk down
```

### Multi-Node Quickstart

```bash
# Control plane (add --tls-cert/--tls-key for TLS 1.3, --pg-url for Postgres HA)
desk server --port 7443 --token my-cluster-secret

# Worker nodes
desk agent --server http://127.0.0.1:7443 --token my-cluster-secret --name worker-1 --labels "{ zone = a }"
desk agent --server http://127.0.0.1:7443 --token my-cluster-secret --name worker-2 --labels "{ zone = b }"

# Multi-node edge ingress load balancer
desk ingress --server http://127.0.0.1:7443 --token my-cluster-secret --port 8080

# Context, RBAC tokens, deploy, drain
desk context set prod --server http://127.0.0.1:7443 --token my-cluster-secret
desk context use prod
desk secret set jwt_secret "s3cr3t" --ns app
desk apply cluster.dcf
desk drain worker-1
```

---

## Enterprise Capabilities (v0.14–v0.15)

- **Policy-as-Code Admission Engine**: `policies { ... }` & `desk server --policy` (HTTP 422 + `denied_policy` audit).
- **Kubernetes YAML & Helm Importer**: `desk import k8s.yaml` and `desk import --helm ./chart -f values.yaml`.
- **External KMS (`DESK_KMS_KEY`) + `desk secret rewrap`**: Vault Transit, AWS KMS, and GCP Cloud KMS.
- **Tamper-Evident SHA-256 Audit Chain + SIEM & OTLP**: `desk audit --verify`, `--audit-webhook`, and `--otlp-endpoint`.
- **Multi-Region Federation, IPv6 Dual-Stack & Rolling Upgrades**: `desk federation rollout`, `desk ingress --bind ::`, and PDB-safe `desk upgrade`.
- **Embedded Enterprise Web Console**: `desk server --ui` serves a zero-dependency management console at `/ui`.
- **Quick Install**: `curl -fsSL https://raw.githubusercontent.com/17robots/desk/main/scripts/install.sh | bash`

## Upgrading

Upgrade the server and agents in place: state databases from earlier releases (revisions, secrets, ingress routes) keep working. Behaviour you may notice:

- **On the server, bare secret names no longer fall back to the server's environment or files; create them with `desk secret set`.** A workload whose secret is missing from desk's store does not start and shows `secret <ns>/<name> not found`. Local mode (`desk apply`, `desk dev`) keeps the environment/file/`dial` fallback.
- **`env://` and `file://` secret references read the server's host.** Adding or changing one (or a `dial://` reference without a namespace) needs `admin` on `"*"`; `dial://<ns>/...` needs `apply` in `<ns>`. References to the server's own credentials (`env://DESK_TOKEN`, `DESK_PG_URL`, `DESK_*_WEBHOOK`, `DESK_OIDC_*`, `DIAL_*` ...) or to its state directory and `/proc` are refused for everyone. See [Secret References](docs/CONFIG.md#secret-references).
- **OIDC-only servers** (`--oidc-*` without `--token`) no longer generate a master token; start the first one with `--bootstrap-subject <oidc-subject>`. A server that already stored a token keeps it. See [OIDC-only clusters](docs/multinode.md#oidc-only-clusters).
- **`DESK_TOKEN` no longer overrides a saved context's token.** Order: `--token`, the context's token, then `DESK_TOKEN`.
- **Names are validated on submitted manifests only.** A running revision with names the current rules reject (e.g. a workload `Api.v2`) keeps scheduling, routing and scaling; the server logs a warning at start, and the next apply must rename them.
- **A failed job is not re-run** by later applies or `desk dev` until its spec changes, as on agents.
- **Namespace-scoped readers** see only their own node/DNS counts in `desk status` and only ids and times in `desk history`.

## Documentation

- **Enterprise Production Guide:** [docs/ENTERPRISE.md](docs/ENTERPRISE.md)
- **Migrating from Kubernetes & Helm:** [docs/MIGRATING_FROM_KUBERNETES.md](docs/MIGRATING_FROM_KUBERNETES.md)
- **Benchmarks & Chaos Engineering Proof:** [BENCHMARKS.md](BENCHMARKS.md)
- **Configuration & CLI Reference:** [docs/CONFIG.md](docs/CONFIG.md)
- **Architecture:** [ARCHITECTURE.md](ARCHITECTURE.md)
- **Full-Stack Runnable Demo (`dam` + Podman + `desk`):** [examples/fullstack_demo/demo.sh](examples/fullstack_demo/demo.sh)

## Development

```bash
just check    # Typecheck all Dyn packages
just test     # Validate DCF schemas + run all unit tests
just verify   # Full build + single-node & multi-node smoke suites (scripts/smoke*.sh)
just install  # Build optimized release binary and install to ~/.local/bin
```
