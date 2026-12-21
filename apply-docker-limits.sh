#!/usr/bin/env bash
set -Eeuo pipefail
shopt -s inherit_errexit

# Install Docker builder GC, log rotation, per-job/idle prune, fstrim, and
# runner workspace/cache limits on provisioner-managed guests and the potato.
# Default is dry-run: nothing is written, pushed, or restarted.

MODE=all
TARGET_VM=""
DRY_RUN=1
INSTALL_DAILY_CLEANUP="${INSTALL_DAILY_CLEANUP:-1}"
DAILY_CLEANUP_VOLUMES="${DAILY_CLEANUP_VOLUMES:-0}"
readonly LOCK_FILE=/run/lock/runner-fleet-docker-limits.lock
readonly POTATO_STATE=/etc/runner-fleet-config/potato-runner.json
readonly JOB_CLEANUP_PATH=/usr/local/sbin/runner-job-cleanup.sh
readonly LEGACY_JOB_CLEANUP_PATH=/usr/local/sbin/runner-job-cleanup
readonly DAILY_CLEANUP_PATH=/usr/local/sbin/runner-daily-cleanup
readonly GITHUB_RUNNER_DIR=/opt/actions-runner
readonly GITHUB_HOOK_KEY=ACTIONS_RUNNER_HOOK_JOB_COMPLETED
FORGEJO_CACHE_DIR="${FORGEJO_CACHE_DIR:-/home/runner/.cache/actcache}"
DAEMON_JSON_PREV=""
DOCKER_RESTART_FAILED=0
# Defaults when no class limit is recorded. A runner class can override both
# with DOCKER_BUILD_CACHE_LIMIT, which the provisioner records in the guest.
BUILDER_KEEP_STORAGE=2GB
DAEMON_KEEP_STORAGE=5GB
readonly BUILD_CACHE_ENV=/etc/runner-fleet-config/docker-build-cache.env
readonly LOG_MAX_SIZE=10m
readonly LOG_MAX_FILE=3
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
readonly SCRIPT_DIR

log()  { printf '\n🛡️  [%s] %s\n' "$(date '+%F %T')" "$*"; }
warn() { printf '\n⚠️  WARNING: %s\n' "$*" >&2; }
die()  { printf '\n❌ ERROR: %s\n' "$*" >&2; exit 1; }
note() { printf '    %s\n' "$*"; }

usage() {
  cat <<'EOF'
Usage:
  sudo ./apply-docker-limits.sh              # dry-run all managed runners
  sudo ./apply-docker-limits.sh --dry-run
  sudo ./apply-docker-limits.sh --apply
  sudo ./apply-docker-limits.sh --apply --vm NAME
  sudo ./apply-docker-limits.sh --apply --incus
  sudo ./apply-docker-limits.sh --apply --local

Options:
  --dry-run   Default. Report what would change; write nothing.
  --apply     Merge daemon.json, install scripts/units, set hooks.
  --incus     Provisioner-owned Incus runner VMs only.
  --vm NAME   One owned runner VM.
  --local     Direct potato runner only.
  --help      Show this help.

GitHub runners get ACTIONS_RUNNER_HOOK_JOB_COMPLETED in the runner .env
file (runsvc.sh PATH comes from .path; the hook script uses a safe PATH).
Forgejo runners get a 15-minute idle timer that skips while a job runs.
Docker volumes are never pruned. Running job containers are never killed.
EOF
}

# ---------------------------------------------------------------------------
# Path helpers. Tests set APPLY_DOCKER_LIMITS_ROOT to a fake tree.
# ---------------------------------------------------------------------------
limits_path() {
  printf '%s%s\n' "${APPLY_DOCKER_LIMITS_ROOT:-}" "$1"
}

limits_systemctl() {
  if [[ -n "${APPLY_DOCKER_LIMITS_ROOT:-}" ]]; then
    printf 'systemctl %s\n' "$*" >>"$(limits_path /systemctl.log)"
    if [[ "$*" == "restart docker.service" ]]; then
      if [[ -e "$(limits_path /docker-restart-fail-once)" ]]; then
        rm -f -- "$(limits_path /docker-restart-fail-once)"
        return 1
      fi
      if [[ -e "$(limits_path /docker-restart-fail)" ]]; then
        return 1
      fi
    fi
    case "$*" in
      "is-active "*|"is-enabled "*) return 1 ;;
    esac
    return 0
  fi
  command -v systemctl >/dev/null 2>&1 || return 1
  systemctl "$@"
}

limits_docker_busy() {
  if [[ -n "${APPLY_DOCKER_LIMITS_ROOT:-}" ]]; then
    [[ -e "$(limits_path /docker-busy)" ]]
    return
  fi
  command -v docker >/dev/null 2>&1 || return 1
  docker ps -q 2>/dev/null | grep -q .
}

limits_runner_user() {
  local state user
  state="$(limits_path "$POTATO_STATE")"
  if [[ -s "$state" ]] && command -v jq >/dev/null 2>&1; then
    user="$(jq -r '.user // empty' "$state" 2>/dev/null || true)"
    [[ -n "$user" ]] && { printf '%s\n' "$user"; return 0; }
  fi
  printf 'runner\n'
}

runner_job_is_running() {
  local user
  if [[ -n "${APPLY_DOCKER_LIMITS_ROOT:-}" ]]; then
    [[ -e "$(limits_path /job-running)" ]] && return 0
    limits_docker_busy
    return
  fi
  user="$(limits_runner_user)"
  pgrep -u "$user" -f 'Runner.Worker' >/dev/null 2>&1 && return 0
  limits_docker_busy
}

