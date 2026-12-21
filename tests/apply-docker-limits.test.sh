#!/usr/bin/env bash
set -Eeuo pipefail

# Unit tests for apply-docker-limits.sh. No Incus, Docker daemon, or real runner.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=/dev/null
source "$SCRIPT_DIR/apply-docker-limits.sh"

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
APPLY_DOCKER_LIMITS_ROOT="$WORK"

echo "== job-cleanup script =="

check "the GitHub hook path ends in .sh" \
  bash -c '[[ "$1" == *.sh ]]' _ "$JOB_CLEANUP_PATH"
check "the GitHub hook path is runner-job-cleanup.sh" \
  bash -c '[[ "$1" == /usr/local/sbin/runner-job-cleanup.sh ]]' _ "$JOB_CLEANUP_PATH"

JOB="$WORK/runner-job-cleanup.sh"
write_job_cleanup_script "$JOB"
check "job-cleanup is valid bash" bash -n "$JOB"
check "job-cleanup prunes stopped containers" grep -q 'docker container prune' "$JOB"
check "job-cleanup prunes dangling images only" grep -q 'docker image prune -f' "$JOB"
check_not "job-cleanup does not prune all unused images" grep -q 'docker image prune -af' "$JOB"
check "job-cleanup keeps 2GB of build cache by default" grep -q '^keep=2GB$' "$JOB"
check "job-cleanup prunes builder cache down to the class limit" grep -q -- '--keep-storage "$keep"' "$JOB"
check "job-cleanup reads the recorded class build-cache limit" \
  grep -q '/etc/runner-fleet-config/docker-build-cache.env' "$JOB"
check_not "job-cleanup never prunes volumes" grep -q 'volume prune' "$JOB"
check_not "job-cleanup never kills containers" grep -qE 'docker (kill|rm)' "$JOB"
check "job-cleanup uses a safe PATH for runsvc.sh .path" grep -q '/usr/sbin:/usr/bin:/sbin:/bin' "$JOB"
check "job-cleanup --if-idle skips while a job runs" grep -q 'Runner.Worker' "$JOB"
check "job-cleanup hook never fails the GitHub job" grep -q "trap 'exit 0' ERR" "$JOB"
check "job-cleanup wraps docker in timeout 300" grep -q 'timeout 300 docker' "$JOB"
check "idle-mode container prune uses until=10m" grep -q "until=10m" "$JOB"

echo
echo "== daemon.json merge =="

mkdir -p "$WORK/etc/docker"
printf '%s\n' '{"insecure-registries":["registry.internal"],"log-level":"warn"}' \
  >"$WORK/etc/docker/daemon.json"
DRY_RUN=0
merge_daemon_json
check "merge keeps unrelated daemon.json keys" \
  jq -e '.["insecure-registries"] == ["registry.internal"] and .["log-level"] == "warn"' \
    "$WORK/etc/docker/daemon.json"
check "merge enables builder GC" \
  jq -e '.builder.gc.enabled == true and .builder.gc.defaultKeepStorage == "5GB"' \
    "$WORK/etc/docker/daemon.json"
check "merge sets json-file log rotation when the driver is unset" \
  jq -e '.["log-driver"] == "json-file" and .["log-opts"]["max-size"] == "10m" and .["log-opts"]["max-file"] == "3"' \
    "$WORK/etc/docker/daemon.json"

if merge_daemon_json; then
  fail "a second merge reports no change"
else
  pass "a second merge reports no change"
fi

printf '%s\n' '{"log-driver":"journald","log-level":"info"}' \
  >"$WORK/etc/docker/daemon.json"
merge_daemon_json
check "merge does not override a non-json-file log-driver" \
  jq -e '.["log-driver"] == "journald" and .builder.gc.enabled == true and (.["log-opts"] | not)' \
    "$WORK/etc/docker/daemon.json"

printf '%s\n' '{"log-driver":"local"}' >"$WORK/etc/docker/daemon.json"
merge_daemon_json
check "merge adds log-opts for the local log-driver without changing it" \
  jq -e '.["log-driver"] == "local" and .["log-opts"]["max-size"] == "10m" and .builder.gc.enabled == true' \
    "$WORK/etc/docker/daemon.json"

echo
echo "== DOCKER_BUILD_CACHE_LIMIT =="

