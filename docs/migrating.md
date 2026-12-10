# Migrating to Desk

Desk unifies the workflows typically split across **Docker Compose**, **Kubernetes + Helm + k9s + cert-manager + ArgoCD**, and **HashiCorp Nomad** into one static binary and one typed DCF manifest (`//@schema $desk/cluster`).

## From Docker Compose

You can automatically convert an existing `docker-compose.yml` to get started:

```bash
desk import docker-compose.yml -o cluster.dcf
desk validate cluster.dcf
desk dev cluster.dcf
```

### Concept Mapping

| Docker Compose | Desk |
| --- | --- |
| `docker-compose.yml` | `cluster.dcf` (`//@schema $desk/cluster`) |
| `services.<name>` | `workloads { <name> { ... } }` (keyed map, or ordered list `[...]`) |
| `build: ./app` | `draw = "./draw/app.dcf"` (auto-rebuilds on save in `desk dev`) |
| `depends_on` + `condition: service_healthy` | `depends_on = ...` + `health = "/health"` (or full `HttpProbe`/`TcpProbe`/`ExecProbe` table) |
| `postgres` container + manual env vars | Built-in `resources { "postgres.main" { ... } }` + `bind = "postgres.main"` |
| `.env` files with plaintext secrets | `desk secret set` (AEAD-encrypted) + `secrets { KEY = "name" }` |
| `docker compose up` / `watch` | `desk apply cluster.dcf` / `desk dev cluster.dcf` |
| `docker compose down -v` | `desk down --volumes` |
| `docker compose exec` / `logs -f` | `desk exec -it <wl> -- <cmd>` / `desk logs <wl> -f` |

### Side-by-Side Example

**Before (`docker-compose.yml`):**

```yaml
services:
  db:
    image: postgres:16-alpine
    environment:
      POSTGRES_DB: app
      POSTGRES_USER: app
      POSTGRES_PASSWORD: changeme
    healthcheck:
      test: ["CMD-SHELL", "pg_isready -U app -d app"]
    volumes:
      - pgdata:/var/lib/postgresql/data
  api:
    build: ./api
    ports: ["8080:8080"]
    depends_on:
      db:
        condition: service_healthy
    environment:
      DB_HOST: db
      DB_PASSWORD: changeme
```

**After (`cluster.dcf`):**

```dcf
//@schema $desk/cluster
name = my-app
namespace = app

resources {
  "postgres.main" { version = "16", database = app, user = app, storage = 1GiB }
}

workloads {
  api {
    draw = "./draw/api.dcf"
    port = 8080
    bind = "postgres.main"
    depends_on = "postgres.main"
    health = "/health"
    ingress = "localhost"
  }
}
```

Need custom probe timings, multi-port maps, or persistent volume options? Every shorthand expands smoothly into its full typed table (`health { kind = http, path = "/health", interval = 2s, unhealthy_after = 5 }`, `ports { http = 8080, metrics = 9090 }`, `ingress { host = ..., tls = true }`) — and keyed `workloads { api { ... } }` lets `prod.dcf` simply `extend ./base.dcf` and override `workloads { api { replicas = 3 } }` cleanly.

## From Kubernetes, Helm & Kustomize

Desk eliminates YAML templating, separate Helm charts, and external cluster add-ons by using DCF's native `extend` inheritance and shipping ingress, ACME TLS, RBAC, GitOps, and a k9s-style TUI inside the same binary.

Import multi-document Kubernetes YAML or render a Helm chart straight into a manifest:

```bash
desk import ./k8s/production.yaml -o cluster.dcf
desk import --helm ./charts/myapp --release myapp -f values-prod.yaml --set image.tag=v2.4.0 -o cluster.dcf
desk validate cluster.dcf
```

### Concept Mapping

