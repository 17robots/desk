# CLI Reference

Every Desk workflow lives inside one static binary. Remote commands automatically use the active context in `~/.desk/config.dcf` or explicit `--server` / `--token` flags.

`desk help` lists every command. `desk <command> --help` (or `-h`, or `desk help <command>`) prints that command's usage and exits 0 without doing anything else: it opens no state store, writes no files (not even `~/.desk/schemas`) and listens on no port. That holds for `desk server --help` and `desk agent --help` too.

## Core Lifecycle

| Command | Description |
| --- | --- |
| `desk init [cluster.dcf]` | Scaffold a starter `cluster.dcf` (`//@schema $desk/cluster`). |
| `desk import <compose.yml\|k8s.yaml\|--helm CHART> [-o cluster.dcf]` | Convert Docker Compose, Kubernetes YAML or a Helm chart (`--release NAME`, `-f`/`--values FILE`, `--set k=v`) into typed `cluster.dcf`. |
| `desk validate <cluster.dcf>` | Validate against embedded DCF schemas. |
| `desk resolve <cluster.dcf>` | Print canonical resolved DCF after `use`/`extend` and defaults. |
| `desk diff <cluster.dcf> [--exit-code] [--server URL --token TOK \| --state PATH]` | Show desired-vs-actual plan locally or against a remote control plane via `POST /api/v1/diff` (`--exit-code` exits `0` clean, `2` changes, `1` error). |
| `desk apply <cluster.dcf> [--with-infra] [--build] [--locked]` | Reconcile locally or push to control plane; `--locked` verifies `desk.images.lock` digests before deploying. OCI ports publish on 127.0.0.1 unless a port sets `bind` (`ports { http = { port = 8080, bind = "0.0.0.0" } }`), and over TCP unless a port sets `protocol = "udp"` (`ports { game = { port = 2456, protocol = "udp", bind = "0.0.0.0" } }`); `network = none` runs a container with no network, and `networks = [default, cache-net]` joins several, creating the cluster's declared networks (`network { networks { "cache-net" { internal = true } } }`) first (see [CONFIG.md](CONFIG.md)). |
| `desk lock <cluster.dcf> [--out desk.images.lock] [--check]` | Resolve mutable OCI tags to immutable `@sha256:...` digests and write/verify `desk.images.lock`. |
| `desk dev <cluster.dcf> [--port PORT]` | Hot-reload manifests & `draw` recipes, supervise processes, run cron jobs, serve local ingress. |
| `desk down [--volumes\|-v]` | Stop managed workloads, remove the cluster networks desk created (label `desk.managed=true`), and (locally) remove managed persistent OCI volumes with `--volumes` (use `desk volumes` for remote CSI volumes). |

## Inspection, Debugging & TUI

| Command | Description |
| --- | --- |
| `desk ui` | Interactive k9s-style terminal dashboard (`--once` prints a snapshot). |
| `desk status` | Print active revision, nodes, and workload instance table. |
| `desk get <kind> [--ns NS]` | List `workloads`, `instances`, `nodes`, `resources`, `dns`, `events`, `secrets`, `operators`, or `all`. |
| `desk describe <target>` | Inspect full spec, instances, and events (`workload`, `node/NAME`, `KIND/NAME`). |
| `desk logs <workload> [--ns NS] [--tail N] [-f]` | Read or live-stream (`-f`) local or remote worker logs. |
| `desk exec [-it] <workload> [--ns NS] -- <cmd...>` | Execute a command in the workload's first instance, locally or remotely on a worker node (`--server`): inside the container through its runtime CLI (`podman`/`docker`/`nerdctl exec`, `crun`/`runc exec`, `ctr -n desk tasks exec`), on the host only for `runtime = process`. 60s timeout locally and remotely (`-i`/`-t` interactive TTY mode is local-only). |
| `desk port-forward <workload> <local>[:<remote>]` | Forward a local TCP port to a local or remote workload instance. Without `:<remote>` it targets the workload's first TCP port; UDP ports are not forwarded. |
| `desk scale <workload> <replicas> [--ns NS]` | Scale a running workload immediately. |
| `desk restart <workload> [--ns NS]` | Gracefully restart a running workload. |
| `desk rollout status\|history\|undo` | Inspect multi-node rollout progress and auto-rollback state, view revision history, or undo to a previous revision. |
| `desk history` / `desk rollback [rev]` | List revisions or restore a previous revision. |

## Secrets, Operators, Contexts & Packages