printf '%s\n' '{}' >"$WORK/etc/docker/daemon.json"
DRY_RUN=0
DOCKER_BUILD_CACHE_LIMIT=8GB resolve_build_cache_limit
check "a class limit is recorded in the guest" \
  grep -qx 'DOCKER_BUILD_CACHE_LIMIT=8GB' "$WORK/etc/runner-fleet-config/docker-build-cache.env"
check "a class limit sets the prune keep-storage" test "$BUILDER_KEEP_STORAGE" = 8GB
merge_daemon_json
check "a class limit sets builder GC defaultKeepStorage" \
  jq -e '.builder.gc.defaultKeepStorage == "8GB"' "$WORK/etc/docker/daemon.json"
BUILDER_KEEP_STORAGE=2GB DAEMON_KEEP_STORAGE=5GB
DOCKER_BUILD_CACHE_LIMIT='' resolve_build_cache_limit
check "a standalone run keeps the recorded class limit" test "$DAEMON_KEEP_STORAGE" = 8GB
if merge_daemon_json; then
  fail "an unchanged class limit does not change daemon.json"
else
  pass "an unchanged class limit does not change daemon.json"
fi
BUILDER_KEEP_STORAGE=2GB DAEMON_KEEP_STORAGE=5GB
DOCKER_BUILD_CACHE_LIMIT=default resolve_build_cache_limit
check "default removes the recorded class limit" \
  test ! -e "$WORK/etc/runner-fleet-config/docker-build-cache.env"
merge_daemon_json
check "default restores the 5GB builder GC" \
  jq -e '.builder.gc.defaultKeepStorage == "5GB"' "$WORK/etc/docker/daemon.json"
check "default restores the 2GB prune keep-storage" test "$BUILDER_KEEP_STORAGE" = 2GB
check_not "an invalid class limit is rejected" \
  bash -c 'source "$1"; APPLY_DOCKER_LIMITS_ROOT="$2" DRY_RUN=0 DOCKER_BUILD_CACHE_LIMIT=8G resolve_build_cache_limit' \
  _ "$SCRIPT_DIR/apply-docker-limits.sh" "$WORK"

echo
echo "== dry-run writes nothing =="

DRY_TREE="$WORK/dry"
mkdir -p "$DRY_TREE/etc/docker" "$DRY_TREE/opt/actions-runner"
printf '%s\n' '{"log-level":"info"}' >"$DRY_TREE/etc/docker/daemon.json"
printf 'LANG=C.UTF-8\n' >"$DRY_TREE/opt/actions-runner/.env"
touch "$DRY_TREE/opt/actions-runner/.runner"
BEFORE="$(find "$DRY_TREE" -type f -exec sha256sum {} + | sort)"
APPLY_DOCKER_LIMITS_ROOT="$DRY_TREE"
DRY_RUN=1
apply_docker_limits_on_host >/dev/null
AFTER="$(find "$DRY_TREE" -type f -exec sha256sum {} + | sort)"
check_eq "dry-run does not create or rewrite files" "$BEFORE" "$AFTER"
check_not "dry-run does not enable systemd units" test -f "$DRY_TREE/systemctl.log"

echo
echo "== GitHub hook merge =="

APPLY_DOCKER_LIMITS_ROOT="$WORK"
DRY_RUN=0
mkdir -p "$WORK/opt/actions-runner"
touch "$WORK/opt/actions-runner/.runner"
printf 'LANG=C.UTF-8\nSOME_TOKEN=keep-me\n' >"$WORK/opt/actions-runner/.env"
if merge_github_hook; then
  pass "GitHub hook is inserted when missing"
else
  fail "GitHub hook is inserted when missing"
fi
check "existing .env keys are preserved" grep -qx 'LANG=C.UTF-8' "$WORK/opt/actions-runner/.env"
check "unrelated .env values are not dumped or dropped" \
  grep -qx 'SOME_TOKEN=keep-me' "$WORK/opt/actions-runner/.env"
check "hook points at the job-cleanup script" \
  grep -qx "ACTIONS_RUNNER_HOOK_JOB_COMPLETED=/usr/local/sbin/runner-job-cleanup.sh" \
    "$WORK/opt/actions-runner/.env"
