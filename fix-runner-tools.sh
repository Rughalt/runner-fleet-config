#!/usr/bin/env bash
set -Eeuo pipefail
shopt -s inherit_errexit

# Repair runner tool caches and report host drift. Default is dry-run: print
# what would be deleted and change nothing until --apply is given.
#
# Never touches runner registration or credentials (.runner, .credentials*,
# config.sh state). Stray host Postgres is reported, never configured.

MODE=all
TARGET_VM=""
APPLY=0
readonly LOCK_FILE=/run/lock/runner-fleet-fix-tools.lock
readonly POTATO_STATE=/etc/runner-fleet-config/potato-runner.json

log()  { printf '\n🔧 [%s] %s\n' "$(date '+%F %T')" "$*"; }
warn() { printf '\n⚠️  WARNING: %s\n' "$*" >&2; }
die()  { printf '\n❌ ERROR: %s\n' "$*" >&2; exit 1; }

usage() {
  cat <<'EOF'
Usage:
  sudo ./fix-runner-tools.sh                 # dry-run all managed Incus VMs + potato
  sudo ./fix-runner-tools.sh --apply         # apply the deletions that dry-run prints
  sudo ./fix-runner-tools.sh --incus
  sudo ./fix-runner-tools.sh --vm NAME
  sudo ./fix-runner-tools.sh --local

Options:
  --apply     Perform deletions and install the fixed daily cleanup script.
              Without this flag the script only prints what it would delete.
  --incus     Incus runner VMs only.
  --vm NAME   One owned runner VM.
  --local     Direct potato runner only.
  --help      Show this help.

Dry-run is the default. The script never touches runner registration or
credentials. Host Postgres clusters are reported, never started, stopped, or
reconfigured. An active Runner.Worker skips deletions on that target.
EOF
}

parse_args() {
  MODE=all
  TARGET_VM=""
  APPLY=0
  while (($#)); do
    case "$1" in
      --all) MODE=all; shift ;;
      --incus) MODE=incus; shift ;;
      --local|--potato) MODE=local; shift ;;
      --vm)
        (($# >= 2)) || die "--vm requires an instance name."
        MODE=vm; TARGET_VM="$2"; shift 2
        ;;
      --apply) APPLY=1; shift ;;
      --dry-run) APPLY=0; shift ;;
      --help|-h) usage; exit 0 ;;
      *) die "Unknown option: $1 (use --help)." ;;
    esac
  done
}

require_privileges() {
  [[ $EUID -eq 0 ]] || die "Run this script as root (sudo)."
  [[ -z "$TARGET_VM" || "$TARGET_VM" =~ ^[A-Za-z0-9_.-]+$ ]] || die "Invalid VM name."
  mkdir -p /run/lock
  exec 9>"$LOCK_FILE"
  flock -n 9 || die "Another fix-runner-tools run is already in progress."
}

# ---------------------------------------------------------------------------
# Shared repair helpers. Emitted into the guest fixer and sourced on the host.
# ---------------------------------------------------------------------------
write_fix_helpers() {
  cat <<'HELPERS'
declare -a PENDING_DELETES=()
declare -A QUEUED_DELETES=()

reset_pending_deletes() {
  PENDING_DELETES=()
  QUEUED_DELETES=()
}

protected_path() {
  case "$1" in
    */.runner|*/.credentials|*/.credentials_rsaparams|*/.env|*/.path|*/.service)
      return 0
      ;;
  esac
  return 1
}

queue_delete() {
  local path="$1" reason="${2:-}"
  [[ -n "$path" ]] || return 0
  protected_path "$path" && return 0
  [[ -z "${QUEUED_DELETES[$path]:-}" ]] || return 0
  QUEUED_DELETES[$path]=1
  PENDING_DELETES+=("$path")
  if [[ -n "$reason" ]]; then
    printf 'would delete: %s (%s)\n' "$path" "$reason"
  else
    printf 'would delete: %s\n' "$path"
  fi
}

