# desk

**DCF-native container & workload orchestrator** written in pure [Dyn](https://github.com/17robots/dyn).

Single ~1.3 MB native binary uniting local dev hot-reload, Kubernetes-scale multi-node scheduling (`O(N + R log N)`), AEAD-encrypted secrets, CRD operators, built-in k9s-style TUI, WireGuard mesh, RBAC, GitOps, multi-node edge ingress, and PostgreSQL HA control-plane leader election — with zero YAML/Helm sprawl and full `dcf lsp` autocomplete.

> Works **100% standalone** on a laptop, bare-metal servers, or any cloud VMs — and pairs seamlessly with [`dam`](../dam) when you want DCF-native IaC too.

---

## Highlights

- **Typed DCF Manifests + `dcf lsp`:** Embedded `.schema.dcf` validation with `use`/`extend` composition (no Helm/Kustomize YAML). Run `desk schemas` or `desk init` for instant editor autocomplete & diagnostics.
- **Workloads & Modes:** OCI containers (`podman`/`docker`/`nerdctl`) and native POSIX processes; `mode = service | daemon | job`; `init_cmd`; `security { run_as_non_root, read_only_rootfs, drop_caps }`; HTTP/TCP/exec probes; rolling surge updates & instant `desk rollback`.
- **Kubernetes-Scale Scheduler & Control Plane:** Binary min-heap bin-packing + anti-affinity scheduler (10,000 pods across 1,000 nodes in <15ms), native TLS 1.3 `desk server` + `desk agent`, live cgroup v2 CPU autoscaling, self-healing node-failure rescheduling, graceful `cordon`/`uncordon`/`drain`, and Karpenter-style `--node-provider` cloud VM auto-provisioning.
- **Control-Plane HA & Observability:** PostgreSQL HA leader election (`--pg-url`, `pg_try_advisory_lock`), Prometheus `GET /metrics`, built-in `desk ui` (k9s-style TUI with live CPU/RAM & interactive `+`/`-`/`R`), and remote `desk logs`/`scale`/`restart`/`history`/`rollback`.
- **Security & Networking:** AEAD-encrypted secrets synced least-privilege from `desk server` to assigned workers, cryptographically signed HMAC-SHA256 per-subject RBAC tokens (`desk token mint`) enforced across `read`/`apply`/`admin`, built-in multi-node edge load balancer (`desk ingress`), cross-node container DNS, and WireGuard mesh (`desk mesh`).
- **Operators / CRDs & Declarative Bindings:** Built-in `postgres` CRD + external HTTP operators (including `dam-operator-bridge` for AWS/GCP/Cloudflare) + one-line `bind = ["postgres.main"]` auto-wiring.

---

## Quickstart

```bash
# Build & install to ~/.local/bin/desk (+ install schemas for dcf lsp)
just install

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

## Documentation

- **Configuration & CLI Reference:** [docs/CONFIG.md](docs/CONFIG.md)
- **Architecture:** [ARCHITECTURE.md](ARCHITECTURE.md)
- **Full-Stack Runnable Demo (`dam` + Podman + `desk`):** [examples/fullstack_demo/demo.sh](examples/fullstack_demo/demo.sh)

## Development

```bash
just check    # Typecheck all Dyn packages
just test     # Validate DCF schemas + run all unit tests
just verify   # Full build + single-node, multi-node & phase 3 smoke suites
just install  # Build optimized release binary and install to ~/.local/bin
```