if merge_github_hook; then
  fail "a second hook merge reports no change"
else
  pass "a second hook merge reports no change"
fi

printf 'ACTIONS_RUNNER_HOOK_JOB_COMPLETED=/usr/local/sbin/runner-job-cleanup\n' \
  >"$WORK/opt/actions-runner/.env"
if merge_github_hook; then
  pass "a legacy hook path is migrated to .sh"
else
  fail "a legacy hook path is migrated to .sh"
fi
check "the migrated hook ends in .sh" \
  grep -qx "ACTIONS_RUNNER_HOOK_JOB_COMPLETED=/usr/local/sbin/runner-job-cleanup.sh" \
    "$WORK/opt/actions-runner/.env"

printf 'ACTIONS_RUNNER_HOOK_JOB_COMPLETED=/opt/custom-hook.sh\n' \
  >"$WORK/opt/actions-runner/.env"
if merge_github_hook; then
  fail "a foreign hook path is left unchanged"
else
  pass "a foreign hook path is left unchanged"
fi
check "the foreign hook value is preserved" \
  grep -qx "ACTIONS_RUNNER_HOOK_JOB_COMPLETED=/opt/custom-hook.sh" \
    "$WORK/opt/actions-runner/.env"

echo
echo "== Forgejo cache.dir merge =="

mkdir -p "$WORK/home/runner" "$WORK/etc/forgejo-runner"
printf '%s\n' '{"log":{"level":"info"},"runner":{"capacity":1},"server":{"connections":{"forgejo":{"token":"secret"}}}}' \
  >"$WORK/home/runner/runner-config.yml"
if merge_forgejo_cache_config; then
  pass "Forgejo cache.dir is inserted when missing"
else
  fail "Forgejo cache.dir is inserted when missing"
fi
check "Forgejo cache.dir is the actcache server directory" \
  jq -e '.cache.enabled == true and .cache.dir == "/home/runner/.cache/actcache"' \
    "$WORK/home/runner/runner-config.yml"
check "Forgejo token is not dropped" \
  jq -e '.server.connections.forgejo.token == "secret"' \
    "$WORK/home/runner/runner-config.yml"
if merge_forgejo_cache_config; then
  fail "a second Forgejo cache merge reports no change"
else
  pass "a second Forgejo cache merge reports no change"
fi

printf '%s\n' '{"cache":{"enabled":true,"dir":"/home/runner/.cache/act"}}' \
  >"$WORK/home/runner/runner-config.yml"
if merge_forgejo_cache_config; then
  pass "a mistaken ~/.cache/act cache.dir is migrated to actcache"
else
  fail "a mistaken ~/.cache/act cache.dir is migrated to actcache"
fi
check "migrated Forgejo cache.dir is actcache" \
  jq -e '.cache.dir == "/home/runner/.cache/actcache"' \
    "$WORK/home/runner/runner-config.yml"

printf '%s\n' '{"cache":{"enabled":true,"dir":"/custom/cache"}}' \
  >"$WORK/home/runner/runner-config.yml"
if merge_forgejo_cache_config; then
  fail "a custom Forgejo cache.dir is left unchanged"
else
  pass "a custom Forgejo cache.dir is left unchanged"
fi
check "the custom Forgejo cache.dir is preserved" \
  jq -e '.cache.dir == "/custom/cache"' \
    "$WORK/home/runner/runner-config.yml"

echo
echo "== apply on a fake GitHub guest =="

# Sourced helpers read these globals (shellcheck cannot see that from here).
# shellcheck disable=SC2034
APPLY_DOCKER_LIMITS_ROOT="$WORK/guest"
mkdir -p "$WORK/guest/opt/actions-runner" "$WORK/guest/root" "$WORK/guest/usr/local/sbin"
touch "$WORK/guest/opt/actions-runner/.runner"
touch "$WORK/guest/docker-busy"
touch "$WORK/guest/usr/local/sbin/runner-job-cleanup"
chmod 0755 "$WORK/guest/usr/local/sbin/runner-job-cleanup"
printf 'LANG=C\n' >"$WORK/guest/opt/actions-runner/.env"
printf 'actions.runner.service\n' >"$WORK/guest/opt/actions-runner/.service"
DRY_RUN=0
# shellcheck disable=SC2034
INSTALL_DAILY_CLEANUP=0
apply_docker_limits_on_host >/dev/null
check "job-cleanup is installed on the fake guest" \
  test -x "$WORK/guest/usr/local/sbin/runner-job-cleanup.sh"