flush_deletes() {
  local path apply="${1:-0}"
  ((${#PENDING_DELETES[@]} > 0)) || return 0
  if [[ "$apply" != 1 ]]; then
    printf 'Dry-run: %s path(s) not deleted. Re-run with --apply to remove them.\n' \
      "${#PENDING_DELETES[@]}"
    return 0
  fi
  for path in "${PENDING_DELETES[@]}"; do
    protected_path "$path" && continue
    rm -rf -- "$path"
    printf 'deleted: %s\n' "$path"
  done
}

# Java_Temurin-Hotspot_jdk, node, go, flutter, ...
tool_arch_is_healthy() {
  local tool_name="$1" arch_dir="$2"
  [[ -d "$arch_dir" ]] || return 1
  case "$tool_name" in
    Java*|java|*jdk*|*JDK*|*Temurin*|*Hotspot*|*Zulu*|*Liberica*)
      [[ -x "$arch_dir/bin/java" ]] || return 1
      "$arch_dir/bin/java" -version >/dev/null 2>&1
      ;;
    node|Node)
      [[ -x "$arch_dir/bin/node" ]] || return 1
      "$arch_dir/bin/node" --version >/dev/null 2>&1
      ;;
    go|Go)
      [[ -x "$arch_dir/bin/go" ]] || return 1
      "$arch_dir/bin/go" version >/dev/null 2>&1
      ;;
    flutter|Flutter)
      [[ -x "$arch_dir/bin/flutter" ]] || return 1
      "$arch_dir/bin/flutter" --version >/dev/null 2>&1
      ;;
    *)
      find "$arch_dir" -mindepth 1 -print -quit 2>/dev/null | grep -q .
      ;;
  esac
}

queue_broken_arch() {
  local arch_dir="$1" marker="$2" tool_name="$3"
  queue_delete "$arch_dir" "broken ${tool_name} tree"
  [[ -n "$marker" && -e "$marker" ]] && queue_delete "$marker" "matching .complete marker"
}

# Walk a GitHub tool-cache root (_tool or /opt/hostedtoolcache). Layout is
# <name>/<version>/<arch>/ with a sibling <arch>.complete marker.
scan_one_tool_cache() {
  local root="$1" marker arch_dir tool_name java node go flutter
  [[ -d "$root" ]] || return 0
  printf 'Scanning tool cache: %s\n' "$root"

  while IFS= read -r -d '' marker; do
    arch_dir="${marker%.complete}"
    tool_name="$(basename -- "$(dirname -- "$(dirname -- "$marker")")")"
    if ! tool_arch_is_healthy "$tool_name" "$arch_dir"; then
      queue_broken_arch "$arch_dir" "$marker" "$tool_name"
    fi
  done < <(find "$root" -mindepth 3 -maxdepth 3 -type f -name '*.complete' -print0 2>/dev/null)

  while IFS= read -r -d '' java; do
    arch_dir="$(dirname -- "$(dirname -- "$java")")"
    tool_name="$(basename -- "$(dirname -- "$(dirname -- "$arch_dir")")")"
    if ! tool_arch_is_healthy "$tool_name" "$arch_dir"; then
      queue_broken_arch "$arch_dir" "${arch_dir}.complete" "$tool_name"
    fi
  done < <(find "$root" -type f -path '*/bin/java' -print0 2>/dev/null)

  while IFS= read -r -d '' node; do
    arch_dir="$(dirname -- "$(dirname -- "$node")")"
    if ! tool_arch_is_healthy node "$arch_dir"; then
      queue_broken_arch "$arch_dir" "${arch_dir}.complete" node
    fi
  done < <(find "$root" -type f -path '*/node/*/bin/node' -print0 2>/dev/null)

  while IFS= read -r -d '' go; do
    arch_dir="$(dirname -- "$(dirname -- "$go")")"
    if ! tool_arch_is_healthy go "$arch_dir"; then
      queue_broken_arch "$arch_dir" "${arch_dir}.complete" go
    fi
  done < <(find "$root" -type f -path '*/go/*/bin/go' -print0 2>/dev/null)

  while IFS= read -r -d '' flutter; do
    arch_dir="$(dirname -- "$(dirname -- "$flutter")")"
    if ! tool_arch_is_healthy flutter "$arch_dir"; then
      queue_broken_arch "$arch_dir" "${arch_dir}.complete" flutter
    fi
  done < <(find "$root" -type f -path '*/flutter/*/bin/flutter' -print0 2>/dev/null)
}

