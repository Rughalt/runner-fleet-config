#!/usr/bin/env bash
set -Eeuo pipefail

# Unit tests for the runner disk cleanup helpers.
#
# These tests never touch Incus, Docker or a real runner: they build a
# synthetic workspace tree and assert that the cleanup helpers behave the way
# cleanup-runner-disks.sh and the in-guest daily timer rely on.
#
#   ./tests/cleanup-helpers.test.sh

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=/dev/null
source "$SCRIPT_DIR/cleanup-runner-disks.sh"

PASSED=0
FAILED=0

pass() { printf '  ok   %s\n' "$1"; PASSED=$(( PASSED + 1 )); }
fail() { printf '  FAIL %s\n' "$1"; FAILED=$(( FAILED + 1 )); }

check() {
  local description="$1"
  shift
  if "$@"; then
    pass "$description"
  else
    fail "$description"
  fi
}

check_not() {
  local description="$1"
  shift
  if "$@"; then
    fail "$description"
  else
    pass "$description"
  fi
}

check_eq() {
  local description="$1" expected="$2" actual="$3"
  if [[ "$expected" == "$actual" ]]; then
    pass "$description"
  else
    fail "$description (expected '$expected', got '$actual')"
  fi
}

WORK="$(mktemp -d)"
trap 'rm -rf -- "$WORK"' EXIT

# Build a workspace tree and backdate the given paths.
age_days() {
  local days="$1"
  shift
  local path
  for path in "$@"; do
    touch -d "${days} days ago" "$path"
  done
}

echo "== workspace staleness =="

STALE_ROOT="$WORK/stale/_work"
mkdir -p "$STALE_ROOT/old-repo/old-repo"
touch "$STALE_ROOT/old-repo/old-repo/file.txt"
age_days 5 "$STALE_ROOT/old-repo/old-repo/file.txt" "$STALE_ROOT/old-repo/old-repo" "$STALE_ROOT/old-repo"

FRESH_ROOT="$WORK/fresh/_work"
mkdir -p "$FRESH_ROOT/new-repo/new-repo"
touch "$FRESH_ROOT/new-repo/new-repo/file.txt"

check "an untouched workspace is stale" \
  workspace_is_stale "$STALE_ROOT/old-repo" 1
check_not "a workspace touched today is not stale" \
  workspace_is_stale "$FRESH_ROOT/new-repo" 1

# The regression that made old checkouts linger: the outer directory was
# refreshed by a recent job, but the checkout underneath is months old.
LINGERING_ROOT="$WORK/lingering/_work"
mkdir -p "$LINGERING_ROOT/busy-repo/busy-repo"
touch "$LINGERING_ROOT/busy-repo/busy-repo/file.txt"
age_days 30 "$LINGERING_ROOT/busy-repo/busy-repo/file.txt" "$LINGERING_ROOT/busy-repo/busy-repo"
touch "$LINGERING_ROOT/busy-repo"
check "a lingering checkout under a fresh parent is stale" \
  workspace_is_stale "$LINGERING_ROOT/busy-repo" 1

echo
echo "== workspace cleanup =="

CLEAN_ROOT="$WORK/clean/_work"
mkdir -p "$CLEAN_ROOT/old-repo/old-repo" "$CLEAN_ROOT/new-repo/new-repo" "$CLEAN_ROOT/_actions/owner/repo/v1"
touch "$CLEAN_ROOT/old-repo/old-repo/file.txt" "$CLEAN_ROOT/new-repo/new-repo/file.txt"
age_days 5 "$CLEAN_ROOT/old-repo/old-repo/file.txt" "$CLEAN_ROOT/old-repo/old-repo" "$CLEAN_ROOT/old-repo"

clean_workspaces "$CLEAN_ROOT" 1 0

check "a stale workspace is removed" test ! -d "$CLEAN_ROOT/old-repo"
check "a fresh workspace survives" test -d "$CLEAN_ROOT/new-repo"
check "_actions is left to the cache pruner" test -d "$CLEAN_ROOT/_actions"