github_runner_present() {
  [[ -e "$(limits_path "$GITHUB_RUNNER_DIR/.runner")" ]]
}

forgejo_runner_present() {
  [[ -e "$(limits_path /home/runner/runner-config.yml)" ]] \
    || [[ -e "$(limits_path /etc/forgejo-runner/runner-config.yml)" ]]
}

potato_provider() {
  local state
  state="$(limits_path "$POTATO_STATE")"
  [[ -s "$state" ]] || return 1
  command -v jq >/dev/null 2>&1 || return 1
  jq -er '.provider' "$state" 2>/dev/null
}

# ---------------------------------------------------------------------------
# Job / idle Docker cleanup. Never prune volumes, never kill running
# containers. Safe to run as the unprivileged runner user (GitHub hook).
# ---------------------------------------------------------------------------
job_cleanup_body() {
  cat <<'EOF'
#!/usr/bin/env bash
set -Eeuo pipefail

# GitHub runsvc.sh replaces PATH with the contents of .path. Keep a
# predictable PATH so /usr/bin/docker is found when this runs as a hook.
export PATH="/usr/sbin:/usr/bin:/sbin:/bin${PATH:+:$PATH}"

# As a job hook this must not fail the GitHub job. The idle timer may
# report a non-zero status in the journal, but still never kills work.
if [[ "${1:-}" != --if-idle ]]; then
  trap 'exit 0' ERR
fi

runner_acct=runner
if [[ -s /etc/runner-fleet-config/potato-runner.json ]] && command -v jq >/dev/null 2>&1; then
  u="$(jq -r '.user // empty' /etc/runner-fleet-config/potato-runner.json 2>/dev/null || true)"
  [[ -n "$u" ]] && runner_acct="$u"
fi

if [[ "${1:-}" == --if-idle ]]; then
  if pgrep -u "$runner_acct" -f 'Runner.Worker' >/dev/null 2>&1; then
    exit 0
  fi
  if command -v docker >/dev/null 2>&1 && docker ps -q 2>/dev/null | grep -q .; then
    exit 0
  fi
fi

command -v docker >/dev/null 2>&1 || exit 0
docker info >/dev/null 2>&1 || exit 0

run_docker() {
  if command -v timeout >/dev/null 2>&1; then
    timeout 300 docker "$@"
  else
    docker "$@"
  fi
}

# Stopped containers only. Dangling images only. No volumes.
if [[ "${1:-}" == --if-idle ]]; then
  run_docker container prune -f --filter 'until=10m' >/dev/null || true
else
  run_docker container prune -f >/dev/null || true
fi
run_docker image prune -f >/dev/null || true
# Keep the class build-cache limit recorded by the provisioner, else 2GB.
keep=2GB
if [[ -r /etc/runner-fleet-config/docker-build-cache.env ]]; then
  v="$(sed -n 's/^DOCKER_BUILD_CACHE_LIMIT=//p' /etc/runner-fleet-config/docker-build-cache.env | tail -n1)"
  [[ "$v" =~ ^[1-9][0-9]*(MB|GB|TB)$ ]] && keep="$v"
fi
run_docker builder prune -f --keep-storage "$keep" >/dev/null \
  || run_docker builder prune -f >/dev/null \
  || true
exit 0
EOF
}

# DOCKER_BUILD_CACHE_LIMIT from the provisioner: a size records it in the
# guest, "default" removes the record, and empty (a standalone retrofit run)
# keeps whatever is recorded. The recorded value replaces both the daemon GC
# keep-storage and the per-job/daily prune keep-storage.
resolve_build_cache_limit() {
  local file current="" tmp
  file="$(limits_path "$BUILD_CACHE_ENV")"
  if [[ -r "$file" ]]; then
    current="$(sed -n 's/^DOCKER_BUILD_CACHE_LIMIT=//p' "$file" | tail -n1)"
  fi
  case "${DOCKER_BUILD_CACHE_LIMIT:-}" in
    "") : ;;
    default)
      if [[ -e "$file" ]]; then
        if [[ "$DRY_RUN" == 1 ]]; then
          note "would remove $BUILD_CACHE_ENV (back to default build-cache limits)"
        else
          rm -f -- "$file"
          note "removed $BUILD_CACHE_ENV (back to default build-cache limits)"
        fi
      fi
      current=""
      ;;
    *)
      [[ "$DOCKER_BUILD_CACHE_LIMIT" =~ ^[1-9][0-9]*(MB|GB|TB)$ ]] \
        || die "DOCKER_BUILD_CACHE_LIMIT must look like 8GB, 512MB or 1TB; got '$DOCKER_BUILD_CACHE_LIMIT'."
      if [[ "$current" != "$DOCKER_BUILD_CACHE_LIMIT" ]]; then
        if [[ "$DRY_RUN" == 1 ]]; then
          note "would record DOCKER_BUILD_CACHE_LIMIT=$DOCKER_BUILD_CACHE_LIMIT in $BUILD_CACHE_ENV"
        else
          install -d -m 0755 "$(dirname -- "$file")"
          tmp="$(mktemp)"
          printf 'DOCKER_BUILD_CACHE_LIMIT=%s\n' "$DOCKER_BUILD_CACHE_LIMIT" >"$tmp"
          chmod 0644 "$tmp"
          mv -f "$tmp" "$file"
          note "recorded DOCKER_BUILD_CACHE_LIMIT=$DOCKER_BUILD_CACHE_LIMIT in $BUILD_CACHE_ENV"
        fi
      fi
      current="$DOCKER_BUILD_CACHE_LIMIT"
      ;;
  esac
  if [[ "$current" =~ ^[1-9][0-9]*(MB|GB|TB)$ ]]; then
    DAEMON_KEEP_STORAGE="$current"
    BUILDER_KEEP_STORAGE="$current"
  fi
}