scan_android() {
  local home="${1:-/home/runner}"
  local cache="$home/.android/cache"
  local sdk="${ANDROID_SDK_ROOT:-$home/.android/sdk}"
  local pt="$sdk/platform-tools"
  local sdkmanager=""

  printf 'Scanning Android SDK under %s\n' "$home/.android"
  [[ -d "$cache" ]] && queue_delete "$cache" "Android SDK download cache"
  [[ -d "$sdk/.temp" ]] && queue_delete "$sdk/.temp" "Android SDK temp downloads"
  [[ -d "$sdk/cache" ]] && queue_delete "$sdk/cache" "Android SDK cache"

  if [[ -e "$pt" ]]; then
    if [[ ! -x "$pt/adb" ]] || ! "$pt/adb" version >/dev/null 2>&1; then
      queue_delete "$pt" "broken or half-installed Android platform-tools"
    fi
  fi

  if [[ -x "$sdk/cmdline-tools/latest/bin/sdkmanager" ]]; then
    sdkmanager="$sdk/cmdline-tools/latest/bin/sdkmanager"
  elif [[ -x "$sdk/cmdline-tools/bin/sdkmanager" ]]; then
    sdkmanager="$sdk/cmdline-tools/bin/sdkmanager"
  fi
  if [[ -n "$sdkmanager" ]]; then
    printf 'Installed Android SDK packages:\n'
    if id -u runner >/dev/null 2>&1; then
      runuser -u runner -- "$sdkmanager" --sdk_root="$sdk" --list_installed 2>/dev/null \
        || "$sdkmanager" --sdk_root="$sdk" --list_installed 2>/dev/null \
        || printf '   sdkmanager --list_installed failed (reported only).\n'
    else
      "$sdkmanager" --sdk_root="$sdk" --list_installed 2>/dev/null \
        || printf '   sdkmanager --list_installed failed (reported only).\n'
    fi
  fi
}

report_disk() {
  printf '\nDisk usage\n'
  df -hP / | awk 'NR==1 || NR==2'
}

report_postgres() {
  local clusters listeners
  printf '\nHost Postgres (report only; never started, stopped, or configured)\n'
  if command -v pg_lsclusters >/dev/null 2>&1; then
    clusters="$(pg_lsclusters 2>/dev/null || true)"
    if [[ -n "$clusters" ]]; then
      printf '%s\n' "$clusters"
      if printf '%s\n' "$clusters" | awk 'NR>1 && NF {found=1} END {exit found ? 0 : 1}'; then
        printf '⚠️  stray host Postgres cluster(s) detected. Remove them manually if unneeded.\n'
      fi
    else
      printf '   pg_lsclusters returned no clusters.\n'
    fi
  else
    printf '   pg_lsclusters not installed (no host postgresql-common package).\n'
  fi
  if command -v ss >/dev/null 2>&1; then
    listeners="$(ss -ltnp 2>/dev/null | grep -i postgres || true)"
    if [[ -n "$listeners" ]]; then
      printf '   postgres listeners:\n%s\n' "$listeners"
      printf '⚠️  a process named postgres is listening on TCP; treat it as a stray host cluster.\n'
    else
      printf '   no postgres listeners on TCP.\n'
    fi
  fi
}

report_drift() {
  local val
  printf '\nHost drift (report only)\n'
  val="$(sysctl -n kernel.apparmor_restrict_unprivileged_userns 2>/dev/null || echo n/a)"
  printf '   kernel.apparmor_restrict_unprivileged_userns=%s\n' "$val"
  if getent passwd sumomo >/dev/null 2>&1; then
    printf '⚠️  stray system user: sumomo\n'
  fi
  if command -v update-alternatives >/dev/null 2>&1; then
    if update-alternatives --list php >/dev/null 2>&1; then
      printf '   php alternatives:\n'
      update-alternatives --list php 2>/dev/null | sed 's/^/      /'
    else
      printf '   no php alternatives installed.\n'
    fi
  fi
  if command -v ip >/dev/null 2>&1; then
    ip -br addr show 2>/dev/null | grep -E '^dummy' | sed 's/^/   dummy iface: /' || true
  fi
}

