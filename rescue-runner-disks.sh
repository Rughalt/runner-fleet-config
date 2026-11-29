#!/usr/bin/env bash
set -Eeuo pipefail
shopt -s inherit_errexit

# Reclaim disposable data from provisioner-owned runner VMs that are STOPPED
# or in ERROR, without booting them. The live cleaner cannot do this: it
# refuses to start stopped/error VMs. Default is dry-run.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=/dev/null
source "$SCRIPT_DIR/cleanup-runner-disks.sh"

APPLY=0
START_AFTER=0
TARGET_VM=""
MODE=all
readonly RESCUE_LOCK_FILE=/run/lock/runner-fleet-rescue.lock
readonly JOURNAL_MAX_AGE_DAYS=7
readonly HOST_WARN_PERCENT=85
readonly HOST_CRITICAL_PERCENT=95
INCUS_STORAGE_ROOT="${INCUS_STORAGE_ROOT:-/var/lib/incus/storage-pools}"
RESCUE_MOUNT_ROOT="${RESCUE_MOUNT_ROOT:-/run/runner-fleet-rescue}"

# Attach state. detach_disk is idempotent and is the EXIT trap.
ATTACHED_NBD=""
ATTACHED_LOOP=""
ATTACHED_KPARTX=""
MOUNTPOINT=""

rescue_log()  { printf '\n🛟 [%s] %s\n' "$(date '+%F %T')" "$*"; }

usage() {
  cat <<'EOF'
Usage:
  sudo ./rescue-runner-disks.sh                 # dry-run every owned STOPPED/ERROR VM
  sudo ./rescue-runner-disks.sh --vm NAME
  sudo ./rescue-runner-disks.sh --apply
  sudo ./rescue-runner-disks.sh --apply --start --vm NAME

Offline rescue attaches a stopped runner VM's root disk on the host, mounts
the guest filesystem, and deletes only allowlisted disposable data. It never
boots the guest to clean it, never touches runner registration/credentials,
and never touches Docker volumes.

Options:
  --apply     Perform the stop/attach/delete/fstrim. Default is dry-run.
  --dry-run   Explicit dry-run (the default).
  --vm NAME   One owned Incus runner VM.
  --start     After a successful --apply, start the VM and its runner service.
  --help      Show this help.

Allowlisted guest paths (contents only):
  /opt/actions-runner/_work   (including _temp, _actions, _tool)
  /opt/actions-runner/_diag
  /home/runner/work
  /opt/hostedtoolcache        (old versions; --apply does not wipe the newest)
  /var/cache/apt/archives     (*.deb)
  /var/log/journal            (files older than 7 days)

Docker overlay/buildkit/volumes are reported and left alone; prune those with
cleanup-runner-disks.sh after the VM is bootable again.
EOF
}

parse_args() {
  APPLY=0
  START_AFTER=0
  TARGET_VM=""
  MODE=all
  while (($#)); do
    case "$1" in
      --apply) APPLY=1; shift ;;
      --dry-run) APPLY=0; shift ;;
      --start) START_AFTER=1; shift ;;
      --vm)
        (($# >= 2)) || die "--vm requires an instance name."
        MODE=vm
        TARGET_VM="$2"
        shift 2
        ;;
      --help|-h) usage; exit 0 ;;
      *) die "Unknown option: $1 (use --help)." ;;
    esac
  done
}

require_rescue_privileges() {
  [[ $EUID -eq 0 ]] || die "Run this script as root (sudo)."
  [[ -z "$TARGET_VM" || "$TARGET_VM" =~ ^[A-Za-z0-9_.-]+$ ]] || die "Invalid VM name."
  mkdir -p /run/lock
  exec 9>"$RESCUE_LOCK_FILE"
  flock -n 9 || die "Another runner disk rescue is already running."
}