write_job_cleanup_script() {
  local dest="$1"
  job_cleanup_body >"$dest"
  chmod 0755 "$dest"
}

install_job_cleanup() {
  local dest src
  dest="$(limits_path "$JOB_CLEANUP_PATH")"
  if [[ "$DRY_RUN" == 1 ]]; then
    note "would install $JOB_CLEANUP_PATH (container prune, dangling images, builder --keep-storage $BUILDER_KEEP_STORAGE; no volumes)"
    return 0
  fi
  install -d -m 0755 "$(dirname -- "$dest")"
  src="$(mktemp)"
  job_cleanup_body >"$src"
  chmod 0755 "$src"
  mv -f "$src" "$dest"
  note "installed $JOB_CLEANUP_PATH"
}

# The running GitHub listener still has the old hook path until it restarts.
# Leave the extensionless file until that restart succeeds, or until no
# GitHub runner is present to load it.
remove_legacy_job_cleanup() {
  local legacy
  legacy="$(limits_path "$LEGACY_JOB_CLEANUP_PATH")"
  [[ -e "$legacy" ]] || return 0
  if [[ "$DRY_RUN" == 1 ]]; then
    note "would remove legacy $LEGACY_JOB_CLEANUP_PATH"
    return 0
  fi
  rm -f -- "$legacy"
  note "removed legacy $LEGACY_JOB_CLEANUP_PATH"
}

# ---------------------------------------------------------------------------
# daemon.json merge. Extra keys are preserved; invalid JSON is left alone.
# log-opts are only added for json-file/local (or an unset driver). Other
# log-drivers are never overridden.
# ---------------------------------------------------------------------------
validate_daemon_json_file() {
  local file="$1" out
  [[ -n "${APPLY_DOCKER_LIMITS_ROOT:-}" ]] && return 0
  command -v dockerd >/dev/null 2>&1 || return 0
  out="$(dockerd --validate --config-file "$file" 2>&1)" || {
    if grep -qiE 'unknown flag|flag provided but not defined' <<<"$out"; then
      return 0
    fi
    warn "dockerd --validate rejected the merged daemon.json; leaving the existing file."
    printf '%s\n' "$out" >&2
    return 1
  }
  return 0
}

restore_daemon_json() {
  local file
  file="$(limits_path /etc/docker/daemon.json)"
  if [[ -n "${DAEMON_JSON_PREV:-}" && -f "$DAEMON_JSON_PREV" ]]; then
    mv -f "$DAEMON_JSON_PREV" "$file"
    DAEMON_JSON_PREV=""
    note "restored previous daemon.json after docker restart failed"
  elif [[ -z "${DAEMON_JSON_PREV:-}" ]]; then
    rm -f -- "$file"
    note "removed new daemon.json after docker restart failed (no previous file)"
  fi
}

merge_daemon_json() {
  local file current merged tmp builder_patch log_patch driver
  file="$(limits_path /etc/docker/daemon.json)"
  command -v jq >/dev/null 2>&1 || { warn "jq is required to merge daemon.json; skipping Docker daemon limits."; return 1; }
  if [[ -s "$file" ]] && ! jq -e 'type == "object"' "$file" >/dev/null 2>&1; then
    warn "$file exists but is not a JSON object; leaving it untouched."
    return 1
  fi
  if [[ -s "$file" ]]; then
    current="$(cat "$file")"
  else
    current='{}'
  fi
  builder_patch="$(jq -nc --arg keep "$DAEMON_KEEP_STORAGE" \
    '{builder:{gc:{enabled:true,defaultKeepStorage:$keep}}}')"
  driver="$(jq -r '.["log-driver"] // empty' <<<"$current")"
  log_patch='{}'
  case "$driver" in
    json-file|'')
      log_patch="$(jq -nc --arg size "$LOG_MAX_SIZE" --arg files "$LOG_MAX_FILE" \
        '{"log-driver":"json-file","log-opts":{"max-size":$size,"max-file":$files}}')"
      ;;
    local)
      log_patch="$(jq -nc --arg size "$LOG_MAX_SIZE" --arg files "$LOG_MAX_FILE" \
        '{"log-opts":{"max-size":$size,"max-file":$files}}')"
      ;;
    *)
      note "leaving existing log-driver=$driver; not adding json-file log-opts"
      ;;
  esac
  merged="$(jq -c -s '.[0] * .[1] * .[2]' \
    <(printf '%s\n' "$current") \
    <(printf '%s\n' "$builder_patch") \
    <(printf '%s\n' "$log_patch"))"
  if [[ "$(jq -c -S . <<<"$current")" == "$(jq -c -S . <<<"$merged")" ]]; then
    note "daemon.json already has builder GC and compatible log rotation"
    return 1
  fi
  if [[ "$DRY_RUN" == 1 ]]; then
    note "would merge builder.gc.defaultKeepStorage=$DAEMON_KEEP_STORAGE into /etc/docker/daemon.json (json-file/local log-opts only)"
    return 0
  fi
  tmp="$(mktemp)"
  printf '%s\n' "$(jq . <<<"$merged")" >"$tmp"
  chmod 0644 "$tmp"
  if ! validate_daemon_json_file "$tmp"; then
    rm -f -- "$tmp"
    return 1
  fi
  install -d -m 0755 "$(dirname -- "$file")"
  DAEMON_JSON_PREV=""
  if [[ -e "$file" ]]; then
    DAEMON_JSON_PREV="$(mktemp)"
    cp -a "$file" "$DAEMON_JSON_PREV"
  fi
  mv -f "$tmp" "$file"
  note "merged Docker daemon.json builder GC and log rotation"
  return 0
}

