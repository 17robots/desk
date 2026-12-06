# Desk Enterprise Production Guide

This guide covers deploying `desk` in regulated, multi-tenant, high-availability enterprise environments.

## 1. High-Availability Control Plane (PostgreSQL + TLS + KMS)

Run 2+ stateless `desk server` replicas backed by PostgreSQL 16 with TLS (`sslmode=verify-full`) and external KMS envelope encryption:

```bash
export DESK_KMS_KEY="vault://vault.corp.internal:8200/v1/transit/keys/desk-kek"
export VAULT_TOKEN="hvs...."
# Or AWS KMS:  export DESK_KMS_KEY="aws-kms://arn:aws:kms:us-east-1:123456789012:key/..."
# Or GCP KMS:  export DESK_KMS_KEY="gcp-kms://projects/my-proj/locations/global/keyRings/desk/cryptoKeys/kek"

desk server \
  --bind 0.0.0.0 \
  --port 7443 \
  --pg-url "postgres://desk:pw@pg.corp.internal:5432/desk?sslmode=verify-full" \
  --tls-cert /etc/desk/server.crt \
  --tls-key /etc/desk/server.key \
  --tls-client-ca /etc/desk/client-ca.crt \
  --oidc-issuer "https://idp.corp.internal" \
  --oidc-jwks-url "https://idp.corp.internal/.well-known/jwks.json" \
  --oidc-audience "desk-prod" \
  --policy /etc/desk/org-policy.dcf \
  --audit-webhook "https://siem.corp.internal/api/desk-audit" \
  --otlp-endpoint "https://otel.corp.internal:4318" \
  --ui
```

### Zero-Downtime Master Key Rotation
```bash
desk secret rewrap --kms-key "aws-kms://arn:aws:kms:us-east-1:123456789012:key/new-kek"
```

## 2. Policy-as-Code Admission Guardrails

Enforce cluster-wide security & supply-chain rules via `--policy /etc/desk/org-policy.dcf` (returns HTTP 422 and logs `denied_policy` on violation):

```dcf
require_read_only_rootfs = true
require_non_root = true
require_no_new_privileges = true
require_sandbox = true
allowed_sandboxes = ["gvisor", "kata", "firecracker"]
require_signed_images = true
require_slsa_provenance = true
allowed_registries = ["ghcr.io/myorg/"]
required_labels = ["owner", "tier"]
max_replicas_per_workload = 50
forbid_host_network = true
```

## 3. Tamper-Evident Audit Chain & SIEM

Every control-plane action is SHA-256 hash-chained (`prev_hash` → `entry_hash`) in both SQLite and PostgreSQL and streamed asynchronously to `--audit-webhook`:

```bash
desk audit --verify --server https://cp.corp.internal:7443 --token "$DESK_TOKEN"
```

## 4. Multi-Region Progressive Rollouts & Rolling Node Maintenance

```bash
# Check health across global fleet
desk federation status federation.dcf

# Progressive wave rollout (us-east -> eu-west -> ap-south) with automatic rollback on failure
desk federation rollout federation.dcf cluster.dcf

# Zero-downtime PDB-safe rolling maintenance across worker nodes
desk upgrade --server https://us-east.corp.internal:7443 --token "$DESK_TOKEN"
```

## 5. Edge Ingress (HTTP/2 + HTTP/3 + IPv6 Dual-Stack + Multi-Tenant SNI)

```bash
desk ingress \
  --server https://cp.corp.internal:7443 \
  --token "$DESK_TOKEN" \
  --bind :: \
  --port 443 \
  --tls-dir /etc/desk/certs \
  --http2 --http3 \
  --proxy-protocol \
  --acme-auto \
  --rate-limit 1000
```
