# Desk Configuration Guide (`cluster.dcf` & Workloads)

`desk` manifests are written in **DCF** (typed, schema-checked configuration). Every block below is validated against the embedded schemas in [`schemas/`](../schemas/) and supports live autocomplete, hover docs, and inline error checking via `dcf lsp`.

---

## 1. Enable Live Editor Autocomplete (`dcf lsp`)

Install `desk`'s schemas once:
```bash
desk schemas
# -> writes ~/.desk/schemas/{cluster,workload,probe,rbac,resource}.schema.dcf
# -> writes ~/.desk/schemas/operators/postgres.schema.dcf
```

Then put `//@schema` on line 1 of any manifest (or run `desk init` / `desk import`, which adds it automatically):
```dcf
//@schema $desk/cluster
```

---

## 2. Top-Level `cluster.dcf` Reference

```dcf
//@schema $desk/cluster
name = my-cluster          // required: cluster identifier
namespace = app            // optional default namespace for workloads & resources (auto-registered)
provider = local           // local | aws | gcp (default: local)
infra = "./infra.dcf"      // optional: path to a dam stack (only invoked with --with-infra)
state = ".desk/state.db"   // SQLite path or postgres:// URL (or full `state { driver, path, url }`)

network {
  ingress_port = 8080      // default local ingress port for `desk dev`
  dns_domain = cluster.local
  mesh = false             // enable WireGuard mesh metadata (`desk mesh`)
  oci_network = my_net     // shared Podman/Docker network for all OCI workloads & CRDs
  multi_tenant = false     // strict cross-namespace default-deny nftables + cloud IMDS drops
  networks {               // networks desk creates for workloads to join with `networks = [...]`
    "cache-net" { internal = true }   // quote names with '-'; internal = no route out
  }
}

quotas {
  "tenant-a" {             // per-namespace tenant resource ceilings enforced at apply time
    max_cpu_millicores = 4000
    max_memory = 4GiB
    max_replicas = 20
    max_workloads = 10
    max_pids = 256
  }
}

rbac { ... }               // see Section 5
resources { ... }          // keyed map (or list `[ ... ]`) — see Section 4
workloads { ... }          // keyed map (or list `[ ... ]`) — see Section 3
gitops { ... }             // see Section 6
```

**Cluster networks.** `network { networks { ... } }` declares container networks (OCI runtime), keyed by name. `internal = true` makes a network with no route out: its members reach each other by name, but not the internet, and nothing outside can reach them through a published port. On `desk apply`, desk creates each declared network that an OCI workload joins before any workload starts (`podman network create --internal --label desk.managed=true cache-net`; Docker and nerdctl take the same arguments). A network that already exists is adopted when its internal setting matches, and the apply fails when it doesn't, so a network made without `--internal` never passes for an internal one. `desk down` removes the declared networks desk created (label `desk.managed=true`) once their workloads have stopped; a network made by hand, or still in use, is kept. The names `default`, `none` and `host` are reserved. Changing `internal` on a network that already exists fails the apply until you remove the network (`desk down` first). On a multi-node cluster, worker agents don't create networks: a workload's networks must already exist on its node, or its start fails.

A typical stack keeps a cache off the internet while the app still reaches it by name:

```dcf
network {
  networks { "cache-net" { internal = true } }
}
workloads {
  core   { image = "localhost/core:1", port = 8080, networks = [default, cache-net] }  // reaches valkey:6379
  valkey { image = "docker.io/valkey/valkey:8", networks = [cache-net], allow_from = [core] }
}
```

---

## 3. Workload Reference (`workloads { <name> { ... } }`)

Declare workloads as a keyed map (`workloads { api { ... } }`, where the key sets `name`) or an ordered list (`workloads = [...]`), inline or inherited via `extend "./base/api.dcf"`. Every shorthand expands to a full structured table whenever you need finer control:

**Names.** Workload, namespace, resource, volume, quota, cluster network and network-policy names (and the cluster name) must be 1–63 characters of lowercase `a-z`, `0-9`, `-` or `_`, starting and ending with a letter or digit. Manifests with other names are rejected at load time, so they cannot reach shell commands, file paths or nftables rules. Node names (`desk agent --name`) may also use uppercase letters and `.`.