# Restart dockerd when daemon.json changed and no job/containers are running.
# Applies on potato and on Seele guests (guests are not rebooted after apply).
# A live job must not lose its containers. If the first restart fails, restore
# the previous daemon.json and try to start Docker again so it is not left
# stopped.
maybe_restart_docker() {
  local changed="$1"
  DOCKER_RESTART_FAILED=0
  [[ "$changed" == 1 ]] || return 0
  if runner_job_is_running; then
    warn "daemon.json changed; Docker restart skipped because a runner job or containers are running. Limits apply on the next Docker restart."
    if [[ -n "${DAEMON_JSON_PREV:-}" ]]; then
      rm -f -- "$DAEMON_JSON_PREV"
      DAEMON_JSON_PREV=""
    fi
    return 0
  fi
  if [[ "$DRY_RUN" == 1 ]]; then
    note "would restart docker.service (idle) so daemon.json takes effect"
    return 0
  fi
  if limits_systemctl restart docker.service; then
    if [[ -n "${DAEMON_JSON_PREV:-}" ]]; then
      rm -f -- "$DAEMON_JSON_PREV"
      DAEMON_JSON_PREV=""
    fi
    note "restarted docker.service"
    return 0
  fi
  warn "docker.service restart failed; restoring the previous daemon.json"
  restore_daemon_json
  limits_systemctl reset-failed docker.service >/dev/null 2>&1 || true
  if limits_systemctl restart docker.service; then
    note "restarted docker.service with the restored daemon.json"
    return 0
  fi
  warn "docker.service failed to start after restoring daemon.json; Docker may be stopped. Not restarting the runner service."
  DOCKER_RESTART_FAILED=1
  return 1
}

# ---------------------------------------------------------------------------
# systemd units
# ---------------------------------------------------------------------------
install_fstrim_timer() {
  if [[ "$DRY_RUN" == 1 ]]; then
    note "would enable fstrim.timer"
    return 0
  fi
  if limits_systemctl enable --now fstrim.timer >/dev/null 2>&1; then
    note "enabled fstrim.timer"
  else
    warn "Could not enable fstrim.timer (install util-linux if the unit is missing)."
  fi
}

write_unit_file() {
  local path="$1" content="$2" tmp
  if [[ "$DRY_RUN" == 1 ]]; then
    note "would write $path"
    return 0
  fi
  install -d -m 0755 "$(dirname -- "$path")"
  tmp="$(mktemp)"
  printf '%s\n' "$content" >"$tmp"
  chmod 0644 "$tmp"
  mv -f "$tmp" "$path"
}

install_idle_cleanup_units() {
  local service timer
  service="$(limits_path /etc/systemd/system/runner-idle-cleanup.service)"
  timer="$(limits_path /etc/systemd/system/runner-idle-cleanup.timer)"
  write_unit_file "$service" "$(cat <<'UNIT'
[Unit]
Description=Idle Docker cleanup for a runner (skips while a job runs)
After=docker.service

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/runner-job-cleanup.sh --if-idle
Nice=10
IOSchedulingClass=idle
UNIT
)"
  write_unit_file "$timer" "$(cat <<'TIMER'
[Unit]
Description=Idle Docker cleanup timer for Forgejo/act_runner

[Timer]
OnBootSec=15min
OnUnitActiveSec=15min
RandomizedDelaySec=3min
Persistent=true

[Install]
WantedBy=timers.target
TIMER
)"
  if [[ "$DRY_RUN" != 1 ]]; then
    limits_systemctl daemon-reload >/dev/null 2>&1 || true
  fi
}

enable_idle_cleanup_timer() {
  if [[ "$DRY_RUN" == 1 ]]; then
    note "would enable runner-idle-cleanup.timer (every 15 min, skips while a job runs)"
    return 0
  fi
  limits_systemctl daemon-reload >/dev/null 2>&1 || true
  if limits_systemctl enable --now runner-idle-cleanup.timer >/dev/null 2>&1; then
    note "enabled runner-idle-cleanup.timer"
  else
    warn "Could not enable runner-idle-cleanup.timer."
  fi
}

