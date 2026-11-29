#!/usr/bin/env bash
set -Eeuo pipefail

# Unit tests for fix-runner-tools.sh helpers. These never touch Incus, Docker
# or a real runner: they build a synthetic tool-cache tree.
#
#   ./tests/fix-runner-tools.test.sh

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=/dev/null
source "$SCRIPT_DIR/fix-runner-tools.sh"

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

write_stub() {
  local path="$1" exit_code="${2:-0}"
  mkdir -p "$(dirname -- "$path")"
  printf '#!/bin/sh\nexit %s\n' "$exit_code" >"$path"
  chmod +x "$path"
}

echo "== command line =="

parse_args --vm selee-trotter-01
check_eq "--vm is parsed" "selee-trotter-01" "$TARGET_VM"
check_eq "--vm selects the single VM mode" "vm" "$MODE"
check_eq "dry-run is the default" "0" "$APPLY"

parse_args --apply --local
check_eq "--apply is parsed" "1" "$APPLY"
check_eq "--local selects the local mode" "local" "$MODE"

parse_args --dry-run --incus
check_eq "--dry-run clears apply" "0" "$APPLY"
check_eq "--incus selects incus mode" "incus" "$MODE"

if ( parse_args --not-a-flag ) >/dev/null 2>&1; then
  fail "an unknown option is rejected"
else
  pass "an unknown option is rejected"
fi

echo
echo "== broken JDK trees =="

CACHE="$WORK/tool"
JDK_ARCH="$CACHE/Java_Temurin-Hotspot_jdk/17.0.20-101/x64"
mkdir -p "$JDK_ARCH/lib"
write_stub "$JDK_ARCH/bin/java" 1
touch "$JDK_ARCH.complete"

reset_pending_deletes
scan_one_tool_cache "$CACHE" >/dev/null
check "a failing bin/java is queued" \
  test -n "${QUEUED_DELETES[$JDK_ARCH]:-}"
check "the matching .complete marker is queued" \
  test -n "${QUEUED_DELETES[$JDK_ARCH.complete]:-}"

# Dry-run must not delete.
flush_deletes 0 >/dev/null
check "dry-run leaves the broken JDK tree" test -x "$JDK_ARCH/bin/java"
check "dry-run leaves the .complete marker" test -f "$JDK_ARCH.complete"

flush_deletes 1 >/dev/null
check "apply removes the broken JDK tree" test ! -d "$JDK_ARCH"
check "apply removes the .complete marker" test ! -e "$JDK_ARCH.complete"

echo
echo "== healthy JDK trees are kept =="

CACHE2="$WORK/tool-ok"
OK_ARCH="$CACHE2/Java_Temurin-Hotspot_jdk/17.0.20-101/x64"
mkdir -p "$OK_ARCH/lib"
write_stub "$OK_ARCH/bin/java" 0
touch "$OK_ARCH.complete"

reset_pending_deletes
scan_one_tool_cache "$CACHE2" >/dev/null
check "a working bin/java is not queued" test -z "${QUEUED_DELETES[$OK_ARCH]:-}"
check "a working JDK .complete marker is not queued" \
  test -z "${QUEUED_DELETES[$OK_ARCH.complete]:-}"

echo
echo "== missing java with leftover .complete =="

CACHE3="$WORK/tool-gutted"
GUTTED_ARCH="$CACHE3/Java_Temurin-Hotspot_jdk/17.0.20-101/x64"
mkdir -p "$GUTTED_ARCH"
touch "$GUTTED_ARCH.complete"

reset_pending_deletes
scan_one_tool_cache "$CACHE3" >/dev/null
check "a gutted JDK with only .complete is queued" \
  test -n "${QUEUED_DELETES[$GUTTED_ARCH]:-}"
check "the orphan .complete marker is queued" \
  test -n "${QUEUED_DELETES[$GUTTED_ARCH.complete]:-}"

echo
echo "== node / go / flutter binaries =="

CACHE4="$WORK/tool-langs"
write_stub "$CACHE4/node/22.11.0/x64/bin/node" 1
touch "$CACHE4/node/22.11.0/x64.complete"
write_stub "$CACHE4/go/1.23.4/x64/bin/go" 0
touch "$CACHE4/go/1.23.4/x64.complete"
write_stub "$CACHE4/flutter/3.44.1-stable/x64/bin/flutter" 1
touch "$CACHE4/flutter/3.44.1-stable/x64.complete"

