#!/usr/bin/env bash
set -Eeuo pipefail
shopt -s inherit_errexit

# Repair cached runner tools and report host drift. Default is dry-run.
# Never touches runner registration or credentials. Never starts, stops, or
# configures a host Postgres cluster.

MODE=all
TARGET_VM=""
APPLY=0
readonly LOCK_FILE=/run/lock/runner-fleet-fix-tools.lock
readonly POTATO_STATE=/etc/runner-fleet-config/potato-runner.json
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
readonly SCRIPT_DIR

log()  { printf '\n🔧 [%s] %s\n' "$(date '+%F %T')" "$*"; }
warn() { printf '\n⚠️  WARNING: %s\n' "$*" >&2; }
die()  { printf '\n❌ ERROR: %s\n' "$*" >&2; exit 1; }

usage() {
  cat <<'EOF'
Usage:
  sudo ./fix-runner-tools.sh                 # report all targets (dry-run)
  sudo ./fix-runner-tools.sh --apply         # apply safe repairs
  sudo ./fix-runner-tools.sh --vm NAME
  sudo ./fix-runner-tools.sh --incus
  sudo ./fix-runner-tools.sh --local

Default is dry-run: print what would be deleted. Pass --apply to remove
broken tool-cache version directories together with their .complete markers,
clear the Android SDK download cache, and remove broken platform-tools.

Never touches runner registration or credentials. Host Postgres clusters are
detected and reported (pg_lsclusters, ss -ltnp) and are never configured,
started, or stopped. Removing a stray cluster is a manual step.

Options:
  --apply     Perform the deletions and drop-in repairs listed in the report.
  --dry-run   Explicit dry-run (the default).
  --vm NAME   One owned Incus runner VM.
  --incus     Every owned running runner VM.
  --local     Direct potato runner only.
  --help      Show this help.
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
# Shared repair helpers. Sourced on the host for tests and emitted into the
# guest script so Incus VMs and the potato use the same rules.
# ---------------------------------------------------------------------------
write_fix_helpers() {
  cat <<'HELPERS'
is_protected_path() {
  local path="$1"
  case "$path" in
    */.runner|*/.runner_migrated|*/.credentials|*/.credentials_rsaparams|\
    */.credentials_migrated|*/potato-runner.json|*/runner-config.yml|\
    */.service|*/.env|*/.path)
      return 0
      ;;
  esac
  return 1
}

plan_rm() {
  local path="$1"
  is_protected_path "$path" && { printf '⚠️  refusing to touch protected path %s\n' "$path" >&2; return 1; }
  if [[ "${APPLY:-0}" == 1 ]]; then
    printf 'removing %s\n' "$path"
    rm -rf -- "$path"
  else
    printf 'dry-run: would remove %s\n' "$path"
  fi
}

pkg_kind() {
  local name
  name="$(basename -- "$1")"
  case "$name" in
    Java*|java*|*jdk*|*JDK*|Temurin*|temurin*) printf 'java\n' ;;
    node|Node) printf 'node\n' ;;
    go|Go) printf 'go\n' ;;
    flutter|Flutter) printf 'flutter\n' ;;
    *) printf '\n' ;;
  esac
}

tool_bin_name() {
  case "$1" in
    java) printf 'java\n' ;;
    node) printf 'node\n' ;;
    go) printf 'go\n' ;;
    flutter) printf 'flutter\n' ;;
    *) printf '\n' ;;
  esac
}

tool_check() {
  local kind="$1" bin="$2"
  case "$kind" in
    java) timeout 20 "$bin" -version ;;
    node) timeout 20 "$bin" --version ;;
    go) timeout 20 "$bin" version ;;
    flutter)
      # Run as the tree's owner: as root, flutter's own git calls hit the
      # "dubious ownership" check (a healthy tree would look broken) and it
      # could leave root-owned files in the runner's cache.
      local owner
      owner="$(stat -c %U -- "$bin" 2>/dev/null || true)"
      if [[ "$EUID" == 0 && -n "$owner" && "$owner" != root ]]; then
        (cd /tmp && runuser -u "$owner" -- timeout 20 "$bin" --version)
      else
        timeout 20 "$bin" --version
      fi
      ;;
    *) return 1 ;;
  esac
}