install_daily_cleanup() {
  local dest src unit timer
  [[ "$INSTALL_DAILY_CLEANUP" == 1 ]] || return 0
  dest="$(limits_path "$DAILY_CLEANUP_PATH")"
  src="$(limits_path /root/runner-daily-cleanup)"
  if [[ "$DRY_RUN" == 1 ]]; then
    note "would install $DAILY_CLEANUP_PATH and enable runner-daily-cleanup.timer"
  else
    if [[ -s "$src" ]]; then
      install -d -m 0755 "$(dirname -- "$dest")"
      if [[ -n "${APPLY_DOCKER_LIMITS_ROOT:-}" ]]; then
        install -m 0755 "$src" "$dest"
      else
        install -o root -g root -m 0755 "$src" "$dest"
      fi
      note "installed $DAILY_CLEANUP_PATH from /root/runner-daily-cleanup"
    elif [[ -z "${APPLY_DOCKER_LIMITS_ROOT:-}" && -n "${SCRIPT_DIR:-}" && -f "$SCRIPT_DIR/cleanup-runner-disks.sh" ]]; then
      bash -c '
        set -Eeuo pipefail
        # shellcheck source=/dev/null
        source "$1"
        write_daily_cleanup_script "$2"
      ' bash "$SCRIPT_DIR/cleanup-runner-disks.sh" "$dest"
      note "installed $DAILY_CLEANUP_PATH"
    elif [[ ! -x "$dest" ]]; then
      warn "Daily cleanup script is missing; threshold prune timer was not installed."
      return 0
    fi
  fi

  unit="$(limits_path /etc/systemd/system/runner-daily-cleanup.service)"
  timer="$(limits_path /etc/systemd/system/runner-daily-cleanup.timer)"
  write_unit_file "$unit" "$(cat <<UNIT
[Unit]
Description=Daily cleanup for disposable Actions runner data
After=docker.service
Requires=docker.service

[Service]
Type=oneshot
ExecStart=$DAILY_CLEANUP_PATH
Nice=10
IOSchedulingClass=idle
Environment=DAILY_CLEANUP_VOLUMES=${DAILY_CLEANUP_VOLUMES:-0}
UNIT
)"
  write_unit_file "$timer" "$(cat <<'TIMER'
[Unit]
Description=Daily cleanup timer for Actions runner data

[Timer]
OnCalendar=daily
RandomizedDelaySec=1h
Persistent=true

[Install]
WantedBy=timers.target
TIMER
)"
  if [[ "$DRY_RUN" == 1 ]]; then
    return 0
  fi
  limits_systemctl daemon-reload >/dev/null 2>&1 || true
  limits_systemctl enable runner-daily-cleanup.timer >/dev/null 2>&1 \
    || warn "Could not enable runner-daily-cleanup.timer."
}

# ---------------------------------------------------------------------------
# GitHub hook (.env) and Forgejo cache config
# ---------------------------------------------------------------------------
upsert_env_key() {
  local file="$1" key="$2" value="$3" tmp line found=0
  if [[ -f "$file" ]] && grep -qE "^${key}=" "$file"; then
    if grep -qxF "${key}=${value}" "$file"; then
      return 1
    fi
  fi
  if [[ "$DRY_RUN" == 1 ]]; then
    note "would set $key in $file"
    return 0
  fi
  tmp="$(mktemp)"
  if [[ -f "$file" ]]; then
    while IFS= read -r line || [[ -n "$line" ]]; do
      if [[ "$line" == "${key}="* ]]; then
        printf '%s=%s\n' "$key" "$value"
        found=1
      else
        printf '%s\n' "$line"
      fi
    done <"$file" >"$tmp"
  fi
  if [[ "$found" != 1 ]]; then
    printf '%s=%s\n' "$key" "$value" >>"$tmp"
  fi
  if [[ -f "$file" ]]; then
    chmod --reference="$file" "$tmp" 2>/dev/null || chmod 0644 "$tmp"
    chown --reference="$file" "$tmp" 2>/dev/null || true
  else
    chmod 0644 "$tmp"
  fi
  mv -f "$tmp" "$file"
  return 0
}

merge_github_hook() {
  local env_file owner current
  github_runner_present || return 0
  env_file="$(limits_path "$GITHUB_RUNNER_DIR/.env")"
  current=""
  if [[ -f "$env_file" ]]; then
    current="$(grep "^${GITHUB_HOOK_KEY}=" "$env_file" | tail -n1 | cut -d= -f2- || true)"
  fi
  if [[ -n "$current" && "$current" != "$JOB_CLEANUP_PATH" && "$current" != "$LEGACY_JOB_CLEANUP_PATH" ]]; then
    warn "$GITHUB_HOOK_KEY is already $current; leaving it unchanged (expected $JOB_CLEANUP_PATH)"
    return 1
  fi
  if upsert_env_key "$env_file" "$GITHUB_HOOK_KEY" "$JOB_CLEANUP_PATH"; then
    if [[ "$DRY_RUN" != 1 ]]; then
      if [[ -d "$(limits_path "$GITHUB_RUNNER_DIR")" ]]; then
        owner="$(stat -c '%U:%G' "$(limits_path "$GITHUB_RUNNER_DIR")" 2>/dev/null || true)"
        [[ -z "$owner" ]] || chown "$owner" "$env_file" 2>/dev/null || true
      fi
      if [[ "$current" == "$LEGACY_JOB_CLEANUP_PATH" ]]; then
        note "migrated $GITHUB_HOOK_KEY to $JOB_CLEANUP_PATH"
      else
        note "set $GITHUB_HOOK_KEY in $GITHUB_RUNNER_DIR/.env"
      fi
    fi
    return 0
  fi
  note "GitHub job-completed hook already points at $JOB_CLEANUP_PATH"
  return 1
}

maybe_restart_github_runner() {
  local changed="$1" service
  [[ "$changed" == 1 ]] || return 0
  github_runner_present || return 0
  service="$(cat "$(limits_path "$GITHUB_RUNNER_DIR/.service")" 2>/dev/null || true)"
  [[ -n "$service" ]] || return 0
  if [[ "${DOCKER_RESTART_FAILED:-0}" == 1 ]]; then
    warn "GitHub hook updated; runner restart skipped because docker.service is not running."
    return 1
  fi
  if runner_job_is_running; then
    warn "GitHub hook updated; runner restart skipped because a job is running. The hook applies on the next runner restart."
    return 1
  fi
  if [[ "$DRY_RUN" == 1 ]]; then
    note "would restart $service so the job-completed hook is loaded"
    return 0
  fi
  if limits_systemctl restart "$service"; then
    note "restarted $service"
    return 0
  fi
  warn "Could not restart $service; the hook applies on the next runner restart."
  return 1
}