check "the legacy hook file is kept until the runner restarts" \
  test -e "$WORK/guest/usr/local/sbin/runner-job-cleanup"
check "idle unit ExecStart uses the .sh hook" \
  grep -q '^ExecStart=/usr/local/sbin/runner-job-cleanup.sh --if-idle' \
    "$WORK/guest/etc/systemd/system/runner-idle-cleanup.service"
check "daemon.json is created when missing" \
  jq -e '.builder.gc.enabled == true' "$WORK/guest/etc/docker/daemon.json"
check "idle unit files are written" \
  test -f "$WORK/guest/etc/systemd/system/runner-idle-cleanup.timer"
check "GitHub apply does not enable the Forgejo idle timer" \
  bash -c '! grep -q "enable --now runner-idle-cleanup.timer" "$1"' _ \
    "$WORK/guest/systemctl.log"
check "fstrim.timer is enabled" \
  grep -q 'enable --now fstrim.timer' "$WORK/guest/systemctl.log"
check "busy Docker is not restarted" \
  bash -c '! grep -q "restart docker.service" "$1"' _ "$WORK/guest/systemctl.log"

echo
echo "== docker restart skip / restore =="

JOB_TREE="$WORK/job-busy"
mkdir -p "$JOB_TREE/etc/docker"
printf '%s\n' '{"log-level":"warn"}' >"$JOB_TREE/etc/docker/daemon.json"
touch "$JOB_TREE/job-running"
: >"$JOB_TREE/systemctl.log"
APPLY_DOCKER_LIMITS_ROOT="$JOB_TREE"
DRY_RUN=0
merge_daemon_json >/dev/null
maybe_restart_docker 1 >/dev/null
check "Docker restart is skipped while Runner.Worker is running" \
  bash -c '! grep -q "restart docker.service" "$1"' _ "$JOB_TREE/systemctl.log"
check "skipped restart keeps the merged daemon.json" \
  jq -e '.builder.gc.enabled == true and .["log-level"] == "warn"' \
    "$JOB_TREE/etc/docker/daemon.json"

FAIL_TREE="$WORK/restart-fail"
mkdir -p "$FAIL_TREE/etc/docker"
printf '%s\n' '{"log-level":"warn"}' >"$FAIL_TREE/etc/docker/daemon.json"
touch "$FAIL_TREE/docker-restart-fail"
: >"$FAIL_TREE/systemctl.log"
APPLY_DOCKER_LIMITS_ROOT="$FAIL_TREE"
DRY_RUN=0
merge_daemon_json >/dev/null
maybe_restart_docker 1 >/dev/null || true
check "a failed docker restart restores the previous daemon.json" \
  jq -e '.["log-level"] == "warn" and (.builder | not)' \
    "$FAIL_TREE/etc/docker/daemon.json"
check "a persistent docker restart failure calls reset-failed" \
  grep -q 'reset-failed docker.service' "$FAIL_TREE/systemctl.log"
check "a persistent docker restart failure retries restart" \
  bash -c 'test "$(grep -c "restart docker.service" "$1")" -eq 2' _ "$FAIL_TREE/systemctl.log"

RETRY_TREE="$WORK/restart-retry"
mkdir -p "$RETRY_TREE/etc/docker"
printf '%s\n' '{"log-level":"warn"}' >"$RETRY_TREE/etc/docker/daemon.json"
touch "$RETRY_TREE/docker-restart-fail-once"
: >"$RETRY_TREE/systemctl.log"
APPLY_DOCKER_LIMITS_ROOT="$RETRY_TREE"
DRY_RUN=0
merge_daemon_json >/dev/null
maybe_restart_docker 1 >/dev/null
check "a recovered docker restart calls restart twice" \
  bash -c 'test "$(grep -c "restart docker.service" "$1")" -eq 2' _ "$RETRY_TREE/systemctl.log"
check "a recovered docker restart calls reset-failed" \
  grep -q 'reset-failed docker.service' "$RETRY_TREE/systemctl.log"