# ---------------------------------------------------------------------------
# Host free-space helpers (also used conceptually by provisioner/heal/status)
# ---------------------------------------------------------------------------
host_mount_percent() {
  local path="${1:-/}" pct
  pct="$(df -P "$path" 2>/dev/null | awk 'NR==2 {gsub(/%/, "", $5); print $5}')"
  if [[ "$pct" =~ ^[0-9]+$ ]]; then
    printf '%s\n' "$pct"
  else
    printf '\n'
  fi
}

host_mount_free_bytes() {
  local path="${1:-/}" free
  free="$(df -PB1 "$path" 2>/dev/null | awk 'NR==2 {print $4}')"
  if [[ "$free" =~ ^[0-9]+$ ]]; then
    printf '%s\n' "$free"
  else
    printf '0\n'
  fi
}

host_is_critically_low() {
  local path pct
  for path in / /var /var/lib/incus; do
    [[ -e "$path" ]] || continue
    pct="$(host_mount_percent "$path")"
    [[ "$pct" =~ ^[0-9]+$ ]] || continue
    ((pct >= HOST_CRITICAL_PERCENT)) && return 0
  done
  return 1
}

# Remaining host bytes after growing a loop image by delta_bytes.
host_reserve_remaining() {
  local mount_path="$1" delta_bytes="$2" free remaining
  free="$(host_mount_free_bytes "$mount_path")"
  remaining=$((free - delta_bytes))
  printf '%s\n' "$remaining"
}

pool_size_fits_host_reserve() {
  local free_gib="$1" pool_gib="$2" reserve_gib="$3"
  [[ "$free_gib" =~ ^[0-9]+$ && "$pool_gib" =~ ^[1-9][0-9]*$ && "$reserve_gib" =~ ^[1-9][0-9]*$ ]] \
    || return 1
  ((pool_gib <= free_gib - reserve_gib))
}

print_host_df() {
  local label="$1"
  printf '%s host disk usage:\n' "$label"
  df -hP / /var /var/lib/incus 2>/dev/null | awk 'NR==1 || !seen[$1]++ {print}'
}

# ---------------------------------------------------------------------------
# Allowlist
# ---------------------------------------------------------------------------
is_allowlisted_relpath() {
  case "$1" in
    /opt/actions-runner/_work|/opt/actions-runner/_diag|/home/runner/work|\
    /opt/hostedtoolcache|/var/cache/apt/archives|/var/log/journal)
      return 0
      ;;
  esac
  return 1
}

