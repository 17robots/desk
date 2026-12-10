# Operators & CRDs

Desk includes built-in operators for stateful data services and a simple HTTP protocol for writing custom CRD operators in Dyn (or any language).

## Built-in Postgres Operator

Declare a managed PostgreSQL instance in `resources`:

```dcf
resources {
  "postgres.main" {
    version = "16"
    database = pulsedb
    user = pulse
    storage = 1GiB
    port = 5432
  }
}
```

The built-in operator automatically:
1. Validates the spec against `$desk/operators/postgres`.
2. Generates and stores an AEAD-encrypted password secret (`pg-main-password`).
3. Emits a `pg-main` workload with a cluster-scoped persistent volume (`pg-<cluster>-main`) and an OCI `exec` readiness probe running `pg_isready`.

## Built-in Redis Operator

```dcf
resources {
  "redis.cache" {
    version = "7-alpine"
    memory = 256MiB
    port = 6379
  }
}
```

Automatically provisions `redis-cache-password` (AEAD encrypted), runs Redis with `--requirepass` and `--appendonly yes`, sets the container memory limit from `memory`, and exposes TCP readiness checks. Registering an external HTTP operator named `redis` overrides the built-in operator seamlessly.

## Declarative `bind` & Cross-Namespace Secrets

Workloads connect to custom resources with `bind`:

```dcf
workloads {
  api {
    bind = ["postgres.main", "data/redis.cache"]
    secrets {
      SIGNING_KEY = api_signing_key
      SHARED_KEY = "ops/shared_token"
    }
  }
}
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

Against a server (`--server URL --token TOK`, or the current context), registering, listing and removing operators (`desk operator rm <kind>`) take a cluster-wide admin and go through `/api/v1/operators`; the server fetches and checks the schema. Under `desk server --pg-url` a registration made through one replica reaches all of them (see [docs/ENTERPRISE.md](ENTERPRISE.md)). With `--state PATH` the commands edit that state file directly, for a server that is not running.

Any HTTP operator works the same way, including `dam-operator-bridge` for AWS, GCP and Cloudflare resources. Declare the resource with flat properties (or an explicit `spec { ... }`):

```bash
desk operator register aws.s3_bucket http://127.0.0.1:18990
```

```dcf
resources {
  uploads {
    kind = aws.s3_bucket
    bucket = "my-app-uploads"
    region = us-east-1
  }
}
```

Outputs are stored as encrypted secrets (`uploads-bucket`, `uploads-arn`) and can be consumed via `secrets { ... }` or `bind = ["aws.s3_bucket.uploads"]`.

### HTTP Operator Protocol

An operator exposes just two endpoints:
- `GET /schema` — returns a `.schema.dcf` document defining valid `spec { ... }` fields.
- `POST /reconcile` — receives `{"kind","name","namespace","spec_dcf"}` and returns `{"phase","message","workloads":[...],"secrets":[{"name","value"}]}`.

The operator is called when desk places workloads (on apply, and when it reschedules them), never for a preview such as `desk diff`. The workloads it returns are placed like declared ones, and their `schedules` run too: `desk server` takes them from the spec stored with each placed replica, so it does not call the operator again on every cron pass.

The secrets an operator returns are stored encrypted in the state store as soon as it returns them, and `desk server` keeps them even when the apply they came with is then refused (denied by RBAC, a quota or a policy, unschedulable, or lost to another control-plane replica's change): the operator may already use them, such as the password of a database user it created. Everything else the refused apply wrote is rolled back.
