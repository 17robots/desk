#!/usr/bin/env bash
# Kept only because .github/workflows/release.yml still runs it after scripts/smoke.sh, which
# now covers what it checked (the operators and gitops suites). Remove it once release.yml no
# longer calls it.
echo "smoke_phase3.sh: covered by scripts/smoke.sh (operators, gitops); nothing to do"