echo
echo "== temporary job directories =="

TEMP_ROOT="$WORK/temp/_work/_temp"
mkdir -p "$TEMP_ROOT/old-with-old-file" "$TEMP_ROOT/old-with-recent-file" "$TEMP_ROOT/fresh-empty"
touch "$TEMP_ROOT/old-with-old-file/file.txt" "$TEMP_ROOT/old-with-recent-file/recent.txt"
age_days 3 "$TEMP_ROOT/old-with-old-file/file.txt" "$TEMP_ROOT/old-with-old-file" "$TEMP_ROOT/old-with-recent-file"

# The old implementation aborted the whole cleanup here.
set +e
( set -Eeuo pipefail; find "$TEMP_ROOT" -mindepth 1 -mtime +1 -delete ) >/dev/null 2>&1
OLD_STATUS=$?
set -e
check_eq "the old find -delete aborts on a non-empty directory" "1" "$OLD_STATUS"

clean_temp "$TEMP_ROOT" 1 0
check "the cleanup continues past a non-empty old directory" true
check "an old directory with an old file is removed" test ! -d "$TEMP_ROOT/old-with-old-file"
check "a recent file is never deleted" test -f "$TEMP_ROOT/old-with-recent-file/recent.txt"
check "a fresh empty directory is preserved" test -d "$TEMP_ROOT/fresh-empty"

echo
echo "== downloaded action and tool versions =="

CACHE_ROOT="$WORK/cache/_work"
mkdir -p "$CACHE_ROOT/_tool/runner-1/v1" "$CACHE_ROOT/_tool/runner-1/v2" "$CACHE_ROOT/_actions/owner/repo/v1"
touch "$CACHE_ROOT/_tool/runner-1/v1/tool" "$CACHE_ROOT/_tool/runner-1/v2/tool" "$CACHE_ROOT/_actions/owner/repo/v1/action"
age_days 60 "$CACHE_ROOT/_tool/runner-1/v1/tool" "$CACHE_ROOT/_tool/runner-1/v1"
touch "$CACHE_ROOT/_tool/runner-1/v2/tool" "$CACHE_ROOT/_actions/owner/repo/v1/action"

clean_cache_versions "$CACHE_ROOT/_tool" 30 0

check "an unused tool version is pruned" test ! -d "$CACHE_ROOT/_tool/runner-1/v1"
check "the newest tool version is kept" test -d "$CACHE_ROOT/_tool/runner-1/v2"

echo
echo "== nested tool trees are not gutted =="

# Reproduction from issue #2: a JDK-like layout whose archive mtimes are old,
# plus a slightly newer nested subdirectory. The old pruner treated bin/lib
# as versions and deleted them while leaving x64.complete in place.
JDK_ROOT="$WORK/jdk/_tool"
JDK_VER="$JDK_ROOT/Java_Temurin-Hotspot_jdk/17.0.20-101"
mkdir -p "$JDK_VER/x64"/{bin,lib/server,lib/security,conf,include}
for d in bin lib/server lib/security conf include; do
  echo x >"$JDK_VER/x64/$d/f"
done
touch "$JDK_VER/x64.complete"
find "$JDK_ROOT" -exec touch -d '2026-07-01' {} +
touch -d '2026-07-02' "$JDK_VER/x64/lib/server"

clean_cache_versions "$JDK_ROOT" 30 0

check "the JDK version directory is kept" test -d "$JDK_VER/x64"
check "JDK bin/ survives pruning" test -f "$JDK_VER/x64/bin/f"
check "JDK conf/ survives pruning" test -f "$JDK_VER/x64/conf/f"
check "JDK include/ survives pruning" test -f "$JDK_VER/x64/include/f"
check "JDK lib/security survives pruning" test -f "$JDK_VER/x64/lib/security/f"
check "the .complete marker stays with its tree" test -f "$JDK_VER/x64.complete"

