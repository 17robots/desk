# Migrating from Kubernetes & Helm to Desk

`desk` replaces the Kubernetes control plane, Helm, Ingress controllers, OPA Gatekeeper, and ArgoCD with a single ~1.5 MiB native binary and strongly-typed `.dcf` manifests.

## 1. One-Command Import (YAML or Helm Chart)

### From Kubernetes Multi-Document YAML
```bash
desk import ./k8s/production.yaml -o cluster.dcf
desk validate cluster.dcf
```

### Directly from a Helm Chart
```bash
desk import --helm ./charts/myapp --release myapp -f values-prod.yaml --set image.tag=v2.4.0 -o cluster.dcf
desk validate cluster.dcf
```

## 2. Concept Mapping (Kubernetes → Desk)

| Kubernetes / Ecosystem | Desk Native Equivalent |
|---|---|
| `Deployment` / `StatefulSet` | `workloads { <name> { replicas = N, volumes = [...] } }` |
| `DaemonSet` | `workloads { <name> { mode = daemon } }` |
| `Job` / `CronJob` | `mode = job` / `schedules = [{ name, cron, cmd }]` |
| `Service` + CoreDNS | Automatic `<workload>.<ns>.cluster.local` + east-west proxy |
| `Ingress` + NGINX / Envoy + cert-manager | `ingress { host, path, port, tls = true }` + `desk ingress --http2 --http3 --acme-auto` |
| `ConfigMap` | Typed `env { ... }` or `use ./config.dcf` |
| `Secret` + SealedSecrets / Vault Agent | `desk secret set` (AEAD v2 per-namespace DEK + `DESK_KMS_KEY`) |
| `PodDisruptionBudget` | `min_available = N` (enforced by `desk drain` & `desk upgrade`) |
| `HorizontalPodAutoscaler` | `scale { min, max, target_cpu, target_memory_mib, cooldown }` |
| `NetworkPolicy` + Cilium/Calico | `network_policies` + `network.multi_tenant = true` (`nftables`) |
| `ResourceQuota` | `quotas { <ns> { max_cpu_millicores, max_memory, max_replicas, max_pids } }` |
| OPA Gatekeeper / Kyverno | Built-in `policies { ... }` & `desk server --policy security.dcf` (HTTP 422) |
| ArgoCD / Flux | Built-in `gitops { repo, branch, path, interval }` & `desk federation rollout` |
| Kubernetes Dashboard / Lens | Built-in `desk server --ui` (zero-dependency console at `/ui`) & `desk ui` TUI |

## 3. Zero-Downtime Cutover Checklist

1. Import your manifests: `desk import --helm ./chart -f values.yaml -o cluster.dcf`.
2. Load secrets into Desk: `desk secret set <name> <value> --ns <ns>`.
3. Enforce organization guardrails: `desk policy check cluster.dcf --policy org-policy.dcf`.
4. Preview diff: `desk diff cluster.dcf`.
5. Apply to staging or progressive multi-region fleet: `desk federation rollout federation.dcf cluster.dcf`.
6. Shift edge DNS / load balancer traffic to `desk ingress` (supports PROXY Protocol v1/v2 + HTTP/2 + HTTP/3 + IPv6 dual-stack).