is_protected_guest_path() {
  local path="$1" base
  base="$(basename -- "$path")"
  case "$base" in
    .runner|.runner_migrated|.credentials|.credentials_rsaparams|\
    .credentials_migrated|.service|.env|.path|runner-config.yml)
      return 0
      ;;
  esac
  case "$path" in
    */var/lib/docker/volumes|*/var/lib/docker/volumes/*)
      return 0
      ;;
  esac
  return 1
}

guest_abs() {
  local root="$1" rel="$2"
  printf '%s%s\n' "${root%/}" "$rel"
}

# ---------------------------------------------------------------------------
# Disk attach / detach
# ---------------------------------------------------------------------------
detach_disk() {
  local mp="$MOUNTPOINT"
  if [[ -n "$mp" ]]; then
    if command -v mountpoint >/dev/null 2>&1 && mountpoint -q "$mp" 2>/dev/null; then
      umount "$mp" 2>/dev/null || umount -l "$mp" 2>/dev/null || true
    elif grep -q " $mp " /proc/mounts 2>/dev/null; then
      umount "$mp" 2>/dev/null || umount -l "$mp" 2>/dev/null || true
    fi
    rmdir "$mp" 2>/dev/null || true
    MOUNTPOINT=""
  fi
  if [[ -n "${ATTACHED_KPARTX:-}" ]]; then
    kpartx -d "$ATTACHED_KPARTX" >/dev/null 2>&1 || true
    ATTACHED_KPARTX=""
  fi
  if [[ -n "${ATTACHED_NBD:-}" ]]; then
    qemu-nbd --disconnect "$ATTACHED_NBD" >/dev/null 2>&1 || true
    ATTACHED_NBD=""
  fi
  if [[ -n "${ATTACHED_LOOP:-}" ]]; then
    losetup -d "$ATTACHED_LOOP" >/dev/null 2>&1 || true
    ATTACHED_LOOP=""
  fi
}

find_vm_pool() {
  local vm="$1" pool
  pool="$(incus config device get "$vm" root pool 2>/dev/null || true)"
  if [[ -z "$pool" ]]; then
    pool="$(incus query "/1.0/instances/$vm?recursion=1" 2>/dev/null \
      | jq -r '.expanded_devices.root.pool // .devices.root.pool // empty' 2>/dev/null || true)"
  fi
  printf '%s\n' "$pool"
}

is_qcow2_image() {
  local image="$1" magic
  [[ -f "$image" ]] || return 1
  magic="$(head -c 4 "$image" 2>/dev/null || true)"
  [[ "$magic" == $'QFI\xfb' ]]
}

find_vm_disk() {
  local vm="$1" pool="${2:-}" dir name
  local -a dirs=()
  [[ -n "$pool" ]] || pool="$(find_vm_pool "$vm")"
  [[ -n "$pool" ]] || return 1

  dirs+=(
    "$INCUS_STORAGE_ROOT/$pool/virtual-machines/$vm"
    "$INCUS_STORAGE_ROOT/$pool/virtual-machines/default_$vm"
  )

  for dir in "${dirs[@]}"; do
    [[ -d "$dir" ]] || continue
    for name in qemu.qcow2 root.img disk.qcow2; do
      if [[ -f "$dir/$name" ]]; then
        printf '%s\n' "$dir/$name"
        return 0
      fi
    done
    while IFS= read -r -d '' name; do
      case "$name" in
        *.iso) continue ;;
      esac
      printf '%s\n' "$name"
      return 0
    done < <(find "$dir" -maxdepth 1 -type f \( -name '*.qcow2' -o -name '*.img' -o -name '*.raw' \) -print0 2>/dev/null)
  done

  for name in \
    "/dev/$pool/$vm.block" \
    "/dev/mapper/${pool}-${vm}.block" \
    "/dev/zvol/$pool/virtual-machines/$vm.block"
  do
    if [[ -e "$name" ]]; then
      printf '%s\n' "$name"
      return 0
    fi
  done
  return 1
}

find_free_nbd() {
  local i
  if [[ ! -e /sys/class/block/nbd0 ]]; then
    modprobe nbd max_part=16 2>/dev/null || return 1
  fi
  for i in $(seq 0 15); do
    if [[ -e "/sys/class/block/nbd$i" && ! -e "/sys/class/block/nbd$i/pid" ]]; then
      printf '/dev/nbd%s\n' "$i"
      return 0
    fi
  done
  return 1
}

wait_for_partitions() {
  local parent="$1" i
  for i in $(seq 1 20); do
    if lsblk -ln -p -o NAME,TYPE "$parent" 2>/dev/null | awk '$2=="part"{found=1} END{exit !found}'; then
      return 0
    fi
    sleep 0.25
  done
  return 0
}

attach_disk_image() {
  local image="$1" nbd loop
  if [[ -b "$image" ]]; then
    kpartx -a -s "$image" >/dev/null
    ATTACHED_KPARTX="$image"
    wait_for_partitions "$image"
    printf '%s\n' "$image"
    return 0
  fi
  [[ -f "$image" ]] || die "Disk image '$image' is not a file or block device."
  if is_qcow2_image "$image" || [[ "$image" == *.qcow2 ]]; then
    command -v qemu-nbd >/dev/null 2>&1 \
      || die "qemu-nbd is required to attach qcow2 images (install qemu-utils)."
    nbd="$(find_free_nbd)" || die "No free NBD device. Is the nbd kernel module loaded?"
    qemu-nbd --connect="$nbd" -f qcow2 "$image" \
      || die "Could not attach '$image' via qemu-nbd. Is the VM fully stopped?"
    ATTACHED_NBD="$nbd"
    sleep 0.5
    command -v udevadm >/dev/null 2>&1 && udevadm settle --timeout=5 >/dev/null 2>&1 || true
    wait_for_partitions "$nbd"
    printf '%s\n' "$nbd"
    return 0
  fi
  loop="$(losetup -f --show -P "$image")" \
    || die "Could not attach '$image' via losetup. Is the VM fully stopped?"
  ATTACHED_LOOP="$loop"
  wait_for_partitions "$loop"
  printf '%s\n' "$loop"
}

fstype_is_guest_root() {
  case "$1" in
    ext2|ext3|ext4|xfs|btrfs) return 0 ;;
    *) return 1 ;;
  esac
}

list_candidate_partitions() {
  local parent="$1" name fstype type
  while read -r name fstype type; do
    [[ "$type" == part ]] || continue
    fstype_is_guest_root "$fstype" || continue
    printf '%s\n' "$name"
  done < <(lsblk -ln -p -o NAME,FSTYPE,TYPE "$parent" 2>/dev/null)
}

partition_looks_like_root() {
  local mp="$1"
  [[ -e "$mp/etc/os-release" || -d "$mp/opt/actions-runner" || -d "$mp/home/runner" ]]
}

mount_guest_root() {
  local parent="$1" writable="$2" mp part opts
  mp="${RESCUE_MOUNT_ROOT}/$$"
  mkdir -p "$mp" || die "Could not create mountpoint $mp (is /run full?)."
  MOUNTPOINT="$mp"
  if [[ "$writable" == 1 ]]; then
    opts="noatime,nosuid,nodev"
  else
    opts="ro,noatime,nosuid,nodev"
  fi

  local -a parts=()
  mapfile -t parts < <(list_candidate_partitions "$parent")
  if ((${#parts[@]} == 0)); then
    parts=("$parent")
  fi
  for part in "${parts[@]}"; do
    [[ -n "$part" ]] || continue
    if mount -o "$opts" "$part" "$mp" 2>/dev/null; then
      if partition_looks_like_root "$mp"; then
        printf '%s\n' "$part"
        return 0
      fi
      umount "$mp" 2>/dev/null || umount -l "$mp" 2>/dev/null || true
    fi
  done
  die "Could not find a guest root filesystem on $parent."
}

# ---------------------------------------------------------------------------
# Guest cleanup against a mounted root
# ---------------------------------------------------------------------------
plan_or_rm_tree_contents() {
  local path="$1" kind="${2:-tree}"
  is_protected_guest_path "$path" && {
    warn "refusing to touch protected path $path"
    return 1
  }
  if [[ ! -e "$path" ]]; then
    return 0
  fi
  if [[ "$APPLY" != 1 ]]; then
    printf 'dry-run: would remove %s (%s)\n' "$path" "$kind"
    return 0
  fi
  printf 'removing %s\n' "$path"
  if [[ -d "$path" ]]; then
    find "$path" -xdev -mindepth 1 -maxdepth 1 -exec rm -rf -- {} +
  else
    rm -f -- "$path"
  fi
}

wipe_allowlisted_dir() {
  local guest="$1" rel="$2" path
  is_allowlisted_relpath "$rel" || die "Internal error: '$rel' is not allowlisted."
  path="$(guest_abs "$guest" "$rel")"
  is_protected_guest_path "$path" && die "Refusing to wipe protected path $path."
  [[ -d "$path" ]] || return 0
  plan_or_rm_tree_contents "$path" "allowlisted $rel"
}

clean_apt_archives() {
  local guest="$1" path
  path="$(guest_abs "$guest" /var/cache/apt/archives)"
  [[ -d "$path" ]] || return 0
  if [[ "$APPLY" != 1 ]]; then
    printf 'dry-run: would delete *.deb under %s\n' "$path"
    return 0
  fi
  find "$path" -xdev -maxdepth 1 -type f -name '*.deb' -delete 2>/dev/null || true
  find "$path/partial" -xdev -mindepth 1 -delete 2>/dev/null || true
  printf 'cleaned apt archives under %s\n' "$path"
}

clean_journals() {
  local guest="$1" path
  path="$(guest_abs "$guest" /var/log/journal)"
  [[ -d "$path" ]] || return 0
  if [[ "$APPLY" != 1 ]]; then
    printf 'dry-run: would delete journal files older than %s days under %s\n' \
      "$JOURNAL_MAX_AGE_DAYS" "$path"
    return 0
  fi
  find "$path" -xdev -type f -mtime "+${JOURNAL_MAX_AGE_DAYS}" -delete 2>/dev/null || true
  printf 'vacuumed journals older than %s days under %s\n' "$JOURNAL_MAX_AGE_DAYS" "$path"
}

report_skipped_docker() {
  local guest="$1" vm="$2"
  if [[ -d "$(guest_abs "$guest" /var/lib/docker)" ]]; then
    warn "Skipping Docker internals under /var/lib/docker (not safe to prune offline)."
    if [[ -d "$(guest_abs "$guest" /var/lib/docker/volumes)" ]]; then
      printf '   Docker volumes were left untouched.\n'
    fi
    printf '   After the VM is bootable: sudo ./cleanup-runner-disks.sh --vm %s\n' "$vm"
  fi
}

rescue_guest_root() {
  local guest="$1" vm="${2:-offline}"
  wipe_allowlisted_dir "$guest" /opt/actions-runner/_work
  wipe_allowlisted_dir "$guest" /opt/actions-runner/_diag
  wipe_allowlisted_dir "$guest" /home/runner/work
  if [[ -d "$(guest_abs "$guest" /opt/hostedtoolcache)" ]]; then
    if [[ "$APPLY" == 1 ]]; then
      clean_cache_versions "$(guest_abs "$guest" /opt/hostedtoolcache)" "$CACHE_MAX_AGE_DAYS" 0
    else
      printf 'dry-run: would prune old versions under %s\n' \
        "$(guest_abs "$guest" /opt/hostedtoolcache)"
    fi
  fi
  clean_apt_archives "$guest"
  clean_journals "$guest"
  report_skipped_docker "$guest" "$vm"
}

# ---------------------------------------------------------------------------
# Per-VM rescue
# ---------------------------------------------------------------------------
ensure_vm_stopped() {
  local vm="$1" state
  state="$(vm_state "$vm")"
  case "$state" in
    STOPPED) return 0 ;;
    RUNNING)
      if vm_job_is_active "$vm"; then
        warn "Skipping '$vm': it is RUNNING a job. Wait, or use cleanup-runner-disks.sh --force while it is up."
        return 2
      fi
      if [[ "$APPLY" != 1 ]]; then
        printf 'dry-run: would stop idle running VM %s\n' "$vm"
        return 0
      fi
      rescue_log "Stopping idle VM $vm so its disk can be attached."
      incus stop "$vm" --timeout 60 || incus stop "$vm" --force
      ;;
    ERROR)
      if [[ "$APPLY" != 1 ]]; then
        printf 'dry-run: would force-stop ERROR VM %s\n' "$vm"
        return 0
      fi
      rescue_log "Force-stopping ERROR VM $vm to clear stale QEMU state."
      incus stop "$vm" --force >/dev/null 2>&1 || true
      ;;
    *)
      if [[ "$APPLY" != 1 ]]; then
        printf 'dry-run: would force-stop %s (state %s)\n' "$vm" "${state:-unknown}"
        return 0
      fi
      warn "'$vm' is ${state:-unknown}; force-stopping before attach."
      incus stop "$vm" --force >/dev/null 2>&1 || true
      ;;
  esac
}

start_vm_after_rescue() {
  local vm="$1" service
  rescue_log "Starting $vm after rescue."
  incus start "$vm" || die "incus start failed for '$vm' after rescue."
  local tries=90
  until incus exec "$vm" -- true >/dev/null 2>&1; do
    tries=$((tries - 1))
    ((tries > 0)) || die "'$vm' started but its Incus agent did not become ready."
    sleep 2
  done
  service="$(vm_runner_service "$vm")"
  if [[ -n "$service" ]]; then
    incus exec "$vm" -- systemctl start "$service" >/dev/null 2>&1 || true
    rescue_log "Requested start of $service in $vm."
  else
    warn "'$vm' has no runner service metadata; VM was started but the runner was not."
  fi
}

rescue_vm() {
  local vm="$1" state disk parent part rc
  assert_owned_runner_vm "$vm"
  state="$(vm_state "$vm")"
  rescue_log "Target VM: $vm (state ${state:-unknown})"
  print_host_df Before

  ensure_vm_stopped "$vm" && rc=0 || rc=$?
  ((rc != 2)) || return 0

  disk="$(find_vm_disk "$vm")" || {
    warn "Could not locate the root disk for '$vm' under $INCUS_STORAGE_ROOT."
    return 1
  }
  printf 'Disk image: %s\n' "$disk"

  if [[ "$APPLY" != 1 ]]; then
    local attach_state
    attach_state="$(vm_state "$vm")"
    if [[ "$attach_state" != STOPPED ]]; then
      printf 'dry-run: VM is %s; not attaching the disk. Pass --apply to force-stop, attach, and delete allowlisted data.\n' \
        "${attach_state:-unknown}"
      print_host_df After
      return 0
    fi
  fi

  parent="$(attach_disk_image "$disk")"
  part="$(mount_guest_root "$parent" "$APPLY")"
  printf 'Mounted %s at %s\n' "$part" "$MOUNTPOINT"

  rescue_guest_root "$MOUNTPOINT" "$vm"

  if [[ "$APPLY" == 1 ]]; then
    if command -v fstrim >/dev/null 2>&1; then
      fstrim -v "$MOUNTPOINT" || warn "fstrim failed on $MOUNTPOINT; the sparse pool file may not shrink until the VM is trimmed later."
    else
      warn "fstrim is not installed; released guest blocks may stay allocated in the pool file."
    fi
  else
    printf 'dry-run: would fstrim %s\n' "$MOUNTPOINT"
  fi

  detach_disk
  print_host_df After

  if [[ "$APPLY" == 1 && "$START_AFTER" == 1 ]]; then
    start_vm_after_rescue "$vm"
  elif [[ "$START_AFTER" == 1 ]]; then
    printf 'dry-run: would start %s after rescue.\n' "$vm"
  fi
}

rescue_all_owned() {
  local vm found=0
  local -a instances=()
  mapfile -t instances < <(discover_owned_runner_vms)
  for vm in "${instances[@]}"; do
    [[ -n "$vm" ]] || continue
    found=1
    rescue_vm "$vm" || warn "Rescue of '$vm' failed; continuing with remaining VMs."
  done
  [[ "$found" == 1 ]] || warn "No provisioner-owned runner VMs were found in the current Incus project."
}

main() {
  parse_args "$@"
  require_rescue_privileges
  trap detach_disk EXIT
  command -v incus >/dev/null 2>&1 || die "Incus is not installed."
  incus admin waitready --timeout=60

  local root_pct
  root_pct="$(host_mount_percent /)"
  if host_is_critically_low; then
    warn "Host disk is at least ${HOST_CRITICAL_PERCENT}% full. Rescue avoids large temp files and uses ${RESCUE_MOUNT_ROOT} (tmpfs)."
  elif [[ "$root_pct" =~ ^[0-9]+$ ]] && ((root_pct >= HOST_WARN_PERCENT)); then
    warn "Host root is ${root_pct}% full (warning threshold ${HOST_WARN_PERCENT}%)."
  fi

  case "$MODE" in
    vm) rescue_vm "$TARGET_VM" ;;
    *) rescue_all_owned ;;
  esac

  if [[ "$APPLY" == 1 ]]; then
    rescue_log "Offline rescue finished."
  else
    rescue_log "Dry run finished; nothing was deleted. Pass --apply to reclaim space."
  fi
}

if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
  main "$@"
fi
