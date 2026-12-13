# Getting Started

Desk is a single-binary container and workload orchestrator driven by typed [DCF](https://17robots.github.io/dcf/) manifests. It runs the same `cluster.dcf` locally on your laptop (with Podman, Docker, or native processes) and across multi-node clusters.

## Install

Install Desk (and optionally DCF, Dam, and Draw) via [mise](https://mise.jdx.dev/):

```bash
mise use -g github:17robots/dcf@latest github:17robots/desk@latest
desk --version
```

Prebuilt releases cover Linux x86_64, Linux arm64 and macOS on Apple Silicon. On Linux it needs glibc 2.34+ (Debian 12, Ubuntu 22.04, Raspberry Pi OS bookworm or newer) and `libsqlite3` and `libssl3`. Upgrade later with `desk self-update`.

On first run (and automatically after every upgrade), Desk installs its DCF schemas into `~/.desk/schemas` and registers the `$desk` prefix in `~/.config/dcf/prefixes.dcf` so `dcf check` and `dcf lsp` work immediately in your editor.

## Quickstart

### Bare-Minimum Quickstart (4 lines)

Start a single-command local control plane with an auto-joined worker and the embedded Web Console:

```bash
desk server --dev
desk init cluster.dcf
desk apply cluster.dcf --server http://127.0.0.1:7443 --token desk-dev-token
open http://127.0.0.1:7443/ui
```

The `/ui` console starts in **Simple** mode (Workloads, real-time SSE Live Logs, Deploy Manifest) and toggles to **Full** mode for Nodes, Web Terminal, Storage/Secrets/Networking, Federation, and Audit. Set `DIAL_UI_URL`, `DOOR_UI_URL`, or `DECK_UI_URL` when starting `desk server` to show the **17robots suite** switcher in the sidebar footer.

### Standalone Local Manifest

Scaffold a starter cluster manifest:

```bash
desk init cluster.dcf
```

This creates a typed manifest referencing `//@schema $desk/cluster`:

```dcf
//@schema $desk/cluster
name = my-app
namespace = app

network {
  ingress_port = 8080
}

workloads {
  web {
    runtime = process
    cmd = "echo hello-from-desk && sleep 3600"
  }
}
```

Validate, preview the plan, and apply:

```bash
desk validate cluster.dcf
desk diff cluster.dcf
desk apply cluster.dcf
desk status
```

## Live Development Loop

Run `desk dev cluster.dcf` to watch your manifest (and any linked `draw` image recipes), supervise crashed processes, run cron schedules, and serve local HTTP ingress on `network.ingress_port`:

```bash
desk dev cluster.dcf
```

If your cluster declares `infra = "../infra/dev.dcf"` (a [Dam](https://17robots.github.io/dam/) stack) or workloads declare `draw = "../draw/api.dcf"`, bootstrap everything in a single command:

```bash
desk apply deploy/dev.dcf --with-infra --build
```

## Inspect & Tear Down

```bash
desk get all
desk logs web --ns app -f
desk exec -it web --ns app -- /bin/sh
desk ui
desk down --volumes
```

Pass `--volumes` (or `-v`) to `desk down` to remove named persistent OCI volumes managed by the cluster.

## Importing from Docker Compose

Already have a `docker-compose.yml`? Convert it straight to a schema-checked `cluster.dcf`:

```bash
desk import docker-compose.yml -o cluster.dcf
desk validate cluster.dcf
```

## Live External Secrets (`dial://`), Auto-Rollout & Image Locking

Workloads can pull secrets directly from [Dial](https://17robots.github.io/dial/) (`dial://ns/path`), environment variables (`env://VAR`), or mounted files (`file:///run/secrets/...`). On a `desk server` control plane these are read on the server's host, so adding `env://` and `file://` references needs cluster-wide admin and the server's own credentials are off limits; bare secret names come only from `desk secret set` there (see [Secret References](CONFIG.md#secret-references)):

```dcf
workloads {
  app {
    image = "myapp:v1"
    secrets {
      DB_PASSWORD = "dial://prod/db_password"
    }
  }
}
```

Whenever a `dial://` secret rotates (`v1 -> v2`), `desk` automatically detects the version bump and triggers a zero-downtime rolling restart. To pin mutable tags to immutable `@sha256:...` digests before deploying:

```bash
desk lock cluster.dcf            # writes desk.images.lock
desk apply cluster.dcf --locked  # refuses to deploy unpinned images
```