ACT_ROOT="$WORK/actions/_actions"
ACT_REF="$ACT_ROOT/actions/checkout/v4"
mkdir -p "$ACT_REF/dist/nested"
echo y >"$ACT_REF/dist/nested/index.js"
echo y >"$ACT_REF/action.yml"
find "$ACT_ROOT" -exec touch -d '2026-07-01' {} +
touch -d '2026-07-02' "$ACT_REF/dist/nested"

clean_cache_versions "$ACT_ROOT" 30 0

check "the action ref directory is kept" test -d "$ACT_REF"
check "action dist/ survives pruning" test -f "$ACT_REF/dist/nested/index.js"
check "action.yml survives pruning" test -f "$ACT_REF/action.yml"

TWO_ROOT="$WORK/two/_tool"
mkdir -p "$TWO_ROOT/node/18.20.0/x64/bin" "$TWO_ROOT/node/20.11.1/x64/bin"
echo old >"$TWO_ROOT/node/18.20.0/x64/bin/node"
echo new >"$TWO_ROOT/node/20.11.1/x64/bin/node"
touch "$TWO_ROOT/node/18.20.0/x64.complete" "$TWO_ROOT/node/20.11.1/x64.complete"
age_days 60 "$TWO_ROOT/node/18.20.0" "$TWO_ROOT/node/18.20.0/x64.complete" \
  "$TWO_ROOT/node/18.20.0/x64/bin/node"
touch "$TWO_ROOT/node/20.11.1/x64.complete"

clean_cache_versions "$TWO_ROOT" 30 0

check "the stale node version directory is pruned" test ! -d "$TWO_ROOT/node/18.20.0"
check "the stale node complete marker is pruned with its tree" \
  test ! -e "$TWO_ROOT/node/18.20.0/x64.complete"
check "the newest node version is kept" test -f "$TWO_ROOT/node/20.11.1/x64/bin/node"
check "the newest node complete marker remains" test -f "$TWO_ROOT/node/20.11.1/x64.complete"

echo
echo "== .completed markers and recency =="

COMPLETED_DIR="$WORK/completed/_actions/actions/checkout/v3"
mkdir -p "$COMPLETED_DIR"
echo x >"$COMPLETED_DIR/action.yml"
touch "${COMPLETED_DIR}.complete" "${COMPLETED_DIR}.completed"
remove_cache_version "$COMPLETED_DIR"
check "remove_cache_version deletes the version directory" test ! -d "$COMPLETED_DIR"
check "remove_cache_version deletes a sibling .complete marker" test ! -e "${COMPLETED_DIR}.complete"
check "remove_cache_version deletes a sibling .completed marker" test ! -e "${COMPLETED_DIR}.completed"
check "cache_version_recency does not use .last-used" \
  bash -c '! grep -q last-used "$1"' _ "$SCRIPT_DIR/cleanup-runner-disks.sh"

echo
echo "== runner diagnostic logs =="

DIAG_ROOT="$WORK/diag"
mkdir -p "$DIAG_ROOT"
touch "$DIAG_ROOT/worker-old.log" "$DIAG_ROOT/worker-new.log"
age_days 9 "$DIAG_ROOT/worker-old.log"

clean_diag_logs "$DIAG_ROOT" 7 0

check "an old diagnostic log is removed" test ! -f "$DIAG_ROOT/worker-old.log"
check "a recent diagnostic log survives" test -f "$DIAG_ROOT/worker-new.log"

echo
echo "== sized act/Forgejo cache =="

ACT_CACHE="$WORK/act-cache"
mkdir -p "$ACT_CACHE"
printf 'old' >"$ACT_CACHE/old.bin"
printf 'new' >"$ACT_CACHE/new.bin"
age_days 10 "$ACT_CACHE/old.bin"
clean_sized_cache "$ACT_CACHE" 7 0
check "age-only act cache drops old top-level entries" test ! -f "$ACT_CACHE/old.bin"
check "age-only act cache keeps recent top-level entries" test -f "$ACT_CACHE/new.bin"

