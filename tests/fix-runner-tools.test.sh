#!/usr/bin/env bash
set -Eeuo pipefail

# Unit tests for fix-runner-tools.sh helpers. No Incus, Docker, or real runner.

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

check_not() {
  local description="$1"
  shift
  if "$@"; then
    fail "$description"
  else
    pass "$description"
  fi
}

WORK="$(mktemp -d)"
trap 'rm -rf -- "$WORK"' EXIT

echo "== protected paths =="

check "runner credentials are protected" is_protected_path "$WORK/opt/actions-runner/.credentials"
check "runner registration is protected" is_protected_path "$WORK/opt/actions-runner/.runner"
check "potato state is protected" is_protected_path /etc/runner-fleet-config/potato-runner.json
check_not "a tool cache path is not protected" is_protected_path "$WORK/tool/Java_x/1/x64"

echo
echo "== JDK validation =="

TOOL="$WORK/hostedtoolcache"
BROKEN="$TOOL/Java_Temurin-Hotspot_jdk/17.0.20-101"
OKVER="$TOOL/Java_Temurin-Hotspot_jdk/17.0.21-101"
mkdir -p "$BROKEN/x64/lib" "$OKVER/x64/bin"
touch "$BROKEN/x64.complete" "$OKVER/x64.complete"
# Marker without a working bin/java: the layout that setup-java cache-hits.
echo '#!/bin/sh' >"$OKVER/x64/bin/java"
echo 'echo openjdk version "17.0.21" >&2' >>"$OKVER/x64/bin/java"
chmod +x "$OKVER/x64/bin/java"

APPLY=0
check "a complete marker with no java is broken" version_is_broken "$BROKEN" java
check_not "a version whose bin/java -version works is kept" version_is_broken "$OKVER" java

APPLY=1
OUT="$(validate_tool_caches "$TOOL")"
check "broken JDK version directory is removed" test ! -d "$BROKEN"
check "broken JDK complete marker is removed with the tree" test ! -e "$BROKEN/x64.complete"
check "working JDK version is kept" test -x "$OKVER/x64/bin/java"
check "working JDK complete marker remains" test -f "$OKVER/x64.complete"
check "the report mentions the broken tree" grep -q 'broken java tree' <<<"$OUT"

echo
echo "== Node and Flutter trees =="

NODE="$TOOL/node/20.11.1"
mkdir -p "$NODE/x64/bin"
touch "$NODE/x64.complete"
echo '#!/bin/sh' >"$NODE/x64/bin/node"
echo 'exit 1' >>"$NODE/x64/bin/node"
chmod +x "$NODE/x64/bin/node"
check "a node tree whose binary fails is broken" version_is_broken "$NODE" node
APPLY=1
validate_tool_caches "$TOOL" >/dev/null
check "the broken node version is removed with its marker" test ! -e "$NODE/x64.complete"

echo
echo "== Android cache and platform-tools =="

HOME_FAKE="$WORK/runner-home"
export FIX_RUNNER_HOME="$HOME_FAKE"
export FIX_ANDROID_SDK="$HOME_FAKE/.android/sdk"
mkdir -p "$HOME_FAKE/.android/cache/pkg" "$HOME_FAKE/.android/sdk/platform-tools"
echo zip >"$HOME_FAKE/.android/broken.zip"
echo '#!/bin/sh' >"$HOME_FAKE/.android/sdk/platform-tools/adb"
echo 'exit 1' >>"$HOME_FAKE/.android/sdk/platform-tools/adb"
chmod +x "$HOME_FAKE/.android/sdk/platform-tools/adb"

APPLY=0
ANDROID_DRY="$(clear_android_bits)"
check "dry-run reports the Android download cache" grep -q 'would remove' <<<"$ANDROID_DRY"
check "dry-run does not delete the cache yet" test -d "$HOME_FAKE/.android/cache"

APPLY=1
clear_android_bits >/dev/null
check "the Android download cache is cleared" test ! -d "$HOME_FAKE/.android/cache"
check "a leftover zip is removed" test ! -e "$HOME_FAKE/.android/broken.zip"
check "broken platform-tools are removed" test ! -d "$HOME_FAKE/.android/sdk/platform-tools"

mkdir -p "$HOME_FAKE/.android/sdk/platform-tools"
echo '#!/bin/sh' >"$HOME_FAKE/.android/sdk/platform-tools/adb"
echo 'echo Android Debug Bridge version 1.0.41' >>"$HOME_FAKE/.android/sdk/platform-tools/adb"
chmod +x "$HOME_FAKE/.android/sdk/platform-tools/adb"
APPLY=1
clear_android_bits >/dev/null
check "working platform-tools are kept" test -x "$HOME_FAKE/.android/sdk/platform-tools/adb"

echo
echo "== Postgres is report-only =="

# The helper must not invoke systemctl/pg_ctl even when those names exist.
STUB="$WORK/bin"
mkdir -p "$STUB"
for cmd in systemctl pg_ctl apt-get pg_dropcluster; do
  printf '#!/bin/sh\necho FORBIDDEN %s "$@" >&2\nexit 99\n' "$cmd" >"$STUB/$cmd"
  chmod +x "$STUB/$cmd"
done
printf '#!/bin/sh\nprintf "Ver Cluster Port Status Owner Data directory Log file\\n"\n' >"$STUB/pg_lsclusters"
chmod +x "$STUB/pg_lsclusters"
printf '#!/bin/sh\nexit 1\n' >"$STUB/ss"
chmod +x "$STUB/ss"

PG_OUT="$(PATH="$STUB:$PATH" report_postgres 2>&1 || true)"
if grep -q FORBIDDEN <<<"$PG_OUT"; then
  fail "report_postgres does not call systemctl/pg_ctl/apt"
else
  pass "report_postgres does not call systemctl/pg_ctl/apt"
fi
check "report_postgres mentions report only" grep -q 'report only' <<<"$PG_OUT"

echo
echo "== command line =="

parse_args --apply --vm topaz-flutter-trotter-01
check " --apply is parsed" test "$APPLY" = 1
check " --vm is parsed" test "$TARGET_VM" = topaz-flutter-trotter-01
parse_args --dry-run --local
check " --dry-run clears apply" test "$APPLY" = 0
check " --local selects local mode" test "${MODE:-}" = local

if ( parse_args --not-a-flag ) >/dev/null 2>&1; then
  fail "an unknown option is rejected"
else
  pass "an unknown option is rejected"
fi

echo
echo "== guest fixer =="

FIXER="$WORK/runner-fix-tools"
write_guest_fixer "$FIXER"
check "the guest fixer is valid bash" bash -n "$FIXER"
check "the guest fixer defaults repairs off while a worker is active" \
  grep -q 'Runner.Worker' "$FIXER"

echo
printf 'passed: %s   failed: %s\n' "$PASSED" "$FAILED"
((FAILED == 0))
