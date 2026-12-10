# Desk Benchmarks & Chaos Engineering Proof

Most measurements below are reproducible on this repository with [`scripts/chaos_bench.py`](scripts/chaos_bench.py); the multi-AZ CSI, GPU and 6-node soak rows with [`scripts/enterprise_soak.py`](scripts/enterprise_soak.py) (`python3 scripts/enterprise_soak.py ./build/desk`). Both run weekly against a release build ([`.github/workflows/soak.yml`](.github/workflows/soak.yml)).

```bash
dyn build --release --output build/desk .
python3 scripts/chaos_bench.py ./build/desk
```

## Measured Production Metrics (`desk v0.15–v0.17`, Linux x86_64)

| Benchmark / Chaos Drill | Measured Result | Memory / Resource Stability |
|---|---|---|
| **Control Plane API Soak** (8,000 reqs, 16 concurrent workers) | **101,045 req/s** · p50 `0.097 ms` · p95 `0.307 ms` · p99 `0.438 ms` | RSS `7.51 → 7.61 MiB` (`+0.09 MiB`) · FDs `19 → 19` (0 leaks) |
| **HTTP/2 + Keep-Alive Edge Ingress** (2,100 reqs, 16 H2 workers) | **38,127 req/s** · **99.8%** backend socket reuse (`2096 hits / 4 misses`) | RSS `15.0 → 16.8 MiB` · FDs `16 → 20` (0 leaks) |
| **PostgreSQL 16 HA `SIGKILL` Leader Failover** | **257 ms** standby promotion · zero lost state/revocations | Active SSL/STARTTLS (`hostssl`-only PG 16) |
| **Worker Node `SIGKILL` Auto-Reschedule** (`--node-ttl 2`) | **3,042 ms** detection + 2/2 replicas evacuated to surviving node | Automatic PDB-aware rescheduling |
| **6-Node Multi-AZ `SIGKILL` CSI EBS RWO Failover** (`scripts/enterprise_soak.py`) | **2,920 ms** `DetachVolume` → fenced `gen=2` → `AttachVolume` (`az1-cpu-1 → az1-cpu-2`) | **0 split-brain double-mounts** · pure-Dyn AWS SigV4 (zero `curl`) |
| **Live 6-Node Mixed Soak** (2,000 `/volumes`+`/diff`+`/audit/verify`+`/status` reqs + 5 active agents) | **6,101 req/s** · p50 `1.77 ms` · p99 `4.44 ms` | RSS `7.87 → 8.39 MiB` · FDs `19 → 19` (0 leaks) · Audit chain INTACT |
| **Multi-Region Federation Auto-Rollback** (`eu-west` HTTP 422 policy deny) | **3.2 ms** cross-region halt + automatic `us-east` rollback to rev 1 | Zero partial-fleet drift |
| **Tamper-Evident Audit Chain Verification** | **0.20 ms** SHA-256 chain verification · **HTTP 409** on 1-byte tamper | Exact `broken_id` pinpointed |
| **1,000-Node / 10,000-Replica Scheduler Unit Benchmark** | Sub-second bin-packing, GPU/MIG & zone-topology placement | Arena-scoped zero-GC allocation |

## Sanitizer & Mutation Fuzz Coverage

Every CI run ([`.github/workflows/test.yml`](.github/workflows/test.yml)) runs `dyn vet .`, the unit tests under `--check-memory --check-overflow` and under `--race`, and `dyn fuzz core --iterations 2000 --check-memory` over the untrusted-input fuzz targets (PROXY protocol v1/v2, IPv6/URL/PG-URL parsers, the multi-document Kubernetes YAML importer, the OIDC JWT/JWKS verifier, HTTP/1.1 framing and the XFF extractor).