SIZE_CACHE="$WORK/act-size"
mkdir -p "$SIZE_CACHE"
head -c 400 /dev/zero >"$SIZE_CACHE/a.bin"
head -c 400 /dev/zero >"$SIZE_CACHE/b.bin"
head -c 400 /dev/zero >"$SIZE_CACHE/c.bin"
age_days 2 "$SIZE_CACHE/a.bin"
touch "$SIZE_CACHE/b.bin" "$SIZE_CACHE/c.bin"
clean_sized_cache "$SIZE_CACHE" 30 500
check "size cap removes oldest top-level entries first" test ! -f "$SIZE_CACHE/a.bin"
check "size cap stops once under the limit" \
  bash -c 'used=$(find "$1" -type f -printf "%s\n" | awk "{s+=\$1} END {printf \"%d\", s+0}"); test "$used" -le 500' _ "$SIZE_CACHE"

CLONE="$WORK/act-clone"
mkdir -p "$CLONE/keepme/.git" "$CLONE/keepme/src"
printf 'old' >"$CLONE/keepme/src/old.c"
printf 'new' >"$CLONE/keepme/src/new.c"
age_days 10 "$CLONE/keepme/src/old.c"
clean_sized_cache "$CLONE" 7 0
check "a git clone with a recent file is kept whole" test -f "$CLONE/keepme/src/old.c"
check "files inside a kept clone are not deleted individually" test -d "$CLONE/keepme/.git"

STALE_CLONE="$WORK/act-stale-clone"
mkdir -p "$STALE_CLONE/gone/.git" "$STALE_CLONE/gone/src"
printf 'old' >"$STALE_CLONE/gone/src/old.c"
age_days 10 "$STALE_CLONE/gone" "$STALE_CLONE/gone/.git" "$STALE_CLONE/gone/src" "$STALE_CLONE/gone/src/old.c"
clean_sized_cache "$STALE_CLONE" 7 0
check "an entirely stale top-level clone is evicted as a whole" test ! -d "$STALE_CLONE/gone"

DB_CACHE="$WORK/act-db"
mkdir -p "$DB_CACHE"
printf 'db' >"$DB_CACHE/cache.db"
age_days 10 "$DB_CACHE/cache.db"
clean_sized_cache "$DB_CACHE" 7 0
check "top-level *.db files are never deleted" test -f "$DB_CACHE/cache.db"

DIR_SIZE="$WORK/act-dir-size"
mkdir -p "$DIR_SIZE/olddir" "$DIR_SIZE/newdir"
head -c 400 /dev/zero >"$DIR_SIZE/olddir/a.bin"
head -c 400 /dev/zero >"$DIR_SIZE/newdir/b.bin"
age_days 2 "$DIR_SIZE/olddir" "$DIR_SIZE/olddir/a.bin"
touch "$DIR_SIZE/newdir/b.bin"
clean_sized_cache "$DIR_SIZE" 30 500
check "size cap evicts a whole old directory, not files inside a kept one" \
  bash -c 'test ! -d "$1/olddir" && test -f "$1/newdir/b.bin"' _ "$DIR_SIZE"

ACTCACHE="$WORK/home/runner/.cache/actcache"
mkdir -p "$ACTCACHE/cache/aa/oldblob" "$ACTCACHE/cache/bb/newblob"
printf 'old' >"$ACTCACHE/cache/aa/oldblob/data"
printf 'new' >"$ACTCACHE/cache/bb/newblob/data"
printf 'db' >"$ACTCACHE/cache.db"
age_days 10 "$ACTCACHE/cache/aa/oldblob" "$ACTCACHE/cache/aa/oldblob/data" "$ACTCACHE/cache.db"
clean_sized_cache "$ACTCACHE" 7 0
check "actcache evicts a stale cache/*/* blob" test ! -d "$ACTCACHE/cache/aa/oldblob"
check "actcache keeps a recent cache/*/* blob" test -d "$ACTCACHE/cache/bb/newblob"
check "actcache does not delete the whole cache/ folder" test -d "$ACTCACHE/cache"
check "actcache never deletes cache.db" test -f "$ACTCACHE/cache.db"

