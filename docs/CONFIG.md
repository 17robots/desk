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
//@schema /home/mdray/.desk/schemas/cluster.schema.dcf
```

---

## 2. Top-Level `cluster.dcf` Reference

```dcf
//@schema /home/mdray/.desk/schemas/cluster.schema.dcf
name = my-cluster          // required: cluster identifier
provider = local           // local | aws | gcp (default: local)
infra = "./infra.dcf"      // optional: path to a dam stack (only invoked with --with-infra)

state {
  driver = sqlite          // sqlite | postgres (default: sqlite)
  path = ".desk/state.db"  // SQLite state path (auto-discovered upward like .git/)
  // url = "postgres://..." // optional HA Postgres URL (or pass --pg-url to `desk server`)
}

network {
  ingress_port = 8080      // default local ingress port for `desk dev`
  dns_domain = cluster.local
  mesh = false             // enable WireGuard mesh metadata (`desk mesh`)
  oci_network = my_net     // shared Podman/Docker network for all OCI workloads & CRDs
}

namespaces = [default, app, data]

rbac { ... }               // see Section 5
resources = [ ... ]        // see Section 4 (CRDs / Operators)
workloads = [ ... ]        // see Section 3
gitops { ... }             // see Section 6
```

---

## 3. Workload Reference (`workloads = [ ... ]`)

Every workload can live inline inside `workloads = [...]` or in its own `.dcf` file imported with `use` / customized with `extend`.

```dcf
name = api                 // required: unique within namespace
namespace = app            // default: default
runtime = oci              // oci | process (default: oci)
mode = service             // service | daemon (1 per node) | job (run once, no restart loop)

image = "localhost/api:v1" // required when runtime = oci
cmd = [/bin/sh, "-c", "..."]      // required when runtime = process; optional override for oci
init_cmd = [/bin/sh, "-c", "..."] // optional pre-start hook (e.g. DB migrations)
workdir = "/app"
network = my_net           // optional override for cluster.network.oci_network
replicas = 2               // 0..1000 (ignored when mode = daemon)

resources {
  cpu_millicores = 250     // default: 500 (min 10)
  memory = 128MiB          // default: 256MiB (min 4MiB); units: B, KiB, MiB, GiB, KB, MB, GB
}

ports {
  http = 8080              // named container/service ports
}

env {
  APP_ENV = "prod"
  use "./generated/app_env.dcf"   // import key/value pairs from another DCF file
}

secrets {
  JWT_SECRET = jwt_secret         // ENV_NAME = secret_name (stored AEAD-encrypted via `desk secret set`)
}

bind = ["postgres.main"]          // auto-injects DB_HOST, DB_PORT, DB_NAME, DB_USER + secrets.DB_PASSWORD!

volumes = [
  { kind = persistent, name = app_data, mount = /data, size = 1GiB }
  { kind = host, source = ./config, mount = /etc/app, readonly = true }
  { kind = ephemeral, mount = /tmp/scratch, size = 64MiB }
]

security {
  run_as_non_root = true          // --user 1000:1000
  read_only_rootfs = true         // --read-only
  drop_caps = [ALL]               // --cap-drop ALL
}

health {
  kind = http                     // http | tcp | exec
  path = /healthz                 // http only
  port = 8080                     // http / tcp
  // cmd = [/bin/true]            // exec only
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
  { name = nightly-cleanup, cron = "0 3 * * *", cmd = [/bin/sh, "-c", "./cleanup.sh"] }
]

ingress {
  host = api.example.com          // or localhost / "*"
  path = /                        // longest-prefix match (e.g. /api vs /api/pay)
  port = 8080
  tls = false
}

labels {
  tier = web                      // must match worker node `--labels` to schedule
}
```

### Composing Environments with `use` & `extend`
Instead of Helm templates or Kustomize YAML patches, DCF has native composition:

- **`base/api.dcf`**: shared workload definition.
- **`overlays/prod_api.dcf`**:
  ```dcf
  extend "../base/api.dcf"

  replicas = 4
  scale { min = 4, max = 12, target_cpu = 65 }
  ```
- **`cluster.dcf`**:
  ```dcf
  workloads = [
    use "./overlays/prod_api.dcf"
  ]
  ```
Inspect the final merged manifest anytime with `desk resolve cluster.dcf`.

---

## 4. Custom Resources / Operators (`resources = [ ... ]`)

### Built-in `postgres` Operator
```dcf
resources = [
  {
    kind = postgres
    name = main
    namespace = app
    spec {
      version = "16"
      replicas = 1
      storage = 10GB
      port = 5432
      database = appdb
      user = postgres
    }
  }
]
```
Automatically provisions a `pg-main` container with persistent volume `pg-data-main`, TCP health probe, `oci_network` inheritance, and an AEAD-encrypted random password secret `pg-main-password`. Any workload with `bind = ["postgres.main"]` receives all connection env vars & secret automatically.

### External HTTP & Cloud CRDs (`dam-operator-bridge`)
Register any HTTP operator (including `dam-operator-bridge` for AWS/GCP/Cloudflare):
```bash
desk operator register aws.s3_bucket http://127.0.0.1:18990
```
Then declare it directly in `resources = [...]`:
```dcf
resources = [
  {
    kind = aws.s3_bucket
    name = uploads
    namespace = app
    spec {
      bucket = "my-app-uploads"
      region = "us-east-1"
    }
  }
]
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
Permissions: `read` | `apply` | `exec` | `admin`.  
Mint signed per-subject tokens with `desk token mint ci-bot --token <master>`, or test rules as admin with `desk apply cluster.dcf --as auditor-bot`.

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
desk describe|logs|exec|scale|restart|history|rollback|down
desk secret set|get|list|rm ...
desk server [--port 7443] [--tls-cert C --tls-key K] [--pg-url URL] [--node-provider URL ...]
desk agent --server URL --token TOK --name NODE [--labels "{ zone = a }"]
desk ingress --server URL --token TOK [--port 8080] [--tls-cert C --tls-key K]
desk cordon|uncordon|drain <node>
desk token mint <subject> --token <master>
desk mesh [config NODE]
desk context set|use|list|current
```