reset_pending_deletes
scan_one_tool_cache "$CACHE4" >/dev/null
check "a failing node is queued" \
  test -n "${QUEUED_DELETES[$CACHE4/node/22.11.0/x64]:-}"
check "a working go is kept" \
  test -z "${QUEUED_DELETES[$CACHE4/go/1.23.4/x64]:-}"
check "a failing flutter is queued" \
  test -n "${QUEUED_DELETES[$CACHE4/flutter/3.44.1-stable/x64]:-}"

echo
echo "== Android cache and platform-tools =="

HOME_FAKE="$WORK/home"
mkdir -p "$HOME_FAKE/.android/cache/zips" "$HOME_FAKE/.android/sdk/platform-tools"
echo zip >"$HOME_FAKE/.android/cache/zips/platform-tools.zip"
# No adb binary: broken platform-tools.
reset_pending_deletes
scan_android "$HOME_FAKE" >/dev/null
check "the Android download cache is queued" \
  test -n "${QUEUED_DELETES[$HOME_FAKE/.android/cache]:-}"
check "broken platform-tools are queued" \
  test -n "${QUEUED_DELETES[$HOME_FAKE/.android/sdk/platform-tools]:-}"

write_stub "$HOME_FAKE/.android/sdk/platform-tools/adb" 0
reset_pending_deletes
scan_android "$HOME_FAKE" >/dev/null
check "working platform-tools are kept" \
  test -z "${QUEUED_DELETES[$HOME_FAKE/.android/sdk/platform-tools]:-}"

echo
echo "== credentials are never queued =="

reset_pending_deletes
queue_delete /opt/actions-runner/.runner "should never happen" >/dev/null
queue_delete /opt/actions-runner/.credentials "should never happen" >/dev/null
queue_delete /opt/actions-runner/.env "should never happen" >/dev/null
check "runner .runner is not queued" test -z "${QUEUED_DELETES[/opt/actions-runner/.runner]:-}"
check "runner .credentials is not queued" \
  test -z "${QUEUED_DELETES[/opt/actions-runner/.credentials]:-}"
check "runner .env is not queued" test -z "${QUEUED_DELETES[/opt/actions-runner/.env]:-}"

echo
echo "== generated guest fixer and daily cleanup =="

FIXER="$WORK/runner-fix-tools"
DAILY="$WORK/runner-daily-cleanup"
write_guest_fixer "$FIXER"
write_daily_cleanup_script "$DAILY"

check "the guest fixer is valid bash" bash -n "$FIXER"
check "the daily cleanup is valid bash" bash -n "$DAILY"
# shellcheck disable=SC2016
check "the daily cleanup prunes at a fixed version depth" \
  grep -q 'mindepth "$pkg_depth"' "$DAILY"
check "the daily cleanup no longer walks every nested cache directory" \
  bash -c "! grep -E 'find \"\\\$base\" -depth' '$DAILY'"
check "the daily cleanup also prunes /opt/hostedtoolcache" \
  grep -q '/opt/hostedtoolcache' "$DAILY"

echo
echo "== provisioned daily cleanup stays in sync =="

# shellcheck disable=SC2016
check "provision-seele-runners.sh prunes at a fixed version depth" \
  grep -q 'mindepth "$pkg_depth"' "$SCRIPT_DIR/provision-seele-runners.sh"
check "provision-seele-runners.sh no longer walks every nested cache directory" \
  bash -c "! grep -E 'find \"\\\$base\" -depth' '$SCRIPT_DIR/provision-seele-runners.sh'"
check "provision-seele-runners.sh does not install host postgres" \
  bash -c "! grep -Eiq 'install.*postgres|postgresql-' '$SCRIPT_DIR/provision-seele-runners.sh'"
check "provision-potato-runner.sh does not install host postgres" \
  bash -c "! grep -Eiq 'install.*postgres|postgresql-' '$SCRIPT_DIR/provision-potato-runner.sh'"

echo
printf 'passed: %s   failed: %s\n' "$PASSED" "$FAILED"
((FAILED == 0))