echo
echo "== generated guest scripts =="

CLEANER="$WORK/runner-disk-cleanup"
ANALYZER="$WORK/runner-disk-analyze"
write_guest_cleaner "$CLEANER"
write_guest_analyzer "$ANALYZER"

check "the guest cleaner is valid bash" bash -n "$CLEANER"
check "the guest analyzer is valid bash" bash -n "$ANALYZER"
# shellcheck disable=SC2016
check "the guest cleaner takes the work and diagnostics directories" \
  grep -q 'work_dir="\$3"' "$CLEANER"
check "the guest cleaner never deletes a directory through find -delete" \
  bash -c "! grep -E 'find .*-delete' '$CLEANER' | grep -qv -- '-type'"
check "the guest cleaner prunes /opt/hostedtoolcache" \
  grep -q '/opt/hostedtoolcache' "$CLEANER"
check "cache pruning uses a fixed package depth" \
  grep -q 'pkg_depth' "$CLEANER"
DAILY="$WORK/runner-daily-cleanup"
write_daily_cleanup_script "$DAILY"
check "the daily cleanup script is valid bash" bash -n "$DAILY"
check "the daily cleanup prunes hostedtoolcache" grep -q '/opt/hostedtoolcache' "$DAILY"
check "the daily cleanup does not walk every nested directory as a version" \
  bash -c "! grep -q 'find \"\$base\" -depth -mindepth 1 -type d' '$DAILY'"
check "the daily cleanup uses a fixed package depth" grep -q 'pkg_depth=2' "$DAILY"
check "the daily cleanup does not use .last-used" \
  bash -c '! grep -q last-used "$1"' _ "$DAILY"
check "the daily cleanup fstrims so the host pool can reclaim blocks" \
  grep -q 'fstrim -av' "$DAILY"
check "the daily cleanup syncs before fstrim" \
  awk '/sync -f \//{s=NR} /fstrim -av/{f=NR} END{exit !(s && f && s<f)}' "$DAILY"
check "the guest cleaner syncs before fstrim" \
  awk '/sync -f \//{s=NR} /fstrim -av/{f=NR} END{exit !(s && f && s<f)}' "$CLEANER"
check "the daily cleanup notes that image until= is creation time" \
  grep -q 'creation time' "$DAILY"
check "the daily cleanup has a 70% image threshold prune" \
  grep -q 'DISK_THRESHOLD_PERCENT' "$DAILY"
check "the daily cleanup caps the Forgejo/act cache" \
  grep -q '.cache/act' "$DAILY"
check "the daily cleanup caps the Forgejo cache server directory" \
  grep -q '.cache/actcache' "$DAILY"
check "the daily cleanup never volume-prunes without the opt-in" \
  grep -q 'DAILY_CLEANUP_VOLUMES' "$DAILY"
check "the guest cleaner caps the Forgejo/act cache" \
  grep -q 'clean_sized_cache "${RUNNER_HOME}/.cache/act' "$CLEANER"
check "sized cache eviction never deletes *.db" \
  grep -q '*.db' "$SCRIPT_DIR/cleanup-runner-disks.sh"
check "the golden-image bootstrap installs the generated daily cleanup" \
  grep -q 'write_daily_cleanup_script' "$SCRIPT_DIR/provision-seele-runners.sh"
check "the golden-image bootstrap does not embed its own cleanup helpers" \
  bash -c '! grep -q cache_version_recency "$1"' _ "$SCRIPT_DIR/provision-seele-runners.sh"
check "commandlinetools zip is sha256-verified before unzip" \
  grep -q '2d2d50857e4eb553af5a6dc3ad507a17adf43d115264b1afc116f95c92e5e258' \
    "$SCRIPT_DIR/provision-seele-runners.sh"