```dcf
// Inside `workloads { api { ... } }` (name & namespace inherited automatically):
runtime = oci              // oci | process (default: oci)
mode = service             // service | daemon (1 per node) | job (run once, no restart loop)

image = "localhost/api:v1" // required when runtime = oci (or derived from env.IMAGE)
cmd = "bun run server.ts"  // string or argv list (required for process; optional override for oci)
                           // empty arguments are kept: ["valkey-server", "--save", ""] or "valkey-server --save ''"
init_cmd = "./migrate.sh"  // optional pre-start hook (string or argv list)
workdir = "/app"
network = my_net           // optional override for cluster.network.oci_network
                           // `none`: no network at all, so no egress and no published ports (oci only)
networks = [default, cache-net]  // join several networks instead (oci only); see "Cluster networks" above
replicas = 2               // 0..1000 (ignored when mode = daemon)

resources {
  cpu_millicores = 250     // default: 500 (min 10)
  memory = 128MiB          // default: 256MiB (min 4MiB); units: B, KiB, MiB, GiB, KB, MB, GB
}

port = 8080                // single port shorthand, OR `ports { http = 8080, metrics = 9090 }`

// OCI ports are published on 127.0.0.1 by default. The long form picks the host IPv4 address:
//   ports {
//     http = { port = 8080, bind = "0.0.0.0" }   // every address
//     admin = { port = 9000, bind = "10.0.0.5" } // a private address, plus 127.0.0.1 for desk's probes & ingress
//     metrics = 9090                              // 127.0.0.1
//   }
// Extra replicas and surge instances get a random host port on 127.0.0.1 (or 0.0.0.0 with that bind).
//
// `protocol = "udp"` publishes a UDP port (`-p ADDR:PORT:PORT/udp`); the default and every short form
// is "tcp". A game server such as Valheim needs UDP 2456-2457 reachable from outside the node:
//   ports {
//     game  = { port = 2456, protocol = "udp", bind = "0.0.0.0" }
//     query = { port = 2457, protocol = "udp", bind = "0.0.0.0" }
//   }
// desk never dials a UDP port: the primary port (the default for `health` and `ingress`, the
// instance port in `desk get`, DNS records and `desk port-forward`) is the first TCP port, and a
// workload with only UDP ports has none. A `tcp:`/`http` health probe or an ingress that targets a
// UDP port is rejected; use an exec probe (`health = "exec:..."`) to check a UDP service. TCP and
// UDP on the same number are separate sockets, so both may be listed under different names.
// Extra replicas get random UDP host ports the same way as TCP ones. The process and crun runtimes
// share the host network, so the program's own UDP socket is the published port.
//
// `networks = [...]` joins every listed network, replacing the single `network`. Entries are names
// declared under the cluster's `network { networks { ... } }` (an unknown name is rejected) and
// `default`: the network the workload joins without the list (its `network`, else
// `network.oci_network`, else the runtime's default bridge, `podman` or `bridge`). The workload's
// DNS aliases (`<name>` and `<name>.<namespace>`) apply on every network, so peers on an internal
// network reach it by name; `allow_from` and network policies still apply on top. A workload whose
// networks are all internal cannot publish ports (they would be unreachable): add `default` or drop
// the ports. `network = cache-net` alone also works for a declared network. Only runtime = oci
// joins networks: `networks` on another runtime, or `network` naming an internal network, is
// rejected. Adding, removing or reordering networks changes the spec hash, so the workload is
// recreated. Docker gets per-network aliases (`--network name=NET,alias=...`); its default
// `bridge` takes no aliases, so with Docker give `default` a user-defined `network`/`oci_network`.

env {
  APP_ENV = "prod"
  use "./generated/app_env.dcf"   // import key/value pairs from another DCF file
}

secrets {
  JWT_SECRET = jwt_secret         // ENV_NAME = secret_name (or "other_ns/secret_name")
}

bind = "postgres.main"            // single ref or list: ["postgres.main", "data/redis.cache"]
depends_on = ["postgres.main", "migrator"]

volumes = [
  "app_data:/data:1GiB"           // persistent volume shorthand (or full { kind = persistent, ... })
  "./config:/etc/app:ro"          // host bind mount shorthand (or full { kind = host, ... })
  "/tmp/scratch"                  // ephemeral volume shorthand (or full { kind = ephemeral, ... })
]

// Config files desk writes and mounts read-only into the container (see "Config Files" below)
files {
  "/etc/app/app.yml"  { yaml { server { port = 8080, limiter = true } } }
  "/etc/app/app.toml" { toml { botdetection { ip_limit { link_token = true } } } }
  "/etc/app/app.json" { json { features = [search, images] } }
  "/etc/app/raw.conf" {
    content = """
      listen 8080
      """
    mode = "0640"
    owner = "1000:1000"
  }
  "/run/secrets/tls.key" { secret = tls_key }   // a secret reference, written 0600
}

security {
  run_as_non_root = true          // --user 1000:1000
  read_only_rootfs = true         // --read-only
  no_new_privileges = true        // --security-opt=no-new-privileges:true (default: true)
  sandbox = none                  // none | gvisor (runsc) | kata | firecracker
  pids_limit = 256                // --pids-limit=<N> (also inherited from quotas.<ns>.max_pids)
  drop_caps = [ALL]               // --cap-drop ALL
}

// Shorthand: `health = "/healthz"`, `"tcp:5432"`, `"exec:..."`, or full table for custom timings:
health {
  kind = http                     // http | tcp | exec (exec runs inside the container; on the host for runtime = process)
  path = /healthz                 // http only
  port = 8080                     // optional: inherits the primary (first TCP) port when omitted
                                  // http/tcp: a published port is dialed at the replica's host port on
                                  // 127.0.0.1; an unpublished one (internal-only networks, network = none)
                                  // is checked inside the container (needs sh + bash/nc, or curl/wget for http)
  interval = 2s                   // units: ms, s, m, h, d
  timeout = 1s
  unhealthy_after = 3
}

scale {
  min = 2
  max = 8
  target_cpu = 60                 // live cgroup v2 CPU% threshold (1..100)
}

rollout {
  strategy = rolling              // rolling | recreate
  max_surge = 1
  drain_timeout = 10s
  ready_timeout = 30s
  before_switch = [/bin/sh, "-c", "echo pre-switch"]
}

schedules = [
  { name = nightly-cleanup, cron = "0 3 * * *", cmd = "./cleanup.sh" }
]

// Shorthand: `ingress = "api.example.com"` or `"https://api.example.com/v1"` (inherits the primary, first TCP, port)
ingress {
  host = api.example.com          // or localhost / "*"
  path = /                        // longest-prefix match (e.g. /api vs /api/pay)
  port = 8080                     // optional: inherits the primary (first TCP) port when omitted
  tls = false
}

// Declarative L3/L4 ingress isolation (default-allow when omitted; default-deny + allowlist when set)
allow_from = [api, "admin/migrator"]   // or scalar shorthand: allow_from = api

labels {
  tier = web                      // must match worker node `--labels` to schedule
}
```