| Kubernetes Ecosystem | Desk |
| --- | --- |
| `Deployment` / `ReplicaSet` / `StatefulSet` | Workload with `mode = service`, `replicas = N` (and `volumes = [...]`) |
| `DaemonSet` | Workload with `mode = daemon` |
| `Job` / `CronJob` | Workload with `mode = job` / `schedules = [{ cron = "...", cmd = [...] }]` |
| `Service` + CoreDNS | Automatic internal DNS (`<name>.<ns>.<dns_domain>`) + `desk dns` |
| `Ingress` + NGINX + `cert-manager` | `ingress { host, path, port, tls = true }` + `desk ingress --acme-domain` |
| `ConfigMap` | Typed `env { ... }`, `files { ... }` or `use ./config.dcf` |
| `Secret` (base64) / External Secrets | `desk secret` (AEAD-encrypted at rest, optionally wrapped by `DESK_KMS_KEY`) + `secrets { ENV = "name" }` |
| `PodDisruptionBudget` | `min_available = N` (enforced by `desk drain` & `desk upgrade`) |
| `NetworkPolicy` + Cilium/Calico | `allow_from`, `network_policies` + `network.multi_tenant = true` (`nftables`) |
| `ResourceQuota` | `quotas { <ns> { max_cpu_millicores, max_memory, max_replicas, max_pids } }` |
| OPA Gatekeeper / Kyverno | Built-in `policies { ... }` & `desk server --policy security.dcf` (HTTP 422) |
| `HorizontalPodAutoscaler` | `scale { min = 2, max = 10, target_cpu = 65 }` |
| `securityContext` | `security { run_as_non_root = true, read_only_rootfs = true, drop_caps = [ALL] }` |
| `Helm` / `Kustomize` overlays | Plain DCF `extend "./base/api.dcf"` (deep-merges nested blocks!) |
| CRDs + Operators (`Operator SDK`) | Built-in `postgres`/`redis` + `desk operator init <kind>` (2-endpoint HTTP protocol) |
| `kubectl` + `k9s` | `desk get/describe/logs/exec/port-forward/drain` + built-in `desk ui` |
| Kubernetes Dashboard / Lens | `desk server --ui` (console at `/ui`) |
| `ArgoCD` / `Flux` | `gitops { repo, branch, path }` + `desk gitops cluster.dcf`; `desk federation rollout` across regions |

### Replacing Helm Charts with `extend`

Instead of `values-prod.yaml` + Go templates (`{{ .Values.replicas }}`), inherit a real schema-checked base file:

```dcf
//@schema $desk/cluster
name = prod-cluster
namespace = app
provider = aws

workloads {
  api {
    extend "./base/api.dcf"
    replicas = 3
    resources { cpu_millicores = 500, memory = 512MiB }
    security { read_only_rootfs = true }
    scale { min = 3, max = 10, target_cpu = 60 }
  }
}
```

### Cutover Checklist

1. Import your manifests (above) and load secrets: `desk secret set <name> --value-env VAR --ns <ns>`.
2. Enforce organization guardrails: `desk policy check cluster.dcf --policy org-policy.dcf`.
3. Preview: `desk diff cluster.dcf`.
4. Apply to staging, or roll out region by region: `desk federation rollout federation.dcf cluster.dcf`.
5. Shift edge DNS / load-balancer traffic to `desk ingress` (PROXY protocol v1/v2, HTTP/2, HTTP/3, IPv6 dual-stack).

## From HashiCorp Nomad

Desk shares Nomad's single-binary, low-overhead philosophy — with typed DCF schemas instead of HCL, native OCI + process runtimes, and built-in networking, secrets, and GitOps without requiring Consul and Vault.

### Concept Mapping

| HashiCorp Nomad (+ Consul / Vault) | Desk |
| --- | --- |
| `nomad agent -server` / `-client` | `desk server` / `desk agent` |
| `type = "service"` / `"system"` / `"batch"` | `mode = service` / `daemon` / `job` |
| `periodic { crons = [...] }` | `schedules = [{ name, cron, cmd }]` |
| `driver = "docker"` / `"exec"` | `runtime = oci` / `process` |
| `constraint` / `spread` | `labels { ... }` (matched against agent `--labels`); replicas spread across nodes automatically |
| `update { max_parallel, auto_revert = true }` | `rollout { strategy = rolling, max_surge, ready_timeout }` (auto-rollback built in) |
| Consul DNS + Connect mesh | Built-in `desk dns` + WireGuard `network { mesh = true }` (`desk mesh`) |
| Vault `template` secrets | Built-in AEAD `desk secret` + `secrets { ... }` |
| `nomad job plan` / `run` / `stop` | `desk diff --exit-code` / `desk apply` / `desk down` |

### Side-by-Side Example

**Before (`api.nomad.hcl`):**

```hcl
job "api" {
  type = "service"
  group "app" {
    count = 3
    network { port "http" { to = 8080 } }
    task "api" {
      driver = "docker"
      config { image = "ghcr.io/acme/api:v1" }
      resources { cpu = 500, memory = 512 }
    }
  }
}
```

**After (`cluster.dcf`):**

```dcf
//@schema $desk/cluster
name = prod
namespace = app
provider = aws

workloads {
  api {
    image = "ghcr.io/acme/api:v1"
    replicas = 3
    port = 8080
    resources { cpu_millicores = 500, memory = 512MiB }
  }
}
```