check "golden-image packages omit postgresql" \
  bash -c "! grep -A3 '^packages=(' '$SCRIPT_DIR/provision-seele-runners.sh' | grep -q postgresql"

echo
echo "== analyzer output =="

ANALYZE_WORK="$WORK/analyze/_work"
mkdir -p "$ANALYZE_WORK/my-repo/my-repo"
touch "$ANALYZE_WORK/my-repo/my-repo/file.txt"
age_days 9 "$ANALYZE_WORK/my-repo/my-repo/file.txt" "$ANALYZE_WORK/my-repo/my-repo"

STREAM="$(bash "$ANALYZER" "$ANALYZE_WORK" "" 1 2>/dev/null || true)"
check "the analyzer reports the root filesystem" grep -q '^ROOT|' <<<"$STREAM"
check "the analyzer reports the workspace root" grep -q '^WSROOT|' <<<"$STREAM"
check "the analyzer flags the stale workspace" grep -q '^WS|.*|stale=yes|' <<<"$STREAM"
check "the analyzer reports top-level consumers" grep -q '^TOP|' <<<"$STREAM"

echo
echo "== reclaim estimate =="

ESTIMATE_STREAM='ROOT|total=20000000000|used=18000000000|free=2000000000|pct=90
TOP|path=/var|bytes=8000000000
WSROOT|path=/opt/actions-runner/_work
WS|name=my-repo|bytes=1000000000|stale=yes|newest=2026-10-19
WSSUB|name=_actions|bytes=2000000000
DOCKER|type=Images|total=4200000000|reclaimable=3100000000|total_bytes=4200000000|reclaim_bytes=3100000000|old_bytes=1000000000
DOCKER|type=Local Volumes|total=11410000000|reclaimable=11410000000|total_bytes=11410000000|reclaim_bytes=11410000000|old_bytes=0
DOCKER|type=Build Cache|total=1400000000|reclaimable=1400000000|total_bytes=1400000000|reclaim_bytes=1400000000|old_bytes=0
CACHE|kind=apt|bytes=120000000|old_bytes=120000000
CACHE|kind=journal|bytes=800000000|old_bytes=800000000
CACHE|kind=diag|bytes=15000000|old_bytes=10000000
VOLUME|count=3|bytes=11410000000'

REPORT="$(print_analysis "test-target" "github-runner-v1" "$ESTIMATE_STREAM")"

# normal  = stale workspace 1000000000 + old images 1000000000
#         + build cache 1400000000 + apt 120000000 + journal 800000000
#         = 4320000000
# aggressive = all workspace 1000000000 + images 3100000000 + _actions 2000000000
#             + build cache 1400000000 + apt 120000000 + journal 800000000
#             + diag 15000000 = 8435000000
# volumes are excluded from both: they need --include-volumes
NORMAL_EXPECTED="$(numfmt --to=iec-i --suffix=B 4320000000)"
AGGRESSIVE_EXPECTED="$(numfmt --to=iec-i --suffix=B 8435000000)"
VOLUMES_EXPECTED="$(numfmt --to=iec-i --suffix=B $((8435000000 + 11410000000)))"

check "the normal estimate counts stale data only" grep -qF "normal cleanup           ~$NORMAL_EXPECTED" <<<"$REPORT"
check "the aggressive estimate counts every reclaimable byte" grep -qF "aggressive cleanup       ~$AGGRESSIVE_EXPECTED" <<<"$REPORT"
check "unused volumes are only counted with --include-volumes" grep -qF "with --include-volumes   ~$VOLUMES_EXPECTED" <<<"$REPORT"
check "the report marks a stale checkout" grep -q 'lingering checkout' <<<"$REPORT"
check "the report mentions the action cache" grep -q '_actions' <<<"$REPORT"

echo
echo "== deleted files held open =="

# A file that is unlinked while a process still holds it open keeps its blocks
# on the filesystem. Cleanup cannot reclaim it; only closing the fd can.
DELETED_FILE="$WORK/held-open.log"
head -c 4096 /dev/urandom >"$DELETED_FILE"
exec 9<"$DELETED_FILE"
# unlink, not rm: the file must really disappear from the directory while the
# descriptor stays open.
unlink "$DELETED_FILE"