forgejo_config_paths() {
  local path
  for path in /home/runner/runner-config.yml /etc/forgejo-runner/runner-config.yml; do
    [[ -e "$(limits_path "$path")" ]] && printf '%s\n' "$path"
  done
}

forgejo_cache_dir_is_ours() {
  local dir_now="$1"
  [[ -z "$dir_now" || "$dir_now" == "$FORGEJO_CACHE_DIR" ]] && return 0
  [[ "$dir_now" == /home/runner/.cache/act ]] && return 0
  [[ "$dir_now" == */.cache/act ]] && return 0
  return 1
}

merge_forgejo_cache_config() {
  local rel file current merged tmp changed=1 dir_now
  command -v jq >/dev/null 2>&1 || return 1
  changed=1
  while IFS= read -r rel; do
    [[ -n "$rel" ]] || continue
    file="$(limits_path "$rel")"
    if ! jq -e 'type == "object"' "$file" >/dev/null 2>&1; then
      warn "$rel is not JSON; skipping Forgejo cache.dir merge."
      continue
    fi
    current="$(cat "$file")"
    dir_now="$(jq -r '.cache.dir // empty' <<<"$current")"
    if ! forgejo_cache_dir_is_ours "$dir_now"; then
      warn "Forgejo cache.dir is $dir_now in $rel; leaving it unchanged (expected $FORGEJO_CACHE_DIR)"
      continue
    fi
    merged="$(jq -c --arg dir "$FORGEJO_CACHE_DIR" '.cache.enabled = true | .cache.dir = $dir' <<<"$current")"
    if [[ "$(jq -c -S . <<<"$current")" == "$(jq -c -S . <<<"$merged")" ]]; then
      note "Forgejo $rel already has cache.dir=$FORGEJO_CACHE_DIR"
      continue
    fi
    if [[ "$DRY_RUN" == 1 ]]; then
      note "would set cache.enabled and cache.dir=$FORGEJO_CACHE_DIR in $rel"
      changed=0
      continue
    fi
    tmp="$(mktemp)"
    printf '%s\n' "$(jq . <<<"$merged")" >"$tmp"
    chmod --reference="$file" "$tmp" 2>/dev/null || chmod 0600 "$tmp"
    chown --reference="$file" "$tmp" 2>/dev/null || true
    mv -f "$tmp" "$file"
    note "set cache.dir=$FORGEJO_CACHE_DIR in $rel"
    changed=0
  done < <(forgejo_config_paths)
  return "$changed"
}

maybe_restart_forgejo() {
  local changed="$1"
  [[ "$changed" == 1 ]] || return 0
  forgejo_runner_present || return 0
  if [[ "${DOCKER_RESTART_FAILED:-0}" == 1 ]]; then
    warn "Forgejo cache.dir updated; forgejo-runner restart skipped because docker.service is not running."
    return 1
  fi
  if runner_job_is_running; then
    warn "Forgejo cache.dir updated; forgejo-runner restart skipped because a job is running."
    return 1
  fi
  if [[ "$DRY_RUN" == 1 ]]; then
    note "would restart forgejo-runner.service so cache.dir takes effect"
    return 0
  fi
  if limits_systemctl restart forgejo-runner.service; then
    note "restarted forgejo-runner.service"
    return 0
  fi
  warn "Could not restart forgejo-runner.service; cache.dir applies on the next restart."
  return 1
}

ensure_forgejo_cache_dir() {
  local dir user
  dir="$(limits_path "$FORGEJO_CACHE_DIR")"
  user="$(limits_runner_user)"
  if [[ "$DRY_RUN" == 1 ]]; then
    note "would ensure $FORGEJO_CACHE_DIR exists"
    return 0
  fi
  if [[ -n "${APPLY_DOCKER_LIMITS_ROOT:-}" ]]; then
    install -d -m 0755 "$dir"
    return 0
  fi
  if id "$user" >/dev/null 2>&1; then
    install -d -o "$user" -g "$(id -gn "$user")" -m 0755 "$dir"
  else
    install -d -m 0755 "$dir"
  fi
}