You can also declare explicit port-scoped cluster-level policies:
```dcf
network_policies = [
  { name = db-only-api, target = db, allow_from = [api], ports = [5432] }
]
```
Inspect active policies or emit `nftables` rules with `desk netpol [--nft]`.

### Composing Environments with `use` & `extend`
Instead of Helm templates or Kustomize YAML patches, DCF has native composition:

- **`base/api.dcf`**: shared workload definition.
- **`deploy/prod.dcf`**:
  ```dcf
  workloads {
    api {
      extend "./base/api.dcf"
      replicas = 4
      scale { min = 4, max = 12, target_cpu = 65 }
    }
  }
  ```
Inspect the final merged manifest anytime with `desk resolve deploy/prod.dcf`.

### Config Files (`files`)

`files` makes a workload self-contained: instead of copying config files onto the host and bind-mounting them with a `host` volume, declare them on the workload. Each key is the absolute path inside the container; each value gives exactly one source:

| Source | The file holds |
| --- | --- |
| `content = "..."` | the string, byte for byte (a `"""` block string strips the common indent) |
| `yaml { ... }` (or `yaml = [ ... ]`) | the table or list rendered as YAML |
| `toml { ... }` | the table rendered as TOML |
| `json { ... }` (or `json = [ ... ]`) | the table or list rendered as indented JSON |
| `secret = "<ref>"` | the value of a secret reference, the same forms as in `secrets` |

Optional per file: `mode`, octal permission bits as a string (`"0640"`) or a number (`0o640`), at most `0777`, default `"0644"` (`"0600"` for `secret`); and `owner`, a numeric host uid (`1000`) or `"uid:gid"`, default desk's own user. desk sets the owner with `fchown`, so a different owner needs desk to run as root; under rootless podman the host uid is mapped into the container's user namespace, so leave `owner` unset there (the files belong to your user, which is root in the container).

