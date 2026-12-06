# Workloads & Rollouts

Workloads are the core execution unit in Desk. Every workload runs on either an OCI container runtime (`podman`, `docker`, `nerdctl`) or as a supervised native OS process (`runtime = process`).

## Modes

| Mode | Behavior |
| --- | --- |
| `service` | Long-running replicated workload (default). Supervised and rolled with zero downtime. |
| `daemon` | Runs exactly one replica on every matching worker node (DaemonSet). |
| `job` | Runs to completion (exit code `0`) once per spec hash. Downstream `depends_on` workloads wait until the job completes cleanly. |

## Base Templates with Inline `extend`

Instead of Helm templates or Kustomize patches, put shared workload defaults in `base/api.dcf` and inherit/override per environment with inline `extend`:

```dcf
//@schema $desk/cluster
name = prod-app
provider = aws

workloads = [
  {
    extend "./base/api.dcf"
    replicas = 3
    resources {
      cpu_millicores = 500
      memory = 512MiB
    }
    security {
      read_only_rootfs = true
    }
    env {
      use "../generated/prod/infra.dcf"
      use "../generated/prod/api.dcf"
    }
  }
]
```

Nested blocks (`env`, `secrets`, `security`, `rollout`) deep-merge cleanly with the base file while scalar fields (`replicas`) override.

## Deterministic Ordering (`depends_on`)

Declare startup dependencies between workloads and operator-managed resources:

```dcf
workloads = [
  {
    name = migrator
    namespace = app
    mode = job
    runtime = oci
    bind = ["postgres.main"]
    depends_on = ["postgres.main"]
  }
  {
    name = api
    namespace = app
    runtime = oci
    bind = ["postgres.main"]
    depends_on = ["postgres.main", "migrator"]
  }
  {
    name = web
    namespace = app
    runtime = oci
    depends_on = ["api"]
  }
]
```

Desk topologically sorts `build_plan` over both `depends_on` and `bind`. Before advancing to the next workload, Desk waits for upstream health probes (e.g. `pg_isready`) and waits for `mode = job` workloads to exit `0` (`completed`).

## Health Probes

Desk supports three readiness probe kinds:

- **`http`**: `GET` request against `path` and `port` expecting `2xx`/`3xx`.
- **`tcp`**: TCP connect check against `port`.
- **`exec`**: Runs a command (inside the container for `runtime = oci`, or on the host for `runtime = process`) and requires exit code `0`.

```dcf
health {
  kind = exec
  cmd = ["pg_isready", "-U", "pulse", "-d", "pulsedb"]
  interval = 1s
  timeout = 2s
}
```

## Rolling Updates, Rollback & Autoscaling

Configure rolling updates with `rollout { strategy = rolling, max_surge = 1, drain_timeout = 15s, ready_timeout = 45s }`. On multi-node clusters, if a new revision fails to become healthy within `ready_timeout`, the control plane automatically rolls back to the last healthy revision.

```bash
desk rollout status
desk history
desk rollback
```

Add CPU-targeted autoscaling with `scale { min = 2, max = 10, target_cpu = 65 }` and recurring tasks with `schedules = [{ name = audit, cron = "0 * * * *", cmd = [...] }]`.

## Zero-Duplication Draw & Dam Integration

When a workload imports outputs from `draw` and `dam` via `env { use "../generated/dev/api.dcf", use "../generated/dev/infra.dcf" }`, Desk automatically derives:

- `image` from `IMAGE_DIGEST` (when `PUSHED = "true"`) or `IMAGE`
- `network` from `OCI_NETWORK`
- Auto-rebuild on save in `desk dev` when `draw = "../draw/api.dcf"` is set