# Remove a broken version directory together with every .complete/.completed
# marker that belongs to it. Callers pass the version directory.
remove_broken_version() {
  local ver="$1" marker
  plan_rm "$ver" || return 1
  for marker in "$ver"/*.complete "$ver"/*.completed "${ver}.complete" "${ver}.completed"; do
    [[ -e "$marker" ]] || continue
    plan_rm "$marker" || true
  done
}

# Validate one version directory. Returns 0 when the tree should be removed.
# Binaries are found at $ver/bin/<tool> (subosito/flutter-action) and
# $ver/<arch>/bin/<tool> (setup-java / setup-node).
version_is_broken() {
  local ver="$1" kind="$2" bin name found=0 broken=0 marker arch
  name="$(tool_bin_name "$kind")"
  [[ -n "$name" ]] || return 1
  while IFS= read -r -d '' bin; do
    found=1
    if ! tool_check "$kind" "$bin" >/dev/null 2>&1; then
      broken=1
    fi
  done < <(find "$ver" -mindepth 2 -maxdepth 3 -type f -path "*/bin/${name}" -print0 2>/dev/null)
  for marker in "$ver"/*.complete; do
    [[ -e "$marker" ]] || continue
    arch="${marker%.complete}"
    if [[ ! -d "$arch" ]]; then
      broken=1
    fi
  done
  if [[ "$found" == 0 ]]; then
    broken=1
  fi
  [[ "$broken" == 1 ]]
}

validate_tool_caches() {
  local root pkg ver kind
  local -a roots=()
  if (($# > 0)); then
    roots=("$@")
  else
    roots=(/opt/hostedtoolcache /opt/actions-runner/_work/_tool /home/runner/work/_tool)
  fi
  for root in "${roots[@]}"; do
    [[ -d "$root" ]] || continue
    printf 'tool cache: %s\n' "$root"
    for pkg in "$root"/*; do
      [[ -d "$pkg" ]] || continue
      kind="$(pkg_kind "$pkg")"
      [[ -n "$kind" ]] || continue
      for ver in "$pkg"/*; do
        [[ -d "$ver" ]] || continue
        if version_is_broken "$ver" "$kind"; then
          printf 'broken %s tree: %s\n' "$kind" "$ver"
          remove_broken_version "$ver"
        else
          printf 'ok %s tree: %s\n' "$kind" "$ver"
        fi
      done
    done
  done
}

report_disk() {
  local total used free pct
  read -r total used free pct < <(df -hP / | awk 'NR==2 {print $2, $3, $4, $5}')
  printf 'root disk: %s/%s used (%s), %s free\n' "$used" "$total" "$pct" "$free"
  pct="${pct%%%}"
  if [[ "$pct" =~ ^[0-9]+$ ]] && ((pct >= 80)); then
    printf '⚠️  root filesystem is %s%% full\n' "$pct"
  fi
  free_k="$(df -Pk / | awk 'NR==2 {print $4}')"
  if [[ "$free_k" =~ ^[0-9]+$ ]] && ((free_k < 2097152)); then
    printf '⚠️  less than 2 GiB free on /\n'
  fi
}

android_sdk_roots() {
  local home="${FIX_RUNNER_HOME:-/home/runner}"
  printf '%s\n' "${FIX_ANDROID_SDK:-$home/.android/sdk}" /opt/android-sdk
}

clear_android_bits() {
  local home="${FIX_RUNNER_HOME:-/home/runner}" sdk pt cache adb
  cache="$home/.android/cache"
  if [[ -d "$cache" ]]; then
    printf 'Android download cache: %s\n' "$cache"
    plan_rm "$cache"
  fi
  if [[ -d "$home/.android" ]]; then
    find "$home/.android" -maxdepth 1 -type f \( -name '*.zip' -o -name '*.tmp' \) -print \
      | while IFS= read -r zip; do
          [[ -n "$zip" ]] || continue
          printf 'Android leftover download: %s\n' "$zip"
          plan_rm "$zip"
        done
  fi
  while IFS= read -r sdk; do
    [[ -d "$sdk" ]] || continue
    if [[ -d "$sdk/.temp" ]]; then
      plan_rm "$sdk/.temp"
    fi
    pt="$sdk/platform-tools"
    [[ -d "$pt" ]] || continue
    adb="$pt/adb"
    if [[ ! -x "$adb" ]] || ! "$adb" version >/dev/null 2>&1; then
      printf 'broken Android platform-tools: %s\n' "$pt"
      plan_rm "$pt"
    else
      printf 'ok Android platform-tools: %s\n' "$pt"
    fi
  done < <(android_sdk_roots)
}

# Report only. Never apt-get, systemctl, pg_ctl, or edit pg_hba.conf.
report_postgres() {
  local clusters listeners
  printf 'Postgres (report only; never started, stopped, or configured)\n'
  if command -v pg_lsclusters >/dev/null 2>&1; then
    clusters="$(pg_lsclusters 2>/dev/null || true)"
    if [[ -n "$clusters" ]]; then
      printf '%s\n' "$clusters"
      if printf '%s\n' "$clusters" | awk 'NR>1 && NF {found=1} END {exit found ? 0 : 1}'; then
        printf '⚠️  stray host Postgres cluster(s) detected. Removal is a manual step.\n'
      fi
    else
      printf 'pg_lsclusters: no clusters\n'
    fi
  else
    printf 'pg_lsclusters not installed (host Postgres package is absent)\n'
  fi
  listeners="$(ss -ltnp 2>/dev/null | grep -i postgres || true)"
  if [[ -n "$listeners" ]]; then
    printf '%s\n' "$listeners"
    printf '⚠️  a process named postgres is listening on TCP. Report only.\n'
  else
    printf 'ss: no postgres TCP listeners\n'
  fi
}

report_host_drift() {
  local value extra
  printf 'Host drift (report only)\n'
  value="$(sysctl -n kernel.apparmor_restrict_unprivileged_userns 2>/dev/null || true)"
  if [[ -n "$value" ]]; then
    printf 'kernel.apparmor_restrict_unprivileged_userns=%s\n' "$value"
  fi
  extra="$(ip -br addr show 2>/dev/null | awk '$1 ~ /dummy/ {print}' || true)"
  if [[ -n "$extra" ]]; then
    printf 'dummy interfaces:\n%s\n' "$extra"
  fi
  if getent passwd sumomo >/dev/null 2>&1; then
    printf '⚠️  stray system user: sumomo\n'
  fi
  if command -v update-alternatives >/dev/null 2>&1; then
    update-alternatives --list php 2>/dev/null | sed 's/^/php alternative: /' || true
  fi
  if command -v docker >/dev/null 2>&1 && docker info >/dev/null 2>&1; then
    docker ps --format '{{.ID}} {{.Names}} {{.Status}} {{.RunningFor}}' 2>/dev/null \
      | awk 'BEGIN {shown=0} /days|weeks|months/ {
          if ($0 ~ /[2-9][0-9] hours|[0-9]+ days|[0-9]+ weeks|[0-9]+ months/) {
            if (!shown) { print "containers older than ~24h (they block daily cleanup):"; shown=1 }
            print
          }
        }' || true
  fi
}

# Prepend missing colon-separated entries to the runner .path file.
# runsvc.sh does `export PATH=$(cat .path)`, which overrides systemd PATH.
prepend_runner_path_entries() {
  local path_file="$1"
  shift
  local owner="${FIX_CACHE_OWNER:-${RUNNER_USER:-runner}}"
  local current="" entry tmp new prefix already m
  local -a missing=()
  [[ -n "$path_file" ]] || return 0
  if [[ -f "$path_file" ]]; then
    current="$(tr -d '\n\r' <"$path_file")"
  fi
  for entry in "$@"; do
    [[ -n "$entry" ]] || continue
    already=0
    case ":${current}:" in
      *":${entry}:"*) already=1 ;;
    esac
    if [[ "$already" == 0 && ${#missing[@]} -gt 0 ]]; then
      for m in "${missing[@]}"; do
        [[ "$m" == "$entry" ]] && already=1
      done
    fi
    [[ "$already" == 0 ]] || continue
    missing+=("$entry")
  done
  ((${#missing[@]} > 0)) || return 0
  prefix="$(IFS=:; printf '%s' "${missing[*]}")"
  if [[ -n "$current" ]]; then
    new="${prefix}:${current}"
  else
    new="$prefix"
  fi
  install -d -m 0755 "$(dirname -- "$path_file")"
  tmp="$(mktemp "${path_file}.XXXXXX")"
  printf '%s\n' "$new" >"$tmp"
  if [[ -f "$path_file" ]]; then
    chmod --reference="$path_file" "$tmp" 2>/dev/null || chmod 0644 "$tmp"
  else
    chmod 0644 "$tmp"
  fi
  mv -f "$tmp" "$path_file"
  chown "$owner:$owner" "$path_file" 2>/dev/null || true
  printf 'updated %s with toolchain PATH entries\n' "$path_file"
}

# Write the runner systemd drop-in: RUNNER_TOOL_CACHE, and on a flutter
# host also JAVA_HOME / ANDROID_HOME / ANDROID_SDK_ROOT. Job PATH comes from
# .path (runsvc.sh), not from systemd. Tests may override paths via FIX_*.
write_runner_env_dropin() {
  local service="${1:-}"
  local systemd_root="${FIX_SYSTEMD_ROOT:-/etc/systemd/system}"
  local cache_dir="${FIX_TOOL_CACHE:-/opt/hostedtoolcache}"
  local flutter_dir="${FIX_FLUTTER_ROOT:-/opt/flutter}"
  local sdk_dir="${FIX_ANDROID_SDK_ROOT:-/opt/android-sdk}"
  local path_file="${FIX_RUNNER_PATH:-/opt/actions-runner/.path}"
  local cache_owner="${FIX_CACHE_OWNER:-${RUNNER_USER:-runner}}"
  local java_home="${FIX_JAVA_HOME:-}" conf
  local -a path_entries=()
  [[ -n "$service" ]] || service="$(cat /opt/actions-runner/.service 2>/dev/null || true)"
  [[ -n "$service" ]] || return 0
  if [[ -z "$java_home" ]]; then
    if [[ -x /usr/lib/jvm/java-17-openjdk-amd64/bin/java ]]; then
      java_home=/usr/lib/jvm/java-17-openjdk-amd64
    elif [[ -x /usr/lib/jvm/java-17-openjdk-arm64/bin/java ]]; then
      java_home=/usr/lib/jvm/java-17-openjdk-arm64
    fi
  fi
  if [[ -d "$flutter_dir" ]]; then
    path_entries+=("${flutter_dir}/bin")
  fi
  if [[ -d "$sdk_dir" ]]; then
    path_entries+=("${sdk_dir}/cmdline-tools/latest/bin" "${sdk_dir}/platform-tools")
  fi
  if [[ "${APPLY:-0}" != 1 ]]; then
    printf 'dry-run: would write runner env drop-in for %s\n' "$service"
    if ((${#path_entries[@]} > 0)); then
      printf 'dry-run: would prepend toolchain dirs to %s\n' "$path_file"
    fi
    return 0
  fi
  install -d -o "$cache_owner" -g "$cache_owner" -m 0755 "$cache_dir" 2>/dev/null \
    || install -d -m 0755 "$cache_dir"
  install -d -m 0755 "${systemd_root}/${service}.d"
  conf="${systemd_root}/${service}.d/tool-cache.conf"
  {
    printf '[Service]\n'
    printf 'Environment=RUNNER_TOOL_CACHE=%s\n' "$cache_dir"
    if [[ -n "$java_home" ]]; then
      printf 'Environment=JAVA_HOME=%s\n' "$java_home"
    fi
    if [[ -d "$sdk_dir" ]]; then
      printf 'Environment=ANDROID_HOME=%s\n' "$sdk_dir"
      printf 'Environment=ANDROID_SDK_ROOT=%s\n' "$sdk_dir"
    fi
  } >"$conf"
  if ((${#path_entries[@]} > 0)); then
    prepend_runner_path_entries "$path_file" "${path_entries[@]}"
  fi
  if [[ -z "${FIX_SYSTEMD_ROOT:-}" ]]; then
    systemctl daemon-reload
  fi
  printf 'wrote systemd drop-in %s\n' "$conf"
  printf 'restart the runner to apply the drop-in (daemon-reload does not restart a running service)\n'
}

run_fix_on_host() {
  report_disk
  validate_tool_caches
  clear_android_bits
  report_postgres
  report_host_drift
  write_runner_env_dropin
}
HELPERS
}

# shellcheck source=/dev/null
source <(write_fix_helpers)

# Self-contained script that applies the runner env drop-in. Provisioners
# push this into a guest (or run it on the potato) so there is one helper
# body rather than a copy per call site.
write_apply_runner_env_script() {
  local dest="$1"
  {
    printf '#!/usr/bin/env bash\nset -Eeuo pipefail\nAPPLY=1\n'
    write_fix_helpers
    cat <<'TAIL'
write_runner_env_dropin "${1:-}"
TAIL
  } >"$dest"
  chmod 0700 "$dest"
}

write_guest_fixer() {
  local destination="$1"
  {
    # The guest reads APPLY from argv; the quoted $1 is written into that script.
    # shellcheck disable=SC2016
    printf '#!/usr/bin/env bash\nset -Eeuo pipefail\nAPPLY="$1"\n'
    write_fix_helpers
    cat <<'GUEST'
if pgrep -u runner -f 'Runner.Worker' >/dev/null 2>&1; then
  printf '⚠️  Runner.Worker is active; reporting only, skipping repairs.\n'
  APPLY=0
fi
run_fix_on_host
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

install_daily_cleanup_on_vm() {
  local vm="$1" tmp
  tmp="$(mktemp -t runner-daily-cleanup.XXXXXXXX)"
  # Generate the canonical timer script from cleanup-runner-disks.sh so the
  # cache-pruning fix is pushed onto existing VMs without rebuilding golden.
  bash -c '
    set -Eeuo pipefail
    # shellcheck source=/dev/null
    source "$1"
    write_daily_cleanup_script "$2"
  ' bash "$SCRIPT_DIR/cleanup-runner-disks.sh" "$tmp"
  if incus file push "$tmp" "$vm/usr/local/sbin/runner-daily-cleanup"; then
    incus exec "$vm" -- chmod 0755 /usr/local/sbin/runner-daily-cleanup
    log "Installed corrected /usr/local/sbin/runner-daily-cleanup on $vm"
  else
    warn "Could not push daily cleanup onto '$vm'."
  fi
  rm -f -- "$tmp"
}

fix_vm() {
  local vm="$1" state fixer stream
  assert_owned_runner_vm "$vm"
  state="$(vm_state "$vm")"
  if [[ "$state" != RUNNING ]]; then
    warn "Skipping '$vm': state is ${state:-unknown}."
    return
  fi
  log "Target VM: $vm (apply=$APPLY)"
  fixer="$(mktemp -t runner-guest-fix.XXXXXXXX)"
  write_guest_fixer "$fixer"
  if ! incus file push "$fixer" "$vm/run/runner-fix-tools"; then
    rm -f -- "$fixer"
    warn "Could not upload the fixer to '$vm'."
    return
  fi
  rm -f -- "$fixer"
  stream="$(incus exec "$vm" -- bash /run/runner-fix-tools "$APPLY" || true)"
  incus exec "$vm" -- rm -f /run/runner-fix-tools >/dev/null 2>&1 || true
  printf '%s\n' "$stream"
  if [[ "$APPLY" == 1 ]]; then
    install_daily_cleanup_on_vm "$vm"
  else
    log "dry-run: would install corrected /usr/local/sbin/runner-daily-cleanup on $vm"
  fi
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
  local user home
  user="$(jq -er '.user' "$POTATO_STATE")"
  home="$(getent passwd "$user" | cut -d: -f6)"
  export FIX_RUNNER_HOME="${home:-/home/runner}"
  log "Target local runner (apply=$APPLY) home=$FIX_RUNNER_HOME"
  if pgrep -u "$user" -f 'Runner.Worker' >/dev/null 2>&1 && [[ "$APPLY" == 1 ]]; then
    warn "Runner.Worker is active on the potato; reporting only, skipping repairs."
    APPLY=0
  fi
  run_fix_on_host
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
    log "Runner tool repair finished."
  else
    log "Dry-run finished. Re-run with --apply to perform the deletions above."
  fi
}

if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
  main "$@"
fi