# ---------------------------------------------------------------------------
# One-host / one-guest apply
# ---------------------------------------------------------------------------
apply_docker_limits_on_host() {
  local daemon_changed=1 hook_changed=1 cache_changed=1 provider="" user home
  local github_restarted=0
  DAEMON_JSON_PREV=""
  DOCKER_RESTART_FAILED=0
  provider="$(potato_provider || true)"
  if [[ -z "${APPLY_DOCKER_LIMITS_ROOT:-}" && -s "$(limits_path "$POTATO_STATE")" ]] \
     && command -v jq >/dev/null 2>&1; then
    user="$(jq -r '.user // empty' "$(limits_path "$POTATO_STATE")" 2>/dev/null || true)"
    if [[ -n "$user" ]]; then
      home="$(getent passwd "$user" | cut -d: -f6 || true)"
      [[ -n "$home" ]] && FORGEJO_CACHE_DIR="${home}/.cache/actcache"
    fi
  fi

  log "Applying Docker / runner disk limits (dry-run=$DRY_RUN)"
  resolve_build_cache_limit
  install_job_cleanup
  if merge_daemon_json; then
    daemon_changed=0
  fi
  maybe_restart_docker "$([[ $daemon_changed == 0 ]] && printf 1 || printf 0)" || true
  install_fstrim_timer
  install_idle_cleanup_units
  install_daily_cleanup

  if github_runner_present || [[ "$provider" == github ]]; then
    if merge_github_hook; then
      hook_changed=0
    fi
    if maybe_restart_github_runner "$([[ $hook_changed == 0 ]] && printf 1 || printf 0)"; then
      github_restarted=1
    fi
  else
    github_restarted=1
  fi

  if forgejo_runner_present || [[ "$provider" == forgejo ]]; then
    ensure_forgejo_cache_dir
    if merge_forgejo_cache_config; then
      cache_changed=0
    fi
    enable_idle_cleanup_timer
    maybe_restart_forgejo "$([[ $cache_changed == 0 ]] && printf 1 || printf 0)" || true
  fi

  if [[ "$github_restarted" == 1 ]]; then
    remove_legacy_job_cleanup
  elif [[ -e "$(limits_path "$LEGACY_JOB_CLEANUP_PATH")" ]]; then
    warn "leaving $LEGACY_JOB_CLEANUP_PATH until the GitHub runner restarts successfully"
  fi
}

write_guest_apply_script() {
  local dest="$1"
  {
    printf '#!/usr/bin/env bash\nset -Eeuo pipefail\n'
    printf 'DRY_RUN=0\n'
    # The guest expands these when it runs, not when this installer is generated.
    # shellcheck disable=SC2016
    printf 'INSTALL_DAILY_CLEANUP="${INSTALL_DAILY_CLEANUP:-1}"\n'
    # shellcheck disable=SC2016
    printf 'DAILY_CLEANUP_VOLUMES="${DAILY_CLEANUP_VOLUMES:-0}"\n'
    # The guest has no APPLY_DOCKER_LIMITS_ROOT and no SCRIPT_DIR.
    printf 'APPLY_DOCKER_LIMITS_ROOT=""\n'
    printf 'JOB_CLEANUP_PATH=%q\n' "$JOB_CLEANUP_PATH"
    printf 'LEGACY_JOB_CLEANUP_PATH=%q\n' "$LEGACY_JOB_CLEANUP_PATH"
    printf 'DAILY_CLEANUP_PATH=%q\n' "$DAILY_CLEANUP_PATH"
    printf 'GITHUB_RUNNER_DIR=%q\n' "$GITHUB_RUNNER_DIR"
    printf 'GITHUB_HOOK_KEY=%q\n' "$GITHUB_HOOK_KEY"
    printf 'FORGEJO_CACHE_DIR=%q\n' "$FORGEJO_CACHE_DIR"
    printf 'BUILDER_KEEP_STORAGE=%q\n' "$BUILDER_KEEP_STORAGE"
    printf 'DAEMON_KEEP_STORAGE=%q\n' "$DAEMON_KEEP_STORAGE"
    printf 'BUILD_CACHE_ENV=%q\n' "$BUILD_CACHE_ENV"
    printf 'LOG_MAX_SIZE=%q\n' "$LOG_MAX_SIZE"
    printf 'LOG_MAX_FILE=%q\n' "$LOG_MAX_FILE"
    printf 'POTATO_STATE=%q\n' "$POTATO_STATE"
    printf 'DAEMON_JSON_PREV=""\n'
    printf 'DOCKER_RESTART_FAILED=0\n'
    declare -f log warn note die \
      limits_path limits_systemctl limits_docker_busy limits_runner_user \
      runner_job_is_running github_runner_present forgejo_runner_present \
      potato_provider job_cleanup_body resolve_build_cache_limit install_job_cleanup \
      remove_legacy_job_cleanup validate_daemon_json_file restore_daemon_json \
      merge_daemon_json maybe_restart_docker install_fstrim_timer write_unit_file \
      install_idle_cleanup_units enable_idle_cleanup_timer install_daily_cleanup \
      upsert_env_key merge_github_hook maybe_restart_github_runner \
      forgejo_config_paths forgejo_cache_dir_is_ours merge_forgejo_cache_config \
      maybe_restart_forgejo ensure_forgejo_cache_dir apply_docker_limits_on_host
    printf 'apply_docker_limits_on_host\n'
  } >"$dest"
  chmod 0700 "$dest"
}

# ---------------------------------------------------------------------------
# Host targeting
# ---------------------------------------------------------------------------
owned_vm_role() {
  incus config get "$1" user.seele.role 2>/dev/null || true
}

assert_owned_runner_vm() {
  local vm="$1" role
  incus info "$vm" >/dev/null 2>&1 || die "Incus instance '$vm' does not exist."
  role="$(owned_vm_role "$vm")"
  case "$role" in
    runner-v1|github-runner-v1|forgejo-runner-v1) : ;;
    *) die "'$vm' is not marked as a runner owned by this repository (role: ${role:-none})." ;;
  esac
}

owned_runner_vms() {
  local vm role
  local -a instances=()
  command -v incus >/dev/null 2>&1 || return 0
  mapfile -t instances < <(incus list --format csv -c n 2>/dev/null)
  for vm in "${instances[@]}"; do
    [[ -n "$vm" ]] || continue
    role="$(owned_vm_role "$vm")"
    case "$role" in
      runner-v1|github-runner-v1|forgejo-runner-v1) printf '%s\n' "$vm" ;;
    esac
  done
}

