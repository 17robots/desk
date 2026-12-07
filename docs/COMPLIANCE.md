# Enterprise Compliance Control Mapping

This document maps `desk` + `draw` + `dam` native capabilities to **SOC 2 Type II**, **ISO/IEC 27001**, **HIPAA**, and **PCI-DSS 4.0** technical controls.

---

## 1. Access Control & Least Privilege (SOC 2 CC6.1–CC6.3 · ISO A.9 · PCI Req. 7–8)

| Requirement | Native `17robots` Enforcement |
| --- | --- |
| Federated SSO / Short-lived identities | Built-in OIDC/JWKS verifier (`--oidc-issuer`, `--oidc-jwks-url`, `--oidc-audience`) supporting Okta, Entra ID, Keycloak, Google, and GitHub Actions OIDC. |
| Role-Based Access Control (RBAC) | Namespace-scoped `rbac { roles ... bindings ... }` enforced on every read/apply/scale/exec/drain/volume API call. |
| Token Revocation | Revocable HMAC-SHA256 `dsk2` tokens (`POST /api/v1/tokens/revoke`, persisted in SQLite & replicated via PostgreSQL HA). |
| Mutual TLS (mTLS) | `--tls-cert`, `--tls-key`, `--tls-client-ca` enforce X.509 client-certificate authentication between worker agents, CLI, and control plane. |
| Web Console XSS/Clickjacking Protection | Strict CSP (`default-src 'self'; frame-ancestors 'none'`), `X-Frame-Options: DENY`, `X-Content-Type-Options: nosniff`, `sessionStorage`-only credentials. |

---

## 2. Data Protection & Encryption (SOC 2 CC6.7 · ISO A.10 · HIPAA §164.312(a)(2)(iv) · PCI Req. 3–4)

| Requirement | Native `17robots` Enforcement |
| --- | --- |
| Encryption in Transit | TLS 1.3 on control plane, ACME automated HTTPS on edge ingress, WireGuard X25519 east-west mesh, and `hostssl` PostgreSQL HA transport. |
| Encryption at Rest + KMS Key Rotation | ChaCha20-Poly1305 AEAD secrets wrapped with external KMS (`DESK_KMS_KEY` supporting Vault Transit, AWS KMS, GCP Cloud KMS) and zero-downtime `desk secret rewrap`. |
| Encrypted Backups | `desk snapshot push/restore` encrypts volume archives client-side with ChaCha20-Poly1305 AEAD before SigV4 upload to S3. |
| Block Storage Split-Brain Protection | CSI `ReadWriteOnce` volumes enforce strict detach-before-attach fencing with monotonic `generation` epochs on node drain or `SIGKILL` failover. |

---

## 3. Admission Guardrails & Supply-Chain Integrity (SOC 2 CC8.1 · ISO A.12.6 · PCI Req. 6)

| Requirement | Native `17robots` Enforcement |
| --- | --- |
| Policy-as-Code Enforcement | Server-side `policies { ... }` / `--policy` blocks non-compliant workloads with **HTTP 422** (`require_non_root`, `require_read_only_rootfs`, `require_no_new_privileges`, `require_sandbox`, `require_signed_images`, `require_slsa_provenance`, `allowed_registries`, `required_labels`, `forbid_host_network`). |
| Pre-Flight Visual Change Review | `POST /api/v1/diff` and Web Console Manifest & Diff Studio validate schema, quotas, policy rules, and line-by-line diffs prior to apply. |
| Signed Container Images & Provenance | `draw sign` + `desk` `verify_key` enforce RFC 8032 Ed25519 `.sig` and DSSE SLSA v1.0 `.att` provenance before container launch. |
| SBOM & Minimal Attack Surface | CycloneDX 1.5 SBOMs emitted on every build (`draw sbom`) and release (`desk-<ver>-sbom.cdx.json`); zero `curl`/Python/JVM runtime dependencies. |
| Workload Isolation & Multi-Tenancy | Hardened OCI v1.2 / `crun` / `containerd` / gVisor / Kata / Firecracker sandboxes, per-namespace CPU/RAM/PID quotas, and default-deny L3/L4 nftables network policies blocking cloud IMDS (`169.254.169.254`). |

---

## 4. Audit Logging, Monitoring & Availability (SOC 2 CC7.2–CC7.4 · ISO A.12.4 · HIPAA §164.312(b) · PCI Req. 10)

| Requirement | Native `17robots` Enforcement |
| --- | --- |
| Tamper-Evident Audit Trail | Every mutation, policy denial, RBAC denial, drain, secret access, and volume change is appended to a SHA-256 hash-chained `audit_log`; `desk audit --verify` (HTTP 409 on tamper) pinpoints any altered row. |
| Real-Time SIEM Forwarding | `--audit-webhook` streams structured JSON audit events asynchronously over native TLS 1.3 to Splunk, Datadog, Sentinel, or Elastic. |
| Metrics & Alerting | Prometheus `/metrics` endpoint plus native OTLP/HTTP (`--otlp-endpoint`) export. |
| High Availability & Disaster Recovery | PostgreSQL 16 HA leader election + advisory locks (`257 ms` `SIGKILL` failover), PDB-safe rolling node upgrades (`desk upgrade`), automatic probe-timeout rollback, and multi-region federation with automatic cross-region rollback. |