DELETED_LINE="$(bash -c '
  source "'"$SCRIPT_DIR"'/cleanup-runner-disks.sh"
  analyzer="$(mktemp)"
  write_guest_analyzer "$analyzer"
  bash "$analyzer" "" "" 1 2>/dev/null | grep "^DELETED|"
  rm -f "$analyzer"
')"

DELETED_BYTES="$(sed -n 's/.*bytes=\([0-9]*\).*/\1/p' <<<"$DELETED_LINE")"
check "the analyzer reports deleted files held open" test -n "$DELETED_BYTES"
check "the analyzer counts the held-open bytes" test "$DELETED_BYTES" -ge 4096
exec 9<&-

echo
echo "== command line =="

parse_args --analyze --force --aggressive --vm selee-trotter-01
# shellcheck disable=SC2153
check_eq "--analyze is parsed" "1" "$ANALYZE"
check_eq "--force is parsed" "1" "$FORCE"
check_eq "--aggressive is parsed" "1" "$AGGRESSIVE"
check_eq "--vm is parsed" "selee-trotter-01" "$TARGET_VM"
check_eq "--vm selects the single VM mode" "vm" "$MODE"

parse_args --local
check_eq "--local selects the local mode" "local" "$MODE"
check_eq "a fresh parse clears the previous flags" "0" "$ANALYZE"

parse_args --incus --no-emergency
check_eq "--no-emergency is parsed" "1" "$NO_EMERGENCY"
check_eq "--no-emergency can be combined with --incus" "incus" "$MODE"
parse_args --local
check_eq "a fresh parse clears --no-emergency" "0" "$NO_EMERGENCY"

if ( parse_args --not-a-flag ) >/dev/null 2>&1; then
  fail "an unknown option is rejected"
else
  pass "an unknown option is rejected"
fi

echo
echo "== guest cleaner, end to end =="

STUB_DIR="$WORK/stubs"
mkdir -p "$STUB_DIR"
for stub in docker apt-get journalctl fstrim runuser go; do
  printf '#!/usr/bin/env bash\nexit 0\n' >"$STUB_DIR/$stub"
  chmod +x "$STUB_DIR/$stub"
done

GUEST_WORK="$WORK/guest/_work"
mkdir -p "$GUEST_WORK/old-repo/old-repo" "$GUEST_WORK/new-repo/new-repo" "$GUEST_WORK/_temp/old" "$GUEST_WORK/_diag"
touch "$GUEST_WORK/old-repo/old-repo/file" "$GUEST_WORK/new-repo/new-repo/file"
touch "$GUEST_WORK/_temp/old/recent" "$GUEST_WORK/_diag/worker.log"
age_days 5 "$GUEST_WORK/old-repo/old-repo/file" "$GUEST_WORK/old-repo/old-repo" "$GUEST_WORK/old-repo" "$GUEST_WORK/_temp/old"
age_days 9 "$GUEST_WORK/_diag/worker.log"

if PATH="$STUB_DIR:$PATH" bash "$CLEANER" 0 0 "$GUEST_WORK" "$GUEST_WORK/_diag" 1 >/dev/null 2>&1; then
  pass "the guest cleaner completes without aborting"
else
  fail "the guest cleaner completes without aborting"
fi
check "the guest cleaner removes a stale workspace" test ! -d "$GUEST_WORK/old-repo"
check "the guest cleaner keeps a fresh workspace" test -d "$GUEST_WORK/new-repo"
check "the guest cleaner keeps a recent file in an old temp directory" \
  test -f "$GUEST_WORK/_temp/old/recent"
check "the guest cleaner removes an old diagnostic log" test ! -f "$GUEST_WORK/_diag/worker.log"

echo
printf 'passed: %s   failed: %s\n' "$PASSED" "$FAILED"
((FAILED == 0))
