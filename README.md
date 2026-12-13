# desk

**DCF-native container & workload orchestrator** written in pure [Dyn](https://github.com/17robots/dyn).

Single ~1.3 MB native binary uniting local dev hot-reload, Kubernetes-scale multi-node scheduling (`O(N + R log N)`), AEAD-encrypted secrets, CRD operators, built-in k9s-style TUI, WireGuard mesh, RBAC, GitOps, multi-node edge ingress, and PostgreSQL HA control-plane leader election — with zero YAML/Helm sprawl and full `dcf lsp` autocomplete.

> Works **100% standalone** on a laptop, bare-metal servers, or any cloud VMs — and pairs seamlessly with [`dam`](https://github.com/17robots/dam) when you want DCF-native IaC too. See [`starter-stack`](https://github.com/17robots/starter-stack) for a 7-stage progressive walkthrough.

![Desk Web Console](https://17robots.github.io/screenshots/desk.png)

---

## Highlights

- **Typed DCF Manifests + `dcf lsp`:** Embedded `.schema.dcf` validation with `use`/`extend` composition (no Helm/Kustomize YAML). Run `desk schemas` or `desk init` for instant editor autocomplete & diagnostics.
- **Workloads, Canary Rollouts & Supply-Chain Verification:** OCI containers (`podman`/`docker`/`nerdctl`) and native POSIX processes; `mode = service | daemon | job`; `init_cmd`; `security { run_as_non_root, read_only_rootfs, drop_caps }`; weighted **canary traffic splitting with 5xx circuit-breaker auto-rollback**; pull-time **Ed25519 `verify_key` image verification** (local `.draw/*.sig.json` + OCI 1.1 registry with Bearer auth); HTTP/TCP/exec probes; rolling surge updates & instant `desk rollback`.
- **Kubernetes-Scale Scheduler, HPA & Disruption Budgets:** Binary min-heap bin-packing + anti-affinity scheduler (10,000 pods across 1,000 nodes in <15ms), native TLS 1.3 `desk server` + `desk agent`, live **CPU & memory HPA with cooldown** (`target_cpu`, `target_memory_mib`, `cooldown`), **Pod Disruption Budgets (`min_available`)** enforced on `desk drain`, self-healing node-failure rescheduling, and Karpenter-style `--node-provider` cloud VM auto-provisioning.
- **Control-Plane HA, Audit & Encrypted Backups:** PostgreSQL HA leader election (`--pg-url`), **immutable RBAC audit log** (`desk audit`, `GET /api/v1/audit`), **S3-backed AEAD-encrypted volume snapshots** (`desk snapshot push / restore`), Prometheus `GET /metrics`, built-in `desk ui` (k9s-style TUI), and remote `desk logs`/`exec`/`scale`/`restart`/`history`/`rollback`.
- **Security, L3/L4 Policies & Streaming TLS Ingress:** AEAD-encrypted secrets with automatic zero-reapply rotation reload, signed HMAC-SHA256 per-subject RBAC tokens (`desk token mint`), declarative L3/L4 network policies (`desk netpol --apply`, `desk agent --enforce-netpol`), multi-node edge load balancer (`desk ingress`) supporting **HTTP/HTTPS + WS/WSS + SSE + in-place live TLS cert hot-reload & ACME renewal**, embedded UDP DNS, and real X25519 WireGuard mesh (`desk mesh`).
- **Operators / CRDs & Declarative Bindings:** Built-in `postgres` & `redis` CRDs + external HTTP operators (including `dam-operator-bridge` for AWS/GCP/Cloudflare) + one-line `bind = ["postgres.main"]` auto-wiring.

---

## Install

```bash
# Homebrew (macOS Apple Silicon & Linux)
brew tap 17robots/tap && brew install desk

# Or mise (pinned & SLSA-attested)
mise use -g github:17robots/desk@latest

# Or verified one-shot installer (no brew or mise required)
curl -fsSL https://17robots.github.io/install.sh | sh -s -- desk
```

## Quickstart

### Bare-Minimum Quickstart (4 lines)

```bash
desk server --dev                                           # local control plane + auto-joined worker + /ui
desk init cluster.dcf                                       # scaffold a starter cluster.dcf
desk apply cluster.dcf --server http://127.0.0.1:7443 --token desk-dev-token
open http://127.0.0.1:7443/ui                               # Simple | Full mode, live SSE logs & manifest studio
```

The embedded Web Console at `/ui` defaults to **Simple** mode (Workloads, real-time SSE Live Logs, Deploy Manifest) and switches in one click to **Full** mode (Nodes, Web Terminal, Storage/Secrets/Net, **Federation**, and Audit). Set `DIAL_UI_URL`, `DOOR_UI_URL`, or `DECK_UI_URL` on `desk server` to show the live 17robots **Suite Switcher** in the sidebar.

### Local Dev Loop

```bash
# Register $desk schemas for dcf lsp autocomplete
desk schemas

# Upgrade later to the newest release (signature and SHA-256 verified; mise/brew use their managers)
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
desk agent --server http://127.0.0.1:7443 --token my-cluster-secret --name worker-1 --labels "zone = a"
desk agent --server http://127.0.0.1:7443 --token my-cluster-secret --name worker-2 --labels "zone = b"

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

## Enterprise Capabilities

- **Policy-as-Code Admission Engine**: `policies { ... }` & `desk server --policy` (HTTP 422 + `denied_policy` audit).
- **Kubernetes YAML & Helm Importer**: `desk import k8s.yaml` and `desk import --helm ./chart -f values.yaml`.
- **External KMS (`DESK_KMS_KEY`) + `desk secret rewrap`**: Vault Transit, AWS KMS, and GCP Cloud KMS.
- **Tamper-Evident SHA-256 Audit Chain + SIEM & OTLP**: `desk audit --verify`, `--audit-webhook`, and `--otlp-endpoint`.
- **Multi-Region Federation, IPv6 Dual-Stack & Rolling Upgrades**: `desk federation rollout`, `desk server --federation federation.dcf --ui` (live Federation Fleet tab in Full mode), `desk ingress --bind ::`, and PDB-safe `desk upgrade`.
- **Embedded Enterprise Web Console**: `desk server --ui` (or `desk server --dev`) serves a zero-dependency management console at `/ui` with `Simple | Full` progressive mode, real-time SSE streaming logs, Federation cell topology, and shared 17robots Suite Switcher (`DIAL_UI_URL`, `DOOR_UI_URL`, `DECK_UI_URL`).
- **Quick Install**: `curl -fsSL https://raw.githubusercontent.com/17robots/desk/main/scripts/install.sh | bash`

## Upgrading

Upgrade the server and its agents together: state databases from earlier releases keep working. An HA control plane (`--pg-url`) upgrades all its replicas together: stop every v0.24 replica before you start a newer one (see [docs/ENTERPRISE.md](docs/ENTERPRISE.md#1-high-availability-control-plane-postgresql--tls--kms)). Removed after 0.21.0:

- Command aliases `top`, `pf`, `ctx`, `op`, `snap`, `vol` and `fed`, `desk get` kind aliases (`pods`, `po`, `wl`, `no`, `ev`, ...; use `instances`, `workloads`, `nodes`, `events`, ...), `-n` (use `--ns`), `-A`/`--all-namespaces` (omit `--ns`), `import --output` (use `-o`), and the `delete`/`ls` subcommand spellings (use `rm`/`list`).
- `dsk1.` tokens: `desk token mint` without `--ttl` now mints a revocable `dsk2.` token that never expires; re-mint any `dsk1.` token.
- The master token on agent endpoints (agents use their `dskn.` node credential since 0.19), and a join token stored before an OIDC-only server's upgrade.
- `DESK_KMS_VAULT_ADDR`/`DESK_KMS_VAULT_TOKEN` (use `DIAL_ADDR`/`DIAL_TOKEN`), `GOOGLE_OAUTH_ACCESS_TOKEN` (use `GCP_ACCESS_TOKEN`), and the undocumented `DESK_POLICY_FILE`, `DESK_OTLP_ENDPOINT` and `DESK_UI` (use `--policy`, `--otlp-endpoint`, `--ui`).
- `ports = <number>` (use `port = <number>`), `canary.image` and the cluster `nodes` list, which desk never read; and the pre-0.19 package-lock hint.

## Documentation

- **Enterprise Production Guide:** [docs/ENTERPRISE.md](docs/ENTERPRISE.md)
- **Migrating from Compose, Kubernetes, Helm & Nomad:** [docs/migrating.md](docs/migrating.md)
- **Benchmarks & Chaos Engineering Proof:** [BENCHMARKS.md](BENCHMARKS.md)
- **Configuration & CLI Reference:** [docs/CONFIG.md](docs/CONFIG.md)
- **Architecture:** [ARCHITECTURE.md](ARCHITECTURE.md)
- **Full-Stack Runnable Demo (`dam` + Podman + `desk`):** [examples/fullstack_demo/demo.sh](examples/fullstack_demo/demo.sh)

## Verifying a release

Releases from v0.27.1 on publish, beside the archives, `SHA256SUMS.txt`, its Ed25519
signature `SHA256SUMS.txt.minisig`, and GitHub build provenance attestations for every
archive and `SHA256SUMS.txt`.

- `desk self-update` checks the signature against the 17robots release keys built into the
  binary before it trusts `SHA256SUMS.txt`, and refuses a release from v0.27.1 on whose
  signature is missing, does not verify, names another release or comes from an unknown key.
  `scripts/install.sh` does the same with `minisign` or OpenSSL 3; with neither (a stock
  Mac has only LibreSSL, which cannot) it refuses such a release: `brew install minisign`. mise (`github:17robots/desk`) checks the attestations on install.
- By hand, next to the downloaded archive, `SHA256SUMS.txt` and `SHA256SUMS.txt.minisig`:

  ```sh
  minisign -Vm SHA256SUMS.txt -P RWRKdZ5kBBYIE4uzvPmLWJJbB97SPP7NxGiTYpUy3BJaouSl7H5vx/ix
  sha256sum -c --ignore-missing SHA256SUMS.txt
  gh attestation verify desk-VERSION-linux-x86_64.tar.gz -R 17robots/desk \
    --signer-workflow 17robots/kit/.github/workflows/release.yml
  ```

The release key is `13081604649E754A`; [kit](https://github.com/17robots/kit#release-signing) holds
the trusted keys and describes the format and key rotation. In an emergency (say, a release
signed by a key this binary does not know yet) `ROBOTS17_INSECURE_SKIP_SIGNATURE=1` skips the
signature check; the archive is still checked against `SHA256SUMS.txt`.

## Development

```bash
just check    # Typecheck all Dyn packages
just test     # Validate DCF schemas + run all unit tests
just verify   # Full build + single-node & multi-node smoke suites (scripts/smoke*.sh)
just install  # Build optimized release binary and install to ~/.local/bin
```
