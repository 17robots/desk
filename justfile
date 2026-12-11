set shell := ["bash", "-euo", "pipefail", "-c"]
dyn := env('DYN', 'mise exec -- dyn')
dcf := env('DCF', 'mise exec -- dcf')

# Fetch dependencies
deps:
    {{dyn}} get

# Validate all DCF schemas and example manifests
schemas:
    {{dcf}} schema schemas/probe.schema.dcf
    {{dcf}} schema schemas/workload.schema.dcf
    {{dcf}} schema schemas/rbac.schema.dcf
    {{dcf}} schema schemas/resource.schema.dcf
    {{dcf}} schema schemas/cluster.schema.dcf
    {{dcf}} schema schemas/federation.schema.dcf
    {{dcf}} check examples/local.dcf
    {{dcf}} check examples/services/api_base.dcf
    {{dcf}} check examples/services/api_prod.dcf
    {{dcf}} check examples/services/worker.dcf
    {{dcf}} check examples/prod_cluster.dcf

# Typecheck all Dyn packages
check:
    {{dyn}} check .

# Run Dyn unit tests
test: schemas
    {{dyn}} test core

# Build the desk binary
build:
    mkdir -p build
    {{dyn}} build . --output build/desk

# Build optimized release binary
release:
    mkdir -p build
    {{dyn}} build . --release --output build/desk

# Install release binary & DCF schemas for dcf lsp into ~/.local/bin and ~/.desk/schemas
install: release
    mkdir -p ~/.local/bin
    install -m 755 build/desk ~/.local/bin/desk
    ~/.local/bin/desk schemas

# Format all Dyn sources
fmt:
    {{dyn}} fmt main.dyn
    {{dyn}} fmt core
    {{dyn}} fmt cli

# Build the static documentation site into build/site
site:
    mkdir -p build
    {{dyn}} build site --release --output build/desk-site
    ./build/desk-site . build/site

# Run full verification suite (schemas, unit tests, build, single-node & multi-node smoke suites)
verify: test build
    ./scripts/smoke.sh ./build/desk
    ./scripts/smoke_multinode.sh ./build/desk

# Run one smoke suite (lifecycle, containers, security, operators, gitops, multinode, or ha: needs podman or DESK_HA_PG_URL)
smoke suite: build
    ./scripts/smoke_{{suite}}.sh ./build/desk