check "a recovered docker restart restores the previous daemon.json" \
  jq -e '.["log-level"] == "warn" and (.builder | not)' \
    "$RETRY_TREE/etc/docker/daemon.json"

IDLE_TREE="$WORK/guest-idle"
mkdir -p "$IDLE_TREE/opt/actions-runner" "$IDLE_TREE/usr/local/sbin"
touch "$IDLE_TREE/opt/actions-runner/.runner"
touch "$IDLE_TREE/usr/local/sbin/runner-job-cleanup"
chmod 0755 "$IDLE_TREE/usr/local/sbin/runner-job-cleanup"
printf 'LANG=C\n' >"$IDLE_TREE/opt/actions-runner/.env"
printf 'actions.runner.service\n' >"$IDLE_TREE/opt/actions-runner/.service"
APPLY_DOCKER_LIMITS_ROOT="$IDLE_TREE"
DRY_RUN=0
# shellcheck disable=SC2034
INSTALL_DAILY_CLEANUP=0
apply_docker_limits_on_host >/dev/null
check "the legacy hook file is removed after a successful runner restart" \
  test ! -e "$IDLE_TREE/usr/local/sbin/runner-job-cleanup"

NORUNNER_TREE="$WORK/no-runner"
mkdir -p "$NORUNNER_TREE/usr/local/sbin"
touch "$NORUNNER_TREE/usr/local/sbin/runner-job-cleanup"
chmod 0755 "$NORUNNER_TREE/usr/local/sbin/runner-job-cleanup"
APPLY_DOCKER_LIMITS_ROOT="$NORUNNER_TREE"
DRY_RUN=0
# shellcheck disable=SC2034
INSTALL_DAILY_CLEANUP=0
apply_docker_limits_on_host >/dev/null
check "the legacy hook file is removed when no GitHub runner is present" \
  test ! -e "$NORUNNER_TREE/usr/local/sbin/runner-job-cleanup"

# Sourced helpers read this global (shellcheck cannot see that from here).
# shellcheck disable=SC2034
APPLY_DOCKER_LIMITS_ROOT="$WORK"

echo
echo "== guest installer script =="

GUEST_APPLY="$WORK/apply-guest.sh"
write_guest_apply_script "$GUEST_APPLY"
check "the guest apply script is valid bash" bash -n "$GUEST_APPLY"
check "the guest apply script embeds job-cleanup" grep -q 'docker container prune' "$GUEST_APPLY"
check "the guest apply script installs the .sh hook" \
  grep -q '/usr/local/sbin/runner-job-cleanup.sh' "$GUEST_APPLY"
check "the guest apply script never volume-prunes" \
  bash -c '! grep -q "volume prune" "$1"' _ "$GUEST_APPLY"

echo
echo "== provisioner and heal wiring =="

check "Seele provisioner pushes apply-docker-limits into the golden VM" \
  grep -q 'write_guest_apply_script' "$SCRIPT_DIR/provision-seele-runners.sh"
check "Seele provisioner applies limits on GitHub and Forgejo clones" \
  grep -q 'apply_docker_limits_to_guest' "$SCRIPT_DIR/provision-seele-runners.sh"
check "potato provisioner applies limits locally after install" \
  grep -q 'apply-docker-limits.sh" --apply --local' "$SCRIPT_DIR/provision-potato-runner.sh"
check "Seele Forgejo config sets cache.dir" \
  grep -q 'cache: {enabled: true, dir: \$cache}' "$SCRIPT_DIR/provision-seele-runners.sh"
check "potato Forgejo config sets cache.dir" \
  grep -q 'cache:{enabled:true, dir:\$cache}' "$SCRIPT_DIR/provision-potato-runner.sh"
check "heal-runners Forgejo config sets cache.dir" \
  grep -q 'cache: {enabled: true, dir: \$cache}' "$SCRIPT_DIR/heal-runners.sh"
check "heal-runners auto-cleans RUNNING VMs at 85%" \
  grep -q 'HOST_RECLAIM_PERCENT=85' "$SCRIPT_DIR/heal-runners.sh"
check "heal-runners grows the pool at 90%" \
  grep -q 'HOST_POOL_GROW_PERCENT=90' "$SCRIPT_DIR/heal-runners.sh"