**Rendering.** Keys come out in the order the manifest gives them, so the same manifest always renders the same bytes. DCF values map directly: strings, integers, floats, bools, lists and tables (DCF has no null; write a string if the program wants one). Durations (`30s`) and sizes (`64MiB`) are rejected: write the number or a quoted string the program expects.

- YAML is block style with a two-space indent. A string is written plain only when every YAML 1.1 and 1.2 reader takes it for that string: `"123"`, `"true"`, `"yes"`, `"null"`, `"1:20"`, `"2026-11-30"`, `"0x1F"` and anything with `: `, `#` or other indicators are double-quoted. A multi-line string becomes a literal block (`|`, `|-` or `|+`, keeping its trailing newlines) when that keeps it exact, else a double-quoted string with `\n`. Control characters, NEL and the Unicode line separators are escaped. Floats are written as `1.0e+5`, the form PyYAML reads as a float.
- TOML: within each table, plain keys (scalars, arrays, inline tables) come first in their written order, then sub-tables as `[a.b]` sections and lists of tables as `[[a.b]]` sections, also in written order, because TOML cannot put a plain key after a section. Tables inside arrays are inline (`{ k = v }`). An integer must fit TOML's signed 64 bits. A multi-line string at a table's top level is written as a `"""` string.
- JSON is indented by two spaces, with a final newline; U+2028/2029 are escaped.

The emitters are checked against PyYAML, `tomllib` and `json` by `scripts/config_files_roundtrip.py` (random values, parsed back and compared).

**Where the files live.** desk writes each file under its state directory, `<state dir>/files/<namespace>/<workload>/<spec hash>/root/<path>` (the `files` directory is `0700`), and bind-mounts each one read-only at its path: `-v SRC:PATH:ro` for podman, docker and nerdctl, `--mount type=bind,...,options=rbind:ro` for `ctr`, and an `rbind,ro` mount in the bundle for crun/runc. Missing directories are created on the host and by the runtime in the container. A file under a volume's mount point is mounted on top of the volume. On a cluster, each agent writes the files of its own replicas under its own state directory.

**Rollouts.** Every file's path, source, content, mode and owner (and a secret file's reference) is part of the workload's spec hash, so changing any of them rolls the workload out like any other change, into a new revision directory. A running replica keeps the files it started with; a revision directory is removed once no replica runs it, and a workload's files are removed when it is deleted or by `desk down`.