report_old_containers() {
  local now id created epoch name
  printf '\nDocker containers older than 24h (they block daily cleanup)\n'
  if ! command -v docker >/dev/null 2>&1 || ! docker info >/dev/null 2>&1; then
    printf '   Docker is not usable on this host.\n'
    return 0
  fi
  now="$(date +%s)"
  local found=0
  while IFS= read -r id; do
    [[ -n "$id" ]] || continue
    created="$(docker inspect -f '{{.Created}}' "$id" 2>/dev/null || true)"
    name="$(docker inspect -f '{{.Name}}' "$id" 2>/dev/null || true)"
    epoch="$(date -d "$created" +%s 2>/dev/null || echo 0)"
    if ((epoch > 0 && now - epoch > 86400)); then
      printf '   %s %s created %s\n' "$id" "$name" "$created"
      found=1
    fi
  done < <(docker ps -q 2>/dev/null || true)
  [[ "$found" == 1 ]] || printf '   none.\n'
}

job_is_active() {
  pgrep -u runner -f 'Runner.Worker' >/dev/null 2>&1
}

ensure_hosted_tool_cache_dir() {
  install -d -o runner -g runner -m 0755 /opt/hostedtoolcache 2>/dev/null \
    || install -d -m 0755 /opt/hostedtoolcache
}

install_tool_cache_dropin() {
  local service conf
  [[ -s /opt/actions-runner/.service ]] || return 0
  service="$(cat /opt/actions-runner/.service)"
  [[ -n "$service" ]] || return 0
  ensure_hosted_tool_cache_dir
  install -d -m 0755 "/etc/systemd/system/${service}.d"
  conf="/etc/systemd/system/${service}.d/tool-cache.conf"
  printf '%s\n' '[Service]' 'Environment=RUNNER_TOOL_CACHE=/opt/hostedtoolcache' >"$conf"
  systemctl daemon-reload
  printf 'Installed %s (restart the runner service to pick up RUNNER_TOOL_CACHE).\n' "$conf"
}

# Keep in sync with the daily cleanup baked by provision-seele-runners.sh.
write_daily_cleanup_script() {
  local destination="$1"
  cat >"$destination" <<'CLEANUP'
#!/usr/bin/env bash
set -Eeuo pipefail
exec 9>/run/runner-daily-cleanup.lock
flock -n 9 || exit 0

if pgrep -u runner -f 'Runner.Worker' >/dev/null 2>&1 \
   || docker ps -q | grep -q .; then
  exit 0
fi

docker container prune -f --filter 'until=24h'
docker network prune -f --filter 'until=24h'
docker image prune -af --filter 'until=168h'
docker builder prune -af --filter 'until=24h' --keep-storage 2GB \
  || docker builder prune -af --filter 'until=24h'
if [[ "${DAILY_CLEANUP_VOLUMES:-0}" == 1 ]]; then
  docker volume prune -af || docker volume prune -f
fi

workspace_is_stale() {
  local dir="$1" age_days="$2"
  [[ -d "$dir" ]] || return 1
  find "$dir" -xdev -type f -newermt "-${age_days} days" -print -quit 2>/dev/null \
    | grep -q . && return 1
  return 0
}

clean_workspaces() {
  local root="$1" age_days="$2" dir name
  [[ -d "$root" ]] || return 0
  while IFS= read -r -d '' dir; do
    name="$(basename -- "$dir")"
    case "$name" in
      _actions|_tool|_temp) continue ;;
    esac
    if workspace_is_stale "$dir" "$age_days"; then
      rm -rf -- "$dir"
    fi
  done < <(find "$root" -mindepth 1 -maxdepth 1 -type d -print0)
}