check "heal-runners still skips pool growth at 95%" \
  grep -q 'HOST_CRITICAL_PERCENT=95' "$SCRIPT_DIR/heal-runners.sh"
check "heal-runners reclaims only after taking seele-runners.lock" \
  awk '/^main\(\)/{m=1} m && /seele-runners.lock/{l=NR} m && /maybe_reclaim_host_space/{r=NR} END{exit !(m && l && r && l<r)}' \
    "$SCRIPT_DIR/heal-runners.sh"
check "heal-runners uses --no-emergency for unattended reclaim" \
  grep -q -- '--no-emergency' "$SCRIPT_DIR/heal-runners.sh"
check "heal-runners fstrims loop-backed pools after guest cleanup" \
  grep -q 'fstrim_loop_backed_pools' "$SCRIPT_DIR/heal-runners.sh"
check "heal-runners does not launch offline rescue unattended" \
  bash -c '! grep -q "rescue-runner-disks.sh --apply" "$1" || grep -q "never on RUNNING VMs" "$1"' \
    _ "$SCRIPT_DIR/heal-runners.sh"
check "status dashboard reports disk limits" \
  grep -q 'print_disk_limits' "$SCRIPT_DIR/runner-fleet-status.sh"
check "status looks for the .sh job-cleanup hook" \
  grep -q '/usr/local/sbin/runner-job-cleanup.sh' "$SCRIPT_DIR/runner-fleet-status.sh"
check "Seele Forgejo cache.dir is actcache not act" \
  grep -q '/home/runner/.cache/actcache' "$SCRIPT_DIR/provision-seele-runners.sh"
check "potato Forgejo cache.dir is actcache" \
  grep -q 'cache/actcache' "$SCRIPT_DIR/provision-potato-runner.sh"
check "heal-runners Forgejo cache.dir is actcache" \
  grep -q 'cache/actcache' "$SCRIPT_DIR/heal-runners.sh"
check "golden-image packages still omit postgresql" \
  bash -c "! grep -A3 '^packages=(' '$SCRIPT_DIR/provision-seele-runners.sh' | grep -q postgresql"

echo
echo "== command line =="

parse_args --apply --vm selee-trotter-01
check_eq "--apply disables dry-run" "0" "$DRY_RUN"
check_eq "--vm is parsed" "selee-trotter-01" "$TARGET_VM"
parse_args --dry-run --local
check_eq "--dry-run is the default apply mode" "1" "$DRY_RUN"
check_eq "--local selects local mode" "local" "$MODE"

if ( parse_args --not-a-flag ) >/dev/null 2>&1; then
  fail "an unknown option is rejected"
else
  pass "an unknown option is rejected"
fi

echo
echo "== apply visits every owned runner VM =="

APPLIED="$WORK/applied-vms"
: >"$APPLIED"
incus() {
  # incus exec/file push inherit the caller's stdin. A `while read` loop over
  # VM names is drained after the first guest if these commands consume it.
  case "$1" in
    exec|file) cat >/dev/null ;;
  esac
  case "$*" in
    "admin waitready --timeout=60") return 0 ;;
    "list --format csv -c n") printf 'selee-trotter-01\nselee-trotter-02\n' ;;
    "info selee-trotter-01"|"info selee-trotter-02") return 0 ;;
    "config get selee-trotter-01 user.seele.role"|"config get selee-trotter-02 user.seele.role")
      printf 'github-runner-v1\n'
      ;;
    "list selee-trotter-01 --format csv -c s"|"list selee-trotter-02 --format csv -c s")
      printf 'RUNNING\n'
      ;;
    *)
      if [[ "$1" == exec && "$*" == *"bash /root/apply-docker-limits"* ]]; then
        printf '%s\n' "$2" >>"$APPLIED"
      fi
      return 0
      ;;
  esac
}

DRY_RUN=0
# Sourced helpers read this global (shellcheck cannot see that from here).
# shellcheck disable=SC2034
INSTALL_DAILY_CLEANUP=0
apply_to_all_incus >/dev/null
check_eq "apply --incus runs the guest installer on both owned VMs" \
  $'selee-trotter-01\nselee-trotter-02' "$(sort -u "$APPLIED")"

echo
printf 'passed: %s   failed: %s\n' "$PASSED" "$FAILED"
((FAILED == 0))