| Command | Description |
| --- | --- |
| `desk secret set\|get\|list\|rm ...` | Manage AEAD-encrypted cluster secrets (`--ns NS`). `secret set <name> --value-env VAR` reads the value from `VAR` so it stays out of `ps`. |
| `desk operator list\|register\|rm\|init ...` | List operators, register HTTP CRDs, or scaffold a new Dyn operator (`desk operator init <kind>`). |
| `desk context list\|set\|use\|current` | Manage cluster contexts in `~/.desk/config.dcf` (pass `--token` or `--token-env VAR` to store a token; `DESK_TOKEN` is never persisted implicitly). |
| `desk pkg add\|install\|list` | Lock and install reusable DCF packages (`desk.lock` with SHA-256 verification). `install` fetches into a staging directory, checks the digest (which covers relative file paths and contents), and only then replaces the installed copy. A lock entry without `sha256` is an error. Git sources are locked to the full commit SHA and checked out at exactly that commit. Package names may only use `A-Z a-z 0-9 - _`. |
| `desk schemas [DIR]` | Reinstall `~/.desk/schemas` (or `DIR`) and register `$desk` in `~/.config/dcf/prefixes.dcf`. |
| `desk completions <bash\|zsh\|fish>` | Print a shell tab-completion script (`eval "$(desk completions bash)"`). |

## Multi-Node Operations

| Command | Description |
| --- | --- |
| `desk server [--dev] [--bind 127.0.0.1] [--port 7443] [--ui] [--federation F] [--alert-webhook URL] [--pg-url URL]` | Run the control plane API server, Web Console (`Simple \| Full` mode + SSE logs + Federation view), `dial://` secret rotation watch, and cron schedules. `--dev` enables `--ui`, sets a dev token, and auto-joins a local worker. Listens on `127.0.0.1` unless `--bind` names another address. |
| `desk agent --server URL --token TOK --name NODE [--dns-port P] [--mesh-conf F]` | Join cluster as a worker node with X25519 WireGuard mesh & optional live UDP DNS. |
| `desk ingress --server URL [--acme-domain D]` | Run edge load balancer (HTTP/1.1, WebSocket, SSE, failover retry, optional ACME v2 TLS). |
| `desk nodes` / `desk dns` / `desk mesh` / `desk netpol` | Inspect nodes, DNS records, X25519 WireGuard mesh, and L3/L4 network policies (`--nft`, `--check`, `--apply`). |
| `desk cordon\|uncordon\|drain <node>` | Manage worker scheduling and draining. |
| `desk token mint <subject> [--token MASTER] [--ttl 24h]` | Mint a signed, revocable per-subject RBAC token (`dsk2.`); reads `--token`, active context token, or `DESK_TOKEN`; without `--ttl` it never expires. |
| `desk token revoke <jti> [--reason TEXT]` | Revoke a minted token by its ID. |
| `desk audit [--verify] [--limit 50] [--json]` | Read or verify the tamper-evident audit chain. |
| `desk snapshot push\|restore <src\|s3://b/k> <s3://b/k\|dst>` | AEAD-encrypted S3 volume/directory snapshots (`--region`, `--endpoint`). |
| `desk gitops <cluster.dcf> [--once]` | Sync cluster state from a Git repository. |
| `desk volumes list\|expand\|detach` | Manage CSI persistent volumes (EBS/GCE/NFS/exec). |
| `desk upgrade [--node NAME] [--dry-run]` | Rolling node maintenance that respects disruption budgets. |
| `desk federation status\|apply\|rollout <fed.dcf> [cluster]` | Multi-region progressive rollout and failover. |
| `desk policy check <cluster.dcf> [--policy p.dcf] [--json]` | Evaluate Policy-as-Code admission rules against a manifest. |
| `desk secret rewrap --kms-key URI [--old-kms-key URI]` | Re-wrap the cluster master key with a KMS key (`vault://`, `aws-kms://`, `gcp-kms://`). |
| `desk self-update [VERSION] [--check] [--force]` / `desk version` (`--version`, `-V`) | Upgrade this binary to the latest (or a given) release; print the version. |

Secrets can come from the environment instead of flags, so they don't show in `ps` or `/proc/<pid>/cmdline`. A flag wins when both are set.

| Variable | Flag | Used by |
| --- | --- | --- |
| `DESK_TOKEN` | `--token` | `desk server`, `desk agent`, `desk token mint`, and client commands that talk to a server (see below) |
| `DESK_PG_URL` | `--pg-url` | `desk server` |
| `DESK_BOOTSTRAP_SUBJECT` | `--bootstrap-subject` | `desk server` (OIDC-only clusters, see [multinode.md](multinode.md#oidc-only-clusters)) |
| `DESK_ALERT_WEBHOOK` | `--alert-webhook` | `desk server`, and `desk dev` for cron failure alerts |
| `DESK_AUDIT_WEBHOOK` | `--audit-webhook` | `desk server` |
| `DIAL_UI_URL`, `DOOR_UI_URL`, `DECK_UI_URL` | — | `desk server` (enables live **17robots suite** switcher links in the `/ui` sidebar) |

Client commands pick the token in this order: `--token`, then the token of the active context when the server comes from that context, then `DESK_TOKEN`. So `DESK_TOKEN` is used with an explicit `--server`, or when the active context has no token, and never replaces a saved context's token: a token exported for one cluster is not sent to another cluster's server.