refresh_daily_cleanup_temp() {
  local dest="$1"
  bash -c '
    set -Eeuo pipefail
    # shellcheck source=/dev/null
    source "$1"
    write_daily_cleanup_script "$2"
  ' bash "$SCRIPT_DIR/cleanup-runner-disks.sh" "$dest"
}

apply_to_vm() {
  local vm="$1" role state tmp
  assert_owned_runner_vm "$vm"
  role="$(owned_vm_role "$vm")"
  state="$(incus list "$vm" --format csv -c s 2>/dev/null | head -n1)"
  log "VM $vm ($role, $state)"
  if [[ "$state" != RUNNING ]]; then
    warn "Skipping '$vm': state is ${state:-unknown}; start it first."
    return 0
  fi
  if [[ "$DRY_RUN" == 1 ]]; then
    note "would install job-cleanup, merge daemon.json, enable fstrim.timer, refresh daily cleanup"
    case "$role" in
      forgejo-runner-v1) note "would enable runner-idle-cleanup.timer and set Forgejo cache.dir" ;;
      *) note "would set ACTIONS_RUNNER_HOOK_JOB_COMPLETED in /opt/actions-runner/.env" ;;
    esac
    return 0
  fi
  tmp="$(mktemp -d -t apply-docker-limits.XXXXXXXX)"
  write_guest_apply_script "$tmp/apply-docker-limits"
  if [[ "$INSTALL_DAILY_CLEANUP" == 1 ]]; then
    refresh_daily_cleanup_temp "$tmp/runner-daily-cleanup"
    incus file push "$tmp/runner-daily-cleanup" "$vm/root/runner-daily-cleanup" </dev/null
  fi
  incus file push "$tmp/apply-docker-limits" "$vm/root/apply-docker-limits" </dev/null
  incus exec "$vm" --env INSTALL_DAILY_CLEANUP="$INSTALL_DAILY_CLEANUP" \
    --env DAILY_CLEANUP_VOLUMES="$DAILY_CLEANUP_VOLUMES" \
    -- bash /root/apply-docker-limits </dev/null
  incus exec "$vm" -- rm -f /root/apply-docker-limits /root/runner-daily-cleanup </dev/null
  rm -rf -- "$tmp"
}

apply_to_all_incus() {
  local vm found=0
  local -a instances=()
  command -v incus >/dev/null 2>&1 || { warn "Incus is not installed; skipping VMs."; return 0; }
  incus admin waitready --timeout=60
  # Materialize the list first: apply_to_vm runs incus exec/file push, which
  # consume stdin and would silently skip remaining VMs from a `while read` pipe.
  mapfile -t instances < <(owned_runner_vms)
  for vm in "${instances[@]}"; do
    [[ -n "$vm" ]] || continue
    found=1
    apply_to_vm "$vm"
  done
  [[ "$found" == 1 ]] || warn "No provisioner-owned runner VMs were found in the current Incus project."
}

apply_local() {
  if [[ ! -s "$POTATO_STATE" ]] \
     && [[ ! -f "$GITHUB_RUNNER_DIR/.runner-fleet-managed" ]] \
     && [[ ! -f /etc/forgejo-runner/.runner-fleet-managed ]]; then
    warn "No managed potato runner found; local apply skipped."
    return 0
  fi
  log "Local potato runner"
  apply_docker_limits_on_host
}

parse_args() {
  MODE=all
  TARGET_VM=""
  DRY_RUN=1
  while (($#)); do
    case "$1" in
      --dry-run) DRY_RUN=1; shift ;;
      --apply) DRY_RUN=0; shift ;;
      --all) MODE=all; shift ;;
      --incus) MODE=incus; shift ;;
      --local) MODE=local; shift ;;
      --vm)
        (($# >= 2)) || die "--vm requires an instance name."
        MODE=vm; TARGET_VM="$2"; shift 2
        ;;
      --help|-h) usage; exit 0 ;;
      *) die "Unknown option: $1 (use --help)." ;;
    esac
  done
}

limits_main() {
  parse_args "$@"
  [[ $EUID -eq 0 ]] || die "Run this script as root (sudo)."
  [[ -z "$TARGET_VM" || "$TARGET_VM" =~ ^[A-Za-z0-9_.-]+$ ]] || die "Invalid VM name."
  [[ "$INSTALL_DAILY_CLEANUP" =~ ^[01]$ ]] || die "INSTALL_DAILY_CLEANUP must be 0 or 1."
  [[ "$DAILY_CLEANUP_VOLUMES" =~ ^[01]$ ]] || die "DAILY_CLEANUP_VOLUMES must be 0 or 1."
  mkdir -p /run/lock
  exec 9>"$LOCK_FILE"
  flock -n 9 || die "Another apply-docker-limits run is already active."

  if [[ "$DRY_RUN" == 1 ]]; then
    log "Dry run: no files will be written and no services will be restarted."
  fi
  case "$MODE" in
    all) apply_to_all_incus; apply_local ;;
    incus) apply_to_all_incus ;;
    vm)
      command -v incus >/dev/null 2>&1 || die "Incus is not installed."
      incus admin waitready --timeout=60
      apply_to_vm "$TARGET_VM"
      ;;
    local) apply_local ;;
  esac
  if [[ "$DRY_RUN" == 1 ]]; then
    log "✅ Dry run finished; nothing was changed."
  else
    log "✅ Docker / runner disk limits applied."
  fi
}

if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
  limits_main "$@"
fi
