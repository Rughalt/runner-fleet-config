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
echo "== subosito Flutter cache layout =="

# subosito/flutter-action caches as flutter/<channel>-<version>-<arch>/bin/flutter
# (bin/flutter is directly under the version dir, not under <arch>/).
SUBOSITO="$TOOL/flutter/stable-3.44.1-x64"
mkdir -p "$SUBOSITO/bin"
echo '#!/bin/sh' >"$SUBOSITO/bin/flutter"
echo 'echo Flutter 3.44.1' >>"$SUBOSITO/bin/flutter"
chmod +x "$SUBOSITO/bin/flutter"
check_not "a healthy subosito flutter cache is kept" version_is_broken "$SUBOSITO" flutter

BROKEN_FLUTTER="$TOOL/flutter/stable-3.24.0-x64"
mkdir -p "$BROKEN_FLUTTER/bin"
echo '#!/bin/sh' >"$BROKEN_FLUTTER/bin/flutter"
echo 'exit 1' >>"$BROKEN_FLUTTER/bin/flutter"
chmod +x "$BROKEN_FLUTTER/bin/flutter"
check "a subosito flutter whose binary fails is broken" version_is_broken "$BROKEN_FLUTTER" flutter
APPLY=1
validate_tool_caches "$TOOL" >/dev/null
check "the healthy subosito flutter cache survives --apply" test -x "$SUBOSITO/bin/flutter"
check "the broken subosito flutter cache is removed" test ! -d "$BROKEN_FLUTTER"

ARCH_FLUTTER="$TOOL/flutter/3.44.1"
mkdir -p "$ARCH_FLUTTER/x64/bin"
echo '#!/bin/sh' >"$ARCH_FLUTTER/x64/bin/flutter"
echo 'echo Flutter 3.44.1' >>"$ARCH_FLUTTER/x64/bin/flutter"
chmod +x "$ARCH_FLUTTER/x64/bin/flutter"
check_not "flutter at \$ver/<arch>/bin/flutter is kept" version_is_broken "$ARCH_FLUTTER" flutter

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
check "tool_check wraps binaries in timeout 20" grep -q 'timeout 20' "$FIXER"
check "potato local repair does not install daily cleanup" \
  bash -c '! grep -q install_daily_cleanup_local "$1"' _ "$SCRIPT_DIR/fix-runner-tools.sh"

echo
echo "== runner env drop-in =="

SYSROOT="$WORK/systemd"
CACHE_DIR="$WORK/dry-hostedtoolcache"
PATH_FILE="$WORK/actions-runner/.path"
export FIX_SYSTEMD_ROOT="$SYSROOT"
export FIX_TOOL_CACHE="$CACHE_DIR"
export FIX_FLUTTER_ROOT="$WORK/opt-flutter"
export FIX_ANDROID_SDK_ROOT="$WORK/opt-android-sdk"
export FIX_JAVA_HOME="/usr/lib/jvm/java-17-openjdk-amd64"
export FIX_RUNNER_PATH="$PATH_FILE"
mkdir -p "$FIX_FLUTTER_ROOT/bin" "$FIX_ANDROID_SDK_ROOT/cmdline-tools/latest/bin" \
  "$(dirname -- "$PATH_FILE")"
printf '%s\n' '/usr/local/bin:/usr/bin:/bin' >"$PATH_FILE"
ORIGINAL_PATH="$(cat "$PATH_FILE")"
SERVICE="actions.runner.Dragonshorn-Studios.selee-trotter-01.service"

APPLY=0
DROPIN_DRY="$(write_runner_env_dropin "$SERVICE")"
check "dry-run reports the drop-in" grep -q 'dry-run: would write runner env drop-in' <<<"$DROPIN_DRY"
check "dry-run does not create hostedtoolcache" test ! -e "$CACHE_DIR"
check "dry-run does not write the drop-in file" \
  test ! -e "$SYSROOT/${SERVICE}.d/tool-cache.conf"
check "dry-run does not rewrite .path" test "$(cat "$PATH_FILE")" = "$ORIGINAL_PATH"

APPLY=1
DROPIN_OUT="$(write_runner_env_dropin "$SERVICE")"
CONF="$SYSROOT/${SERVICE}.d/tool-cache.conf"
check "apply creates hostedtoolcache" test -d "$CACHE_DIR"
check "apply writes the drop-in file" test -f "$CONF"
check "drop-in sets RUNNER_TOOL_CACHE" grep -q "RUNNER_TOOL_CACHE=$CACHE_DIR" "$CONF"
check "drop-in sets JAVA_HOME" grep -q 'JAVA_HOME=/usr/lib/jvm/java-17-openjdk-amd64' "$CONF"
check "drop-in sets ANDROID_HOME" grep -q "ANDROID_HOME=$FIX_ANDROID_SDK_ROOT" "$CONF"
check "drop-in sets ANDROID_SDK_ROOT" grep -q "ANDROID_SDK_ROOT=$FIX_ANDROID_SDK_ROOT" "$CONF"
check "drop-in does not set Environment=PATH" \
  bash -c '! grep -q Environment=PATH= "$1"' _ "$CONF"
check ".path contains Flutter bin" grep -q "$FIX_FLUTTER_ROOT/bin" "$PATH_FILE"
check ".path contains sdkmanager bin" grep -q "$FIX_ANDROID_SDK_ROOT/cmdline-tools/latest/bin" "$PATH_FILE"
check ".path contains platform-tools" grep -q "$FIX_ANDROID_SDK_ROOT/platform-tools" "$PATH_FILE"
check ".path keeps the original entries" grep -q '/usr/local/bin:/usr/bin:/bin' "$PATH_FILE"
FIRST_PATH="$(cat "$PATH_FILE")"
write_runner_env_dropin "$SERVICE" >/dev/null
check "a second apply does not duplicate .path entries" test "$(cat "$PATH_FILE")" = "$FIRST_PATH"
check "apply prints a restart hint" grep -q 'restart the runner to apply' <<<"$DROPIN_OUT"
check "provisioners use the shared drop-in helper" \
  grep -q 'write_apply_runner_env_script' "$SCRIPT_DIR/provision-seele-runners.sh"
check "potato uses the shared drop-in helper" \
  grep -q 'write_apply_runner_env_script' "$SCRIPT_DIR/provision-potato-runner.sh"

SCRIPT="$WORK/apply-runner-env"
write_apply_runner_env_script "$SCRIPT"
check "the apply-runner-env script is valid bash" bash -n "$SCRIPT"

echo
printf 'passed: %s   failed: %s\n' "$PASSED" "$FAILED"
((FAILED == 0))
