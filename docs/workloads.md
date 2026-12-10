# Workloads & Rollouts

Workloads are the core execution unit in Desk. Every workload runs on an OCI container runtime (`podman`, `docker`, `nerdctl`; or `runtime = containerd` / `crun`) or as a supervised native OS process (`runtime = process`).

## Modes

| Mode | Behavior |
| --- | --- |
| `service` | Long-running replicated workload (default). Supervised and rolled with zero downtime. |
| `daemon` | Runs exactly one replica on every matching worker node (DaemonSet). |
| `job` | Runs to completion (exit code `0`) once per spec hash. Downstream `depends_on` workloads wait until the job completes cleanly. |

A job that exits non-zero is marked `failed`, not `completed`. Its exit code is stored and `desk status` shows it as `failed (exit N)`. The failure fails the apply and stops dependent workloads from starting, and the job is not retried until its spec changes, locally (`desk apply`, the `desk dev` supervisor) and on worker agents alike. This holds for every runtime:

- `process`: a small `sh` wrapper records the exit status next to the job's log.
- `oci` (podman/docker/nerdctl): the container's `State.ExitCode`, also for a job that outlives `rollout.ready_timeout`.
- `crun`/`runc`: the job runs under `/bin/sh -c` inside its rootfs, which writes the status to a bind-mounted file. A rootfs without `/bin/sh` cannot record it.
- `containerd` (`ctr`): read from the stopped task (`ctr tasks delete` exits with the task's status).

When the exit status cannot be determined, the job is reported as `failed (exit status unknown)` (exit code `-1`), never `completed`.

### Crash-loop backoff

When a service or daemon replica crashes, the local supervisor (`desk dev`) and node agents restart it after an exponential backoff of 1s, 2s, 4s and so on, capped at 5 minutes. The backoff resets after a replica has run for 10 minutes. `desk status` lists workloads that are backing off, with the restart count, the time until the next restart and the last failure reason. If an agent cannot resolve a workload's secrets, it reports the error and retries on the same backoff instead of starting the workload without them.

Stopping or replacing a process-runtime replica signals its whole process group, so children started by a shell wrapper are stopped too. Desk records each process's start time and will not signal a PID that has since been reused by an unrelated process.

## Base Templates with Inline `extend`

Instead of Helm templates or Kustomize patches, put shared workload defaults in `base/api.dcf` and inherit/override per environment with inline `extend`:

```dcf
//@schema $desk/cluster
name = prod-app
namespace = app
provider = aws

workloads {
  api {
    extend "./base/api.dcf"
    replicas = 3
    resources { cpu_millicores = 500, memory = 512MiB }
    security { read_only_rootfs = true }
    env {
      use "../generated/prod/infra.dcf"
      use "../generated/prod/api.dcf"
    }
  }
}
```

Nested blocks (`env`, `secrets`, `security`, `rollout`) deep-merge cleanly with the base file while scalar fields (`replicas`) override. And because `workloads` is a keyed map, an environment overlay can also `extend ./dev.dcf` at the cluster level and override just `workloads { api { replicas = 3 } }`.

## Deterministic Ordering (`depends_on`)

Declare startup dependencies between workloads and operator-managed resources:

```dcf
name = my-app
namespace = app

workloads {
  migrator {
    mode = job
    bind = "postgres.main"
    depends_on = "postgres.main"
  }
  api {
    port = 8080
    bind = "postgres.main"
    depends_on = ["postgres.main", "migrator"]
    health = "/healthz"
  }
  web {
    port = 3000
    depends_on = "api"
    ingress = "localhost"
  }
}
```

Desk topologically sorts `build_plan` over both `depends_on` and `bind`. Before advancing to the next workload, Desk waits for upstream health probes (e.g. `pg_isready`) and waits for `mode = job` workloads to exit `0` (`completed`).

## Health Probes

Desk supports three readiness probe kinds — write a concise string shorthand or expand into a full typed table whenever you need custom timings:

- **`http`**: `health = "/healthz"` (inherits primary port), `"http://:8080/healthz"`, or `{ kind = http, path = ..., port = ..., interval = 2s }`
- **`tcp`**: `health = "tcp:5432"` or `{ kind = tcp, port = 5432, interval = 2s }`
- **`exec`**: `health = "exec:pg_isready -U pulse -d pulsedb"` or full table:

```dcf
health {
  kind = exec
  cmd = ["pg_isready", "-U", "pulse", "-d", "pulsedb"]
  interval = 1s
  timeout = 2s
}
```

Exec probes of container workloads (`runtime = oci | containerd | crun`) run **inside the workload's container** through its runtime CLI (`podman exec <container> <cmd...>`, `ctr tasks exec`, `crun exec`), both while a replica starts and on every worker-agent refresh — so `health = "exec:valkey-cli ping"` needs `valkey-cli` in the image, not on the node. `timeout` (default 2s) bounds the whole exec. For `runtime = process` workloads the command runs on the host.

`http` and `tcp` probes connect to the same target while a replica starts (and during rollouts) and on every worker-agent refresh:

| Workload | Probe target |
| --- | --- |
| `runtime = process`, `runtime = crun` (host network), `network = host` | `127.0.0.1:<port>` on the node |
| OCI container, probe port **published** (listed under `port`/`ports`) | `127.0.0.1:<host port>` on the node: the port itself for replica 0, the replica's own ephemeral host port for extra and surge replicas (recorded at start, or looked up with `<cli> port <container> <port>`) |
| OCI container, probe port **not published** (internal-only `networks`, `network = none`, a port not in `ports`), and every `ctr` container | **inside the container**, through its runtime CLI: `podman exec <container> sh -c '...'` (or `nerdctl exec`, `ctr tasks exec`) checks `127.0.0.1:<port>` in the container's own network namespace |

The in-container check needs `sh` plus `bash` (its `/dev/tcp`) or `nc` for `tcp`, and `curl`, `wget` or `bash` for `http` (a 2xx/3xx status is healthy; `wget` follows redirects). Most images have one; for a distroless or `scratch` image use an `exec` probe of the service's own client, or publish the port. desk does not dial container IPs: rootless podman/nerdctl, podman `internal` networks and Docker Desktop do not route them to the host.

```dcf
network { networks { "cache-net" { internal = true } } }
workloads = [
  // Nothing is published: the probe runs `nc`/bash inside the valkey container against 127.0.0.1:6379.
  { name = valkey, image = "docker.io/valkey/valkey:8", networks = [cache-net], health = "tcp:6379" }
]
```

## Config Files

A workload can carry its own config files, so its manifest is self-contained. desk renders structured `yaml`, `toml` and `json` tables (keys in the order written), writes each file under its state directory per revision and bind-mounts it read-only into the container at the given path:

```dcf
workloads {
  core {
    image = "docker.io/searxng/searxng:2026.11.1-8b35dcd2e"
    port = 8080
    secrets { SEARXNG_SECRET = searxng_secret }
    files {
      "/etc/searxng/settings.yml" {
        yaml {
          use_default_settings = true
          general { debug = false, instance_name = "Private search" }
          search { formats = [html] }
          server { limiter = true, public_instance = false, image_proxy = false }
          valkey { url = "valkey://valkey:6379/0" }
        }
      }
      "/etc/searxng/limiter.toml" {
        toml {
          botdetection {
            trusted_proxies = ["127.0.0.0/8", "::1"]
            ip_limit { link_token = false }
            ip_lists { pass_searxng_org = false }
          }
        }
      }
    }
  }
}
```

`settings.yml` comes out as

```yaml
use_default_settings: true
general:
  debug: false
  instance_name: Private search
search:
  formats:
    - html
server:
  limiter: true
  public_instance: false
  image_proxy: false
valkey:
  url: valkey://valkey:6379/0
```

and `limiter.toml` as

```toml
[botdetection]
trusted_proxies = ["127.0.0.0/8", "::1"]

[botdetection.ip_limit]
link_token = false

[botdetection.ip_lists]
pass_searxng_org = false
```

A file can also take `content = "..."` (verbatim) or `secret = "<ref>"` (a secret's value, written `0600`), and `mode`/`owner`. Changing any file rolls the workload out like any other spec change. Process workloads cannot take `files`. See [Config Files](CONFIG.md#config-files-files) for the rendering rules, permissions, secrets and validation.

## Rolling Updates, Rollback & Autoscaling

Configure rolling updates with `rollout { strategy = rolling, max_surge = 1, drain_timeout = 15s, ready_timeout = 45s }`. On multi-node clusters, if a new revision fails to become healthy within `ready_timeout`, the control plane automatically rolls back to the last healthy revision.

```bash
desk rollout status
desk history
desk rollback
```

Add CPU-targeted autoscaling with `scale { min = 2, max = 10, target_cpu = 65 }` and recurring tasks with `schedules = [{ name = audit, cron = "0 * * * *", cmd = [...] }]`.

Schedules use 5-field cron in UTC. `desk dev` runs them on the dev machine. `desk server` (the HA leader under `--pg-url`) sends each due run to the agent of a ready node holding a replica of the workload, preferring a running one. The agent runs it there the way it runs a `before_switch` hook, never on the control plane host. Either way the command gets the workload's `env` and secrets and runs in its `workdir`. Schedules of workloads emitted by operators run too; for an out-of-process operator, `desk server` uses the workload spec the operator returned at the last apply. Each run is claimed in the state store before it is started or queued, and a queued run waits in that store, not in a server's memory (under `--pg-url`, in Postgres, shared by every replica). The agent gets it with its next heartbeat to any replica, and only once: a restart or a leader failover neither loses a run that no agent has received yet nor sends one again that an agent already received. If desk was down when a run was due, the latest missed run of each schedule fires once when it is back, provided it was due within the last hour and after the revision that declared it was applied. A failed run (non-zero exit, no ready node, or no result within an hour) is recorded as a `cron_failed` event and audit entry, and is sent to the alert webhook.

## Zero-Duplication Draw & Dam Integration

When a workload imports outputs from `draw` and `dam` via `env { use "../generated/dev/api.dcf", use "../generated/dev/infra.dcf" }`, Desk automatically derives:

- `image` from `IMAGE_DIGEST` (when `PUSHED = "true"`) or `IMAGE`
- `network` from `OCI_NETWORK`
- Auto-rebuild on save in `desk dev` when `draw = "../draw/api.dcf"` is set
