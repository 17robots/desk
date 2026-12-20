#!/usr/bin/env bash
# DCF packages (`desk pkg` with SHA-256 pinned desk.lock) and the GitOps sync controller
# (`desk gitops --once` against a local Git repository that uses the package).
# Usage: scripts/smoke_gitops.sh [path/to/desk]
# shellcheck source=smoke_lib.sh
. "$(dirname "$0")/smoke_lib.sh" "$@"

STATE_DB="$TMP_DIR/state.db"
down_local() { "$DESK" down --state "$STATE_DB" >/dev/null 2>&1; }
SMOKE_CLEANUP=down_local

echo "==> desk pkg add / list / install"
mkdir -p "$TMP_DIR/pkg_src" "$TMP_DIR/.desk/packages"
PKG_DIR="$TMP_DIR/.desk/packages"
cat > "$TMP_DIR/pkg_src/base.dcf" <<DCF
name = pkg-worker
namespace = pkgns
runtime = process
cmd = [/bin/sh, "-c", "echo from-pkg && sleep 60"]
replicas = 1
DCF
"$DESK" pkg add mypkg "$TMP_DIR/pkg_src" --lock "$TMP_DIR/desk.lock" --dir "$PKG_DIR"
"$DESK" pkg list --lock "$TMP_DIR/desk.lock" | grep 'mypkg.*rev=local' >/dev/null || fail "pkg list"
"$DESK" pkg install --lock "$TMP_DIR/desk.lock" --dir "$PKG_DIR" | grep 'verified sha256' >/dev/null || fail "pkg install not verified"
# A tampered source fails verification and leaves the verified install untouched.
cp "$TMP_DIR/pkg_src/base.dcf" "$TMP_DIR/base.dcf.orig"
echo '// tampered' >> "$TMP_DIR/pkg_src/base.dcf"
if "$DESK" pkg install --lock "$TMP_DIR/desk.lock" --dir "$PKG_DIR" >"$TMP_DIR/pkg_bad.out" 2>&1; then fail "tampered package installed"; fi
grep 'checksum mismatch' "$TMP_DIR/pkg_bad.out" >/dev/null || fail "tamper message: $(cat "$TMP_DIR/pkg_bad.out")"
if grep 'tampered' "$PKG_DIR/mypkg/base.dcf" >/dev/null; then fail "unverified file copied into place"; fi
cp "$TMP_DIR/base.dcf.orig" "$TMP_DIR/pkg_src/base.dcf"
# A lock entry without a digest is an error, not "verified".
sed 's/sha256 = "[0-9a-f]*"/sha256 = ""/' "$TMP_DIR/desk.lock" > "$TMP_DIR/nosum.lock"
if "$DESK" pkg install --lock "$TMP_DIR/nosum.lock" --dir "$PKG_DIR" >"$TMP_DIR/pkg_nosum.out" 2>&1; then fail "package without sha256 reported as verified"; fi
grep 'has no sha256' "$TMP_DIR/pkg_nosum.out" >/dev/null || fail "missing digest message: $(cat "$TMP_DIR/pkg_nosum.out")"
# Package names cannot escape the packages directory.
if "$DESK" pkg add ../escape "$TMP_DIR/pkg_src" --lock "$TMP_DIR/escape.lock" --dir "$PKG_DIR" >/dev/null 2>&1; then fail "package name with '..' accepted"; fi
[[ ! -e "$TMP_DIR/escape" ]] || fail "package escaped the packages directory"

echo "==> desk gitops --once against a live Git repo"
mkdir -p "$TMP_DIR/gitops_repo"
git -C "$TMP_DIR/gitops_repo" init -b main >/dev/null
cat > "$TMP_DIR/gitops_repo/cluster.dcf" <<DCF
name = gitops-demo
provider = local
workloads = [
  use "$PKG_DIR/mypkg/base.dcf"
]
DCF
git -C "$TMP_DIR/gitops_repo" add cluster.dcf
git -C "$TMP_DIR/gitops_repo" -c user.name="test" -c user.email="test@example.com" commit -m "init" >/dev/null
gitops_once() {
  HOME="$TMP_DIR" DESK_ALLOW_FILE_GITOPS=1 "$DESK" gitops --repo "file://$TMP_DIR/gitops_repo" --branch main --path cluster.dcf \
    --dir "$TMP_DIR/gitops_checkout" --once --state "$STATE_DB"
}
gitops_once | grep 'changed=true' >/dev/null || fail "first sync did not apply"
"$DESK" get instances --state "$STATE_DB" | grep 'pkgns/pkg-worker.*running' >/dev/null || fail "synced workload not running"
# A second sync is idempotent.
gitops_once | grep 'changed=false' >/dev/null || fail "second sync changed something"
"$DESK" down --state "$STATE_DB" | grep 'stopped 1 managed instance' >/dev/null || fail "down after gitops"

pass "GITOPS SMOKE TEST PASSED!"