clean_temp() {
  local root="$1" age_days="$2" dir old_dirs
  [[ -d "$root" ]] || return 0
  old_dirs="$(mktemp)"
  find "$root" -depth -mindepth 1 -type d -mtime "+${age_days}" -print >"$old_dirs" 2>/dev/null || true
  find "$root" -mindepth 1 -mtime "+${age_days}" \( -type f -o -type l \) -delete 2>/dev/null || true
  while IFS= read -r dir; do
    [[ -d "$dir" ]] || continue
    rmdir -- "$dir" 2>/dev/null || true
  done <"$old_dirs"
  rm -f -- "$old_dirs"
}

cache_version_is_stale() {
  local dir="$1" age_days="$2"
  [[ -d "$dir" ]] || return 1
  if [[ -e "$dir/.last-used" ]]; then
    find "$dir/.last-used" -newermt "-${age_days} days" -print -quit 2>/dev/null \
      | grep -q . && return 1
    return 0
  fi
  find "$dir" -maxdepth 0 -newermt "-${age_days} days" -print -quit 2>/dev/null \
    | grep -q . && return 1
  return 0
}

remove_cache_version() {
  local dir="$1"
  rm -rf -- "$dir"
  rm -f -- "${dir}.complete"
}

clean_cache_versions() {
  local base="$1" age_days="$2" pkg dir newest pkg_depth=1
  [[ -d "$base" ]] || return 0
  case "$(basename -- "$base")" in
    _actions) pkg_depth=2 ;;
  esac
  while IFS= read -r -d '' pkg; do
    local -a versions=()
    while IFS= read -r -d '' dir; do
      versions+=("$dir")
    done < <(find "$pkg" -mindepth 1 -maxdepth 1 -type d -print0)
    ((${#versions[@]} > 0)) || continue
    newest="${versions[0]}"
    for dir in "${versions[@]}"; do
      if [[ "$dir" -nt "$newest" ]]; then
        newest="$dir"
      fi
    done
    for dir in "${versions[@]}"; do
      if [[ "$dir" != "$newest" ]] && cache_version_is_stale "$dir" "$age_days"; then
        remove_cache_version "$dir"
      fi
    done
  done < <(find "$base" -mindepth "$pkg_depth" -maxdepth "$pkg_depth" -type d -print0)
}

for root in /opt/actions-runner/_work /home/runner/work; do
  clean_workspaces "$root" 1
  clean_temp "${root}/_temp" 1
  clean_cache_versions "${root}/_actions" 30
  clean_cache_versions "${root}/_tool" 30
done
clean_cache_versions /opt/hostedtoolcache 30

if [[ -d /opt/actions-runner/_diag ]]; then
  find /opt/actions-runner/_diag -mindepth 1 -maxdepth 1 -type f -mtime +7 -delete
  find /opt/actions-runner/_diag -mindepth 1 -maxdepth 1 -type d -empty -delete
fi

if command -v go >/dev/null 2>&1; then
  runuser -u runner -- go clean -cache -testcache || true
fi

apt-get clean
journalctl --vacuum-time=7d >/dev/null
CLEANUP
  chmod 0755 "$destination"
}

install_fixed_daily_cleanup() {
  [[ -e /usr/local/sbin/runner-daily-cleanup ]] || return 0
  write_daily_cleanup_script /usr/local/sbin/runner-daily-cleanup
  printf 'Installed fixed /usr/local/sbin/runner-daily-cleanup\n'
}

run_repairs() {
  local apply="$1" user_home="${2:-/home/runner}" skip_deletes=0
  reset_pending_deletes
  report_disk

  if job_is_active; then
    warn "Runner.Worker is active; deletions are skipped on this target."
    skip_deletes=1
  fi

  scan_one_tool_cache /opt/actions-runner/_work/_tool
  scan_one_tool_cache /opt/hostedtoolcache
  scan_one_tool_cache "${user_home}/work/_tool"
  scan_android "$user_home"
  report_postgres
  report_drift
  report_old_containers

  if [[ "$skip_deletes" == 1 ]]; then
    printf 'Active job: %s path(s) would be deleted after the job finishes.\n' \
      "${#PENDING_DELETES[@]}"
    return 0
  fi
  flush_deletes "$apply"

  if [[ "$apply" == 1 ]]; then
    install_fixed_daily_cleanup
    install_tool_cache_dropin
  fi
}
HELPERS
}

