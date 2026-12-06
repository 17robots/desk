# Multi-Node, Mesh, TLS & GitOps

The same `desk` binary runs the control plane server, worker node agents, multi-node edge ingress, and GitOps controller.

## Control Plane & Worker Agents

Start the control plane server (with SQLite or PostgreSQL state via `--pg-url`):

```bash
desk server --port 7443 --token "$MASTER_TOKEN" --tls-cert cert.pem --tls-key key.pem
```

Join worker nodes with capacity and scheduling labels:

```bash
desk agent \
  --server https://cp.example.com:7443 \
  --token "$MASTER_TOKEN" \
  --name worker-1 \
  --address 10.0.1.11 \
  --labels "env=prod,az=a,tier=app" \
  --cpu 4000 \
  --memory 4294967296
```

Configure a reusable CLI context in `~/.desk/config.dcf`:

```bash
desk context set prod --server https://cp.example.com:7443 --token "$MASTER_TOKEN"
desk context use prod
desk nodes
desk apply deploy/prod.dcf
```

## Scheduling, Maintenance & Auto-Rollback

- Workloads spread across healthy worker nodes respecting CPU/memory capacity, label selectors, and anti-affinity.
- `desk cordon <node>`, `desk uncordon <node>`, and `desk drain <node>` handle zero-downtime maintenance.
- `desk rollout status` reports rollout progress and automatic rollback state if a revision fails readiness checks before `ready_timeout`.

## WireGuard Mesh & Service Discovery

Enable `network { mesh = true, dns_domain = prod.pulse.local }` to generate overlay IPs and export ready-to-apply WireGuard configs:

```bash
desk dns
desk mesh
desk mesh config worker-1 > /etc/wireguard/wg0.conf
```

## Edge Ingress & Pure-Dyn ACME TLS

Run the multi-node edge reverse proxy with built-in RFC 8555 ACME v2 HTTP-01 certificate provisioning (zero `certbot` or external TLS sidecars):

```bash
desk ingress \
  --server https://cp.example.com:7443 \
  --token "$MASTER_TOKEN" \
  --port 443 \
  --acme-domain app.example.com \
  --acme-email ops@example.com
```

## Signed RBAC Tokens

Declare roles and bindings in `cluster.dcf`:

```dcf
rbac {
  roles = [
    { name = deployer, namespaces = [app], permissions = [read, apply] }
    { name = viewer, namespaces = [app], permissions = [read] }
  ]
  bindings = [
    { subject = "ci-bot", role = deployer }
  ]
}
```

Mint an HMAC-signed per-subject token:

```bash
desk token mint ci-bot --token "$MASTER_TOKEN"
```

## GitOps Sync Controller

Continuously reconcile a cluster directly from a Git repository:

```bash
desk gitops deploy/prod.dcf
# Or run a single sync pass in CI:
desk gitops deploy/prod.dcf --once
```
