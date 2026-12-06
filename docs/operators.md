# Operators & CRDs

Desk includes built-in operators for stateful data services and a simple HTTP protocol for writing custom CRD operators in Dyn (or any language).

## Built-in Postgres Operator

Declare a managed PostgreSQL instance in `resources`:

```dcf
resources = [
  {
    kind = postgres
    name = main
    namespace = app
    spec {
      version = "16"
      database = pulsedb
      user = pulse
      storage = 1GiB
      port = 5432
    }
  }
]
```

The built-in operator automatically:
1. Validates `spec` against `$desk/operators/postgres`.
2. Generates and stores an AEAD-encrypted password secret (`pg-main-password`).
3. Emits a `pg-main` workload with a cluster-scoped persistent volume (`pg-<cluster>-main`) and an OCI `exec` readiness probe running `pg_isready`.

## Built-in Redis Operator

```dcf
resources = [
  {
    kind = redis
    name = cache
    namespace = app
    spec {
      version = "7-alpine"
      memory = 256MiB
      port = 6379
    }
  }
]
```

Automatically provisions `redis-cache-password` (AEAD encrypted), runs Redis with `--requirepass` and `--maxmemory`, and exposes TCP readiness checks. Registering an external HTTP operator named `redis` overrides the built-in operator seamlessly.

## Declarative `bind` & Cross-Namespace Secrets

Workloads connect to custom resources with `bind`:

```dcf
workloads = [
  {
    name = api
    namespace = app
    runtime = oci
    bind = ["postgres.main", "data/redis.cache"]
    secrets {
      SIGNING_KEY = "api_signing_key"
      SHARED_KEY = "ops/shared_token"
    }
  }
]
```

- `bind = ["postgres.main"]` injects `DB_HOST`, `DB_PORT`, `DB_NAME`, `DB_USER`, and decrypted `DB_PASSWORD`, and adds an implicit startup dependency on `pg-main`.
- `bind = ["data/redis.cache"]` injects `REDIS_HOST`, `REDIS_PORT`, and cross-namespace secret `data/redis-cache-password` into `REDIS_PASSWORD`.
- Any workload can reference secrets across namespaces with `KEY = "other_ns/secret_name"`.

## Scaffolding Custom HTTP Operators

Scaffold a ready-to-build pure-Dyn HTTP operator for any custom kind:

```bash
desk operator init memcached
cd desk-operator-memcached
dyn build . --output desk-operator-memcached
./desk-operator-memcached --port 17920
```

Register it with Desk:

```bash
desk operator register memcached http://127.0.0.1:17920
desk operator list
```

### HTTP Operator Protocol

An operator exposes just two endpoints:
- `GET /schema` — returns a `.schema.dcf` document defining valid `spec { ... }` fields.
- `POST /reconcile` — receives `{"kind","name","namespace","spec_dcf"}` and returns `{"phase","message","workloads":[...],"secrets":[{"name","value"}]}`.
