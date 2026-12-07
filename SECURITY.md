# Security Policy & Cryptographic Inventory

## Supported Versions & Release Policy

| Release Track | Status | Security Fixes |
| --- | --- | --- |
| `0.17.x` (Current) | Active | Yes (critical & high patches within 72h) |
| `0.16.x` | Maintenance | Critical security patches |
| `< 0.16.0` | End of Life | Upgrade to `0.17.x` |

## Reporting a Vulnerability

Please **do not** open a public GitHub issue for security vulnerabilities.
Report vulnerabilities privately via GitHub Security Advisories (`https://github.com/17robots/desk/security/advisories/new`) or email `security@17robots.org` with:
- Affected component & version (`desk version`)
- Reproduction steps or proof-of-concept manifest
- Impact assessment

We acknowledge reports within 24 hours and coordinate disclosure after a patched release and updated `SHA256SUMS.txt` / CycloneDX SBOM are published.

## Cryptographic Inventory

All cryptographic primitives in `desk` are implemented in memory-safe pure Dyn (no OpenSSL / libcurl subprocess dependencies):

| Subsystem | Primitive | Standard / Notes |
| --- | --- | --- |
| **Control Plane & Ingress Transport** | TLS 1.3 (optional mTLS client certs + ACME P-256) | RFC 8446, OS system CA roots |
| **Secrets at Rest** | ChaCha20-Poly1305 AEAD (`v2` envelope) | RFC 8439, unique 96-bit CSPRNG nonce per write |
| **External KMS Key Wrapping** | Envelope KEK via HashiCorp Vault Transit, AWS KMS (SigV4), GCP Cloud KMS | Native `std/net/http` TLS 1.3 client (zero `curl`) |
| **Audit Log Integrity** | SHA-256 cryptographic hash chain (`prev_hash -> entry_hash`) | Verifiable via `desk audit --verify` / `GET /api/v1/audit/verify` |
| **Image Supply-Chain Verification** | Ed25519 signature verification (`draw` `.sig` + DSSE SLSA v1.0 `.att`) | RFC 8032 |
| **Service Mesh Overlay** | WireGuard X25519 keypairs | RFC 7748 |
| **RBAC & Federation Auth** | OIDC RS256/ES256 JWKS verification + HMAC-SHA256 revocable `dsk2` tokens | RFC 7519 / RFC 2104 |
| **Volume Snapshots** | ChaCha20-Poly1305 AEAD + AWS SigV4 S3 transport | Zero plaintext disk staging |

## Supply-Chain & Memory Safety Verification

Every tagged release of `desk` is verified in CI with:
- Lifetime & integer-overflow sanitizers (`dyn test core --check-lifetimes --check-overflow`)
- Dynamic data-race detection (`dyn test core --race`)
- Continuous mutation fuzzing (`dyn fuzz core --check-lifetimes`) on untrusted network/YAML/JWT parsers
- Reproducible release checksums (`SHA256SUMS.txt`) and CycloneDX 1.5 Software Bill of Materials (`desk-<version>-sbom.cdx.json`)
- Zero `curl` runtime dependency (verified under `PATH=/nonexistent`)