# shellcheck source=/dev/null
source <(write_fix_helpers)

write_guest_fixer() {
  local destination="$1"
  {
    printf '#!/usr/bin/env bash\nset -Eeuo pipefail\n'
    write_fix_helpers
    cat <<'GUEST'
apply="${1:-0}"
user_home="$(getent passwd runner | cut -d: -f6)"
user_home="${user_home:-/home/runner}"
run_repairs "$apply" "$user_home"
GUEST
  } >"$destination"
  chmod 0700 "$destination"
}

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

vm_state() {
  incus list "$1" --format csv -c s 2>/dev/null | head -n1
}

discover_owned_runner_vms() {
  local vm role
  local -a instances=()
  command -v incus >/dev/null 2>&1 || return 0
  mapfile -t instances < <(incus list --format csv -c n)
  for vm in "${instances[@]}"; do
    [[ -n "$vm" ]] || continue
    role="$(owned_vm_role "$vm")"
    case "$role" in
      runner-v1|github-runner-v1|forgejo-runner-v1) printf '%s\n' "$vm" ;;
    esac
  done
}

fix_vm() {
  local vm="$1" state fixer
  assert_owned_runner_vm "$vm"
  state="$(vm_state "$vm")"
  if [[ "$state" != RUNNING ]]; then
    warn "Skipping '$vm': state is ${state:-unknown}."
    return
  fi
  log "Target VM: $vm"
  fixer="$(mktemp -t runner-guest-fix.XXXXXXXX)"
  write_guest_fixer "$fixer"
  if ! incus file push "$fixer" "$vm/run/runner-fix-tools"; then
    rm -f -- "$fixer"
    warn "Could not upload the fixer to '$vm'."
    return
  fi
  rm -f -- "$fixer"
  incus exec "$vm" -- bash /run/runner-fix-tools "$APPLY"
  incus exec "$vm" -- rm -f /run/runner-fix-tools >/dev/null 2>&1 || true
}

fix_all_incus() {
  command -v incus >/dev/null 2>&1 || { warn "Incus is not installed; no runner VMs to fix."; return; }
  incus admin waitready --timeout=60
  local vm found=0
  local -a instances=()
  mapfile -t instances < <(discover_owned_runner_vms)
  for vm in "${instances[@]}"; do
    [[ -n "$vm" ]] || continue
    found=1
    fix_vm "$vm"
  done
  [[ "$found" == 1 ]] || warn "No provisioner-owned runner VMs were found in the current Incus project."
}

fix_local() {
  if [[ ! -s "$POTATO_STATE" ]]; then
    warn "No direct potato runner state found at $POTATO_STATE; local repair skipped."
    return
  fi
  command -v jq >/dev/null || die "jq is required to inspect the managed potato state."
  local name user home
  name="$(jq -er '.name' "$POTATO_STATE")"
  user="$(jq -er '.user' "$POTATO_STATE")"
  home="$(getent passwd "$user" | cut -d: -f6)"
  log "Target local runner: $name"
  run_repairs "$APPLY" "${home:-/home/runner}"
}

main() {
  parse_args "$@"
  require_privileges

  case "$MODE" in
    all) fix_all_incus; fix_local ;;
    incus) fix_all_incus ;;
    vm)
      command -v incus >/dev/null 2>&1 || die "Incus is not installed."
      incus admin waitready --timeout=60
      fix_vm "$TARGET_VM"
      ;;
    local) fix_local ;;
  esac
  if [[ "$APPLY" == 1 ]]; then
    log "✅ Runner tool repair finished."
  else
    log "✅ Dry-run finished. Nothing was deleted. Pass --apply to perform the deletions above."
  fi
}

if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
  main "$@"
fi