**Secrets.** A `secret` file's value is resolved when a replica starts, exactly like a `secrets` env var and under the same RBAC and server rules (see [Secret References](#secret-references)); on a cluster the server resolves it for the node that runs the replica. The value is never part of the manifest, the spec hash, `desk status`, events, logs or the runtime's arguments: only the file has it. On a control plane a rotated secret's value is folded into the replica's hash, as for env secrets, so it rolls out. Secret references are not interpolated into `content`, `yaml`, `toml` or `json`; pass a secret as an env var the program reads (as SearXNG's `SEARXNG_SECRET` does) or as its own `secret` file.

**Rules.** Paths must be absolute and normalized (no `..`, `.` or empty segments, no trailing `/`), without control characters, `:` or `,` (container runtimes split mount options on them), and not under `/proc`, `/sys` or `/dev`. A path may be declared once, cannot also be a directory of another file, and cannot equal a volume's mount point or contain one. A file is at most 1 MiB after rendering, and a workload declares at most 256 files. `files` needs a container runtime (`oci`, `containerd`, `crun`): `runtime = process` and `sandbox = firecracker` are rejected, since desk does not write files onto the host for process workloads. Like `host` volumes, the mounts carry no SELinux relabel option.

---

### Secret References

A value in `secrets { ENV = "<ref>" }`, or a `secret = "<ref>"` config file, is one of:

| Reference | Local mode (`desk apply`, `desk dev`) | Control plane (`desk server`) |
| --- | --- | --- |
| `name` or `ns/name` | desk's encrypted store, then `DESK_SECRETS_DIR` / `CREDENTIALS_DIRECTORY` files, `DESK_SECRET_<NAME>` / `<NAME>` env vars and a live `dial` server | desk's encrypted store **only** (`desk secret set NAME VALUE --ns NS`). A missing secret is reported as `secret <ns>/<name> not found` on the replica, which does not start. |
| `env://VAR` | the CLI's environment | the **server's** environment |
| `file:///path` | a file on your machine | a file on the **server's** host |
| `dial://ns/path` | the `dial` KV server | the `dial` KV server configured for the server |

`env://`, `file://` and `dial://` references are resolved where desk runs, so on a control plane they read the server's environment and files. The server therefore applies these rules on top of RBAC:

- Adding or changing an `env://` or `file://` reference, or a `dial://` reference without a namespace (`dial://path`), needs `admin` on `namespaces = ["*"]`. A reference that is already in the active revision for the same workload does not block an unrelated change by a namespace user.
- `dial://<ns>/<path>` is a reference into namespace `<ns>`: it needs `apply` in `<ns>`, like a cross-namespace `ns/name` reference.
- No one, the master token and cluster admins included, may reference the server's own credentials and files: `env://` naming a variable the server reads (`DESK_*` such as `DESK_TOKEN`, `DESK_PG_URL`, `DESK_ALERT_WEBHOOK`, `DESK_AUDIT_WEBHOOK`, `DESK_OIDC_*`, `DESK_MASTER_KEY`; `DIAL_*` such as `DIAL_TOKEN`; `VAULT_*`; cloud credentials such as `AWS_SECRET_ACCESS_KEY`), or `file://` paths inside the server's state directory (`master.key`, the database), the server's `--tls-key` file, or under `/proc`, `/sys` and `/dev/fd`. Paths are normalized and symlinks resolved before the check. `DESK_SECRET_*` variables stay allowed: that prefix is the convention for values an operator exports for workloads. Such a manifest is rejected with a message that names the rule.

## 4. Custom Resources / Operators (`resources { "<kind>.<name>" { ... } }`)

### Built-in `postgres` & `redis` Operators
```dcf
resources {
  "postgres.main" {
    version = "16"
    replicas = 1
    storage = 10GB
    port = 5432
    database = appdb
    user = postgres
  }
  "redis.cache" {
    version = "7-alpine"
    memory = 256MiB
    port = 6379
  }
}
```
Automatically provisions a `pg-main` container with cluster-scoped persistent volume `pg-<cluster>-main`, OCI `exec` `pg_isready` health probe, `oci_network` inheritance, and an AEAD-encrypted random password secret `pg-main-password`. Any workload with `bind = "postgres.main"` receives all connection env vars & secret automatically.

### External HTTP & Cloud CRDs (`dam-operator-bridge`)
Register any HTTP operator (including `dam-operator-bridge` for AWS/GCP/Cloudflare):
```bash
desk operator register aws.s3_bucket http://127.0.0.1:18990
```
Then declare it directly in `resources` (flat properties or explicit `spec { ... }`):
```dcf
resources {
  uploads {
    kind = aws.s3_bucket
    bucket = "my-app-uploads"
    region = us-east-1
  }
}
```
Outputs are stored as encrypted secrets (`uploads-bucket`, `uploads-arn`) and can be consumed via `secrets { ... }` or `bind = ["aws.s3_bucket.uploads"]`.

---

## 5. Role-Based Access Control (`rbac`)

```dcf
rbac {
  roles = [
    { name = viewer,   namespaces = [app],       permissions = [read] }
    { name = deployer, namespaces = [app],       permissions = [read, apply] }
    { name = ops,      namespaces = [app, data], permissions = [admin] }
  ]
  bindings = [
    { subject = auditor-bot, role = viewer }
    { subject = ci-bot,      role = deployer }
    { subject = sre,         role = ops }
  ]
}
```
Permissions: `read` | `apply` | `exec` | `admin`. `admin` implies every other verb.

How the control plane checks a request:

- **The active policy decides.** `desk apply` and `desk rollback` are authorized against the `rbac` block of the manifest that is already active, never the one being submitted, so a subject cannot grant itself a role in the same apply. A non-master subject needs `apply` in every namespace whose workloads, resources, volumes, quotas or network policies change. Changing cluster-scoped settings (`rbac`, `network`, `gitops`, `cluster`, cluster quotas and so on) needs `admin` on `namespaces = ["*"]`. Referencing a secret in another namespace (`secrets { DB = "data/db-password" }`), a `dial://<ns>/...` secret or a `bind` to another namespace's resource needs `apply` in that namespace too. Adding or changing an `env://` or `file://` secret reference, or a `dial://` reference without a namespace, needs `admin` on `"*"` (see [Secret References](#secret-references)). The first apply (no active revision) needs the master token or the server's `--bootstrap-subject`. RBAC is checked on the submitted manifest before any resource is expanded, so a denied apply or rollback writes nothing (no generated secrets, no operator calls), and `desk diff` never writes.
- **Namespaces are checked per request.** A role's verbs apply only to the namespaces it lists, and `"*"` means every namespace. Holding a verb in one namespace grants nothing in another.
- **Cluster-wide endpoints need `"*"`.** `desk nodes`, `desk mesh`, the active manifest and `desk diff` need `read` on `"*"`. `desk down`, `desk cordon|uncordon|drain`, `desk token revoke`, the audit log and the alert test need `admin` on `"*"`.
- **Lists are filtered.** `desk status`, events, DNS, routes, resources, volumes and secret listings only show namespaces the subject can `read`. Without `read` on `"*"`, the node and DNS counts in `desk status` count only nodes running the subject's replicas and DNS records of its namespaces, and `desk history` shows only each revision's id and time (revision notes can name other namespaces).
- **Per-namespace verbs.** Logs need `read`, `desk exec` needs `exec`, and scale, restart, secret writes and volume changes need `apply` in the workload's namespace.
- **No magic subjects.** Subjects named `admin` or `root` get exactly the roles bound to them. Only the master `--token` bypasses RBAC (and `--bootstrap-subject`, for the first apply only).
- **Node credentials are not users.** The `dskn.` credential an agent receives at registration (see [multinode.md](multinode.md#node-credentials)) works only on that node's own agent endpoints and is refused everywhere else.

Mint short-lived, revocable per-subject tokens (`dsk2`) with `desk token mint ci-bot --token <master> --ttl 24h`, revoke a token ID immediately with `desk token revoke <jti> --server URL --token <master>`, validate external IdP JWTs (`RS256`/`RS384`/`RS512`, `ES256`, `EdDSA`) with `--oidc-issuer` / `--oidc-jwks-url`, or enforce mutual TLS with `--tls-client-ca ca.pem` (clients set `DESK_TLS_CERT`, `DESK_TLS_KEY`, `DESK_TLS_CA`). Secrets are encrypted with per-namespace derived keys (`v2:` envelope) for cryptographic tenant isolation.

---

## 6. GitOps (`gitops`)

```dcf
gitops {
  repo = "https://github.com/org/infra.git"
  branch = main
  path = "prod/cluster.dcf"
  interval = 30s
}
```
Run `desk gitops cluster.dcf` (or `--once` in CI) to pull and reconcile continuously from Git.

---

## 7. Quick CLI Reference

```bash
desk init [cluster.dcf]                         # Scaffold starter manifest with //@schema
desk import docker-compose.yml -o cluster.dcf   # Convert Docker Compose -> DCF
desk schemas                                    # Install DCF schemas for dcf lsp
desk validate|resolve|diff|apply <cluster.dcf>  # Validate, inspect, plan, reconcile
desk apply <cluster.dcf> [--as SUBJ] [--with-infra]
desk dev <cluster.dcf> [--port 8080]            # Local ingress + hot-reload + autoscale + cron
desk ui [--once]                                # Built-in k9s-style terminal dashboard
desk get <workloads|pods|nodes|resources|dns|events|secrets|operators|all>
desk describe|logs|exec|port-forward|scale|restart|history|rollback|down
desk secret set|get|list|rm ...
desk server [--bind 127.0.0.1] [--port 7443] [--tls-cert C --tls-key K] [--tls-client-ca CA] [--pg-url URL] [--oidc-issuer URL --oidc-audience AUD --oidc-claim sub] [--bootstrap-subject SUB]
desk agent --server URL --token TOK --name NODE [--labels "{ zone = a }"] [--enforce-netpol]
desk ingress --server URL --token TOK [--port 8080] [--tls-cert C --tls-key K] [--tls-dir DIR] [--http2] [--http3] [--trust-proxy] [--proxy-protocol] [--acme-auto] [--max-conns 4096] [--rate-limit RPS] [--acme-domain D]
desk netpol [cluster.dcf] [--nft|--apply|--check] [--server URL]
desk snapshot push|restore <src|s3://b/k> <s3://b/k|dst> [--region R] [--endpoint URL]
desk audit [--limit 50] [--json] [--server URL]
desk cordon|uncordon|drain <node> [--force]
desk token mint <subject> --token <master> [--ttl 24h]
desk token revoke <jti> --server URL --token <master> [--reason TEXT]
desk mesh [config NODE]
desk context set|use|list|current
```
