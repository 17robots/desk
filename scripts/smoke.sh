#!/usr/bin/env bash
# Runs the single-node smoke suites against a desk binary. The multi-node suite is separate
# (scripts/smoke_multinode.sh): it starts a control plane and two agents and takes longer.
#
# Usage: scripts/smoke.sh [path/to/desk] [SUITE...]
#   SUITE is one of the default set below; with none given, all of them run in this order.
#   lifecycle   validate, --help, secrets, apply / diff / rollback, desk dev, down  (smoke_lifecycle.sh)
#   containers  podman / crun runtimes, ports, networks, probes, config files      (smoke_containers.sh)
#   security    RBAC, secret references, node credentials, OIDC                     (smoke_security.sh)
#   operators   contexts, operators and CRDs, get / describe / exec, desk ui        (smoke_operators.sh)
#   gitops      DCF packages and the GitOps sync controller                         (smoke_gitops.sh)
set -euo pipefail
DESK="${1:-./build/desk}"
[[ $# -gt 0 ]] && shift
SUITES="${*:-lifecycle containers security operators gitops}"
dir="$(dirname "$0")"
for suite in $SUITES; do
  [[ -x "$dir/smoke_$suite.sh" ]] || { echo "unknown smoke suite '$suite'" >&2; exit 2; }
done
for suite in $SUITES; do
  echo "=== smoke: $suite ==="
  "$dir/smoke_$suite.sh" "$DESK"
done
echo "SMOKE TEST PASSED! ($SUITES)"
