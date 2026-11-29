#!/usr/bin/env bash
set -Eeuo pipefail
shopt -s inherit_errexit

# Reclaim disposable data from provisioner-owned runner VMs that are STOPPED
# or in ERROR, without booting them. Also force-stops a RUNNING VM that is
# stuck in initramfs fsck (Incus says RUNNING, agent never comes up). The
# live cleaner cannot do this: it refuses to start stopped/error VMs and
# cannot exec into an agentless guest. Default is dry-run. Offline e2fsck
# runs before any read-write mount.
#
# Attach/mount helpers MUST set globals (ATTACHED_*, MOUNTPOINT) in this
# shell. Never capture them with $(...): a subshell would drop the attach
# state, leave the disk mounted, and make guest_abs fall back to host paths.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=/dev/null
source "$SCRIPT_DIR/cleanup-runner-disks.sh"

APPLY=0
START_AFTER=0
FSCK_ONLY=0
RESTART_AFTER_FSCK=0
LEFT_STOPPED_HINT=""
TARGET_VM=""
MODE=all

emit_left_stopped_hint() {
  [[ -n "${LEFT_STOPPED_HINT:-}" ]] || return 0
  printf 'VM left STOPPED; after fixing run: incus start %s\n' "$LEFT_STOPPED_HINT" >&2
}

# After a stuck RUNNING VM is force-stopped, later die/failure must say how to start it.
die() {
  printf '\n❌ ERROR: %s\n' "$*" >&2
  emit_left_stopped_hint
  exit 1
}
readonly RESCUE_LOCK_FILE=/run/lock/runner-fleet-rescue.lock
readonly SEELE_LOCK_FILE=/run/lock/seele-runners.lock
readonly JOURNAL_MAX_AGE_DAYS=7
readonly HOST_WARN_PERCENT=85
readonly HOST_CRITICAL_PERCENT=95
readonly FSCK_MAX_PASSES=3
readonly INITRAMFS_AGENT_GRACE_SECONDS=180
INCUS_STORAGE_ROOT="${INCUS_STORAGE_ROOT:-/var/lib/incus/storage-pools}"
INCUS_DISKS_DIR="${INCUS_DISKS_DIR:-/var/lib/incus/disks}"
RESCUE_MOUNT_ROOT="${RESCUE_MOUNT_ROOT:-/run/runner-fleet-rescue}"

# Attach state. detach_disk is idempotent and is the EXIT trap.
ATTACHED_NBD=""
ATTACHED_LOOP=""
ATTACHED_KPARTX=""
ATTACHED_LVM=""
ATTACHED_PARENT=""
ATTACHED_PARTITION=""
ATTACHED_POOL=""
VM_DISK_IMAGE=""
MOUNTPOINT=""
CURRENT_VM=""

rescue_log()  { printf '\n🛟 [%s] %s\n' "$(date '+%F %T')" "$*"; }

usage() {
  cat <<'EOF'
Usage:
  sudo ./rescue-runner-disks.sh                 # dry-run every owned STOPPED/ERROR VM
  sudo ./rescue-runner-disks.sh --vm NAME
  sudo ./rescue-runner-disks.sh --apply
  sudo ./rescue-runner-disks.sh --apply --start --vm NAME
  sudo ./rescue-runner-disks.sh --apply --fsck-only --start --vm NAME

Offline rescue attaches a stopped runner VM's root disk on the host, runs
e2fsck -fy on the ext4 rootfs (before any rw mount), then mounts the guest
and deletes only allowlisted disposable data. It never boots the guest to
clean it, never touches runner registration/credentials, and never touches
Docker volumes. Healthy RUNNING VMs are skipped (use cleanup-runner-disks.sh).
A RUNNING VM whose agent is down and whose console shows initramfs fsck is
force-stopped, repaired, and started.

Options:
  --apply      Perform the stop/attach/fsck/delete/fstrim. Default is dry-run.
  --dry-run    Explicit dry-run (the default). Dry-run attaches read-only
               and only reports the e2fsck it would run.
  --vm NAME    One owned Incus runner VM.
  --start      After a successful --apply, start the VM and its runner service.
  --fsck-only  Repair the ext4 rootfs and skip allowlisted cleanup/fstrim.
  --help       Show this help.

Allowlisted guest paths (contents only):
  /opt/actions-runner/_work   (including _temp, _actions, _tool)
  /opt/actions-runner/_diag
  /home/runner/work
  /opt/hostedtoolcache        (old versions; --apply does not wipe the newest)
  /var/cache/apt/archives     (*.deb)
  /var/log/journal            (files older than 7 days)

Docker overlay/buildkit/volumes are reported and left alone; prune those with
cleanup-runner-disks.sh after the VM is bootable again.

Rescue cannot help if the Incus pool filesystem itself fails to mount.
EOF
}

parse_args() {
  APPLY=0
  START_AFTER=0
  FSCK_ONLY=0
  TARGET_VM=""
  MODE=all
  while (($#)); do
    case "$1" in
      --apply) APPLY=1; shift ;;
      --dry-run) APPLY=0; shift ;;
      --start) START_AFTER=1; shift ;;
      --fsck-only) FSCK_ONLY=1; shift ;;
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
  exec 8>"$SEELE_LOCK_FILE"
  flock -n 8 || die "The runner provisioner or another maintenance run is active. Stop it or wait for it to finish."
}

# ---------------------------------------------------------------------------
# Host free-space helpers
# ---------------------------------------------------------------------------
host_mount_percent() {
  local path="${1:-/}" pct
  [[ -e "$path" ]] || { printf '\n'; return 0; }
  pct="$(df -P "$path" 2>/dev/null | awk 'NR==2 {gsub(/%/, "", $5); print $5}')"
  if [[ "$pct" =~ ^[0-9]+$ ]]; then
    printf '%s\n' "$pct"
  else
    printf '\n'
  fi
}

host_mount_free_bytes() {
  local path="${1:-/}" free
  [[ -e "$path" ]] || { printf '0\n'; return 0; }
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

print_host_df() {
  local label="$1" p
  local -a paths=()
  printf '%s host disk usage:\n' "$label"
  for p in / /var /var/lib/incus; do
    [[ -e "$p" ]] || continue
    paths+=("$p")
  done
  ((${#paths[@]} > 0)) || return 0
  df -hP "${paths[@]}" | awk 'NR==1 || !seen[$1]++ {print}'
}

warn_near_zero_space() {
  local path fstype root_pct
  for path in / /var /var/lib/incus; do
    [[ -e "$path" ]] || continue
    fstype="$(findmnt -n -o FSTYPE --target "$path" 2>/dev/null || true)"
    if [[ "$fstype" == btrfs ]] && command -v btrfs >/dev/null 2>&1; then
      warn "Btrfs usage on $path (if Data,unallocated is tiny, free a few hundred MB before rescue):"
      btrfs filesystem usage "$path" 2>/dev/null || true
    fi
  done
  root_pct="$(host_mount_percent /)"
  if host_is_critically_low; then
    warn "Host is at least ${HOST_CRITICAL_PERCENT}% full. Free a few hundred MB first so mount/nbd metadata can be allocated. Rescue uses ${RESCUE_MOUNT_ROOT} (tmpfs) and does not export volumes."
  elif [[ "$root_pct" =~ ^[0-9]+$ ]] && ((root_pct >= HOST_WARN_PERCENT)); then
    warn "Host root is ${root_pct}% full (warning threshold ${HOST_WARN_PERCENT}%)."
  fi
}

print_pool_backing_usage() {
  local label="$1" pool="$2" img dir
  [[ -n "$pool" ]] || return 0
  img="$INCUS_DISKS_DIR/${pool}.img"
  dir="$INCUS_STORAGE_ROOT/$pool"
  printf '%s pool %s backing:\n' "$label" "$pool"
  if [[ -f "$img" ]]; then
    du -h -- "$img" 2>/dev/null || true
  elif [[ -d "$dir" ]]; then
    du -sh -- "$dir" 2>/dev/null || true
  else
    printf '   (no loop image at %s)\n' "$img"
  fi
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
  local root="$1" rel="$2" prefix
  [[ -n "$root" ]] || die "guest_abs: empty guest root (refusing to use host paths)."
  prefix="${RESCUE_MOUNT_ROOT%/}"
  [[ "$root" == "$prefix"/* ]] \
    || die "guest_abs: root '$root' is not under $prefix."
  printf '%s%s\n' "${root%/}" "$rel"
}

path_is_safe_under_mount() {
  local mount="$1" path="$2" cur rel component resolved
  [[ -n "$mount" && -n "$path" ]] || return 1
  [[ "$path" == "$mount" || "$path" == "$mount"/* ]] || return 1
  cur="$mount"
  rel="${path#"$mount"}"
  rel="${rel#/}"
  if [[ -n "$rel" ]]; then
    while [[ "$rel" == */* ]]; do
      component="${rel%%/*}"
      rel="${rel#*/}"
      [[ -n "$component" ]] || continue
      cur="$cur/$component"
      [[ -L "$cur" ]] && return 1
    done
    if [[ -n "$rel" ]]; then
      cur="$cur/$rel"
      [[ -L "$cur" ]] && return 1
    fi
  fi
  resolved="$(realpath -e "$path" 2>/dev/null || true)"
  [[ -n "$resolved" ]] || return 1
  [[ "$resolved" == "$mount" || "$resolved" == "$mount"/* ]]
}

guest_root_is_mounted() {
  local mp="$1"
  [[ -n "$mp" ]] || return 1
  if command -v mountpoint >/dev/null 2>&1; then
    mountpoint -q "$mp"
  else
    grep -q " $mp " /proc/mounts 2>/dev/null
  fi
}

assert_guest_mounted() {
  local prefix="${RESCUE_MOUNT_ROOT%/}"
  [[ -n "${MOUNTPOINT:-}" ]] \
    || die "Refusing to modify files: guest is not mounted (empty MOUNTPOINT). This guard exists so a failed attach cannot delete host paths."
  [[ "$MOUNTPOINT" == "$prefix"/* ]] \
    || die "Refusing to modify files: MOUNTPOINT '$MOUNTPOINT' is not under $prefix."
  guest_root_is_mounted "$MOUNTPOINT" \
    || die "Refusing to modify files: '$MOUNTPOINT' is not a mountpoint."
}

rescue_mountpoint_for() {
  local vm="$1"
  [[ "$vm" =~ ^[A-Za-z0-9_.-]+$ ]] || die "Invalid VM name for mountpoint."
  printf '%s/%s\n' "${RESCUE_MOUNT_ROOT%/}" "$vm"
}

# ---------------------------------------------------------------------------
# Disk attach / detach
# ---------------------------------------------------------------------------
detach_disk() {
  local mp="$MOUNTPOINT"
  if [[ -n "$mp" ]]; then
    if guest_root_is_mounted "$mp"; then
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
  if [[ -n "${ATTACHED_LVM:-}" ]]; then
    lvchange -an "$ATTACHED_LVM" >/dev/null 2>&1 || true
    ATTACHED_LVM=""
  fi
  ATTACHED_PARENT=""
  ATTACHED_PARTITION=""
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

vm_incus_project() {
  local vm="$1" project
  project="$(incus list "$vm" --format json 2>/dev/null \
    | jq -r '.[0].project // empty' 2>/dev/null || true)"
  printf '%s\n' "${project:-default}"
}

storage_driver() {
  incus storage get "$1" driver 2>/dev/null || true
}

is_qcow2_image() {
  local image="$1" magic
  [[ -f "$image" ]] || return 1
  if command -v qemu-img >/dev/null 2>&1; then
    if qemu-img info --output=json "$image" 2>/dev/null | grep -q '"format": "qcow2"'; then
      return 0
    fi
  fi
  magic="$(od -An -N4 -tx1 "$image" 2>/dev/null | tr -d ' \n')"
  [[ "$magic" == 514649fb ]]
}

find_file_backed_disk() {
  local vm="$1" pool="$2" dir name
  local -a dirs=()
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
  return 1
}

find_lvm_block() {
  local vm="$1" pool="$2" vg project name
  vg="$(incus storage get "$pool" lvm.vg_name 2>/dev/null || true)"
  [[ -n "$vg" ]] || return 1
  project="$(vm_incus_project "$vm")"
  local -a names=()
  if [[ -n "$project" && "$project" != default ]]; then
    names+=("virtual-machines_${project}_${vm}.block")
  fi
  names+=("virtual-machines_${vm}.block")
  for name in "${names[@]}"; do
    if [[ -e "/dev/$vg/$name" || -e "/dev/mapper/${vg}-${name}" ]]; then
      printf '%s/%s\n' "$vg" "$name"
      return 0
    fi
  done
  return 1
}

find_zfs_block() {
  local vm="$1" pool="$2" zpool project
  zpool="$(incus storage get "$pool" zfs.pool_name 2>/dev/null || true)"
  [[ -n "$zpool" ]] || return 1
  project="$(vm_incus_project "$vm")"
  local -a cands=()
  if [[ -n "$project" && "$project" != default ]]; then
    cands+=(
      "/dev/zvol/$zpool/$project/virtual-machines/$vm.block"
      "/dev/zvol/$zpool/virtual-machines/${project}_${vm}.block"
    )
  fi
  cands+=("/dev/zvol/$zpool/virtual-machines/$vm.block")
  local cand
  for cand in "${cands[@]}"; do
    if [[ -e "$cand" ]]; then
      printf '%s\n' "$cand"
      return 0
    fi
  done
  return 1
}

find_vm_disk() {
  local vm="$1" pool="${2:-}" driver found
  VM_DISK_IMAGE=""
  [[ -n "$pool" ]] || pool="$(find_vm_pool "$vm")"
  [[ -n "$pool" ]] || return 1
  ATTACHED_POOL="$pool"
  found="$(find_file_backed_disk "$vm" "$pool" || true)"
  if [[ -n "$found" ]]; then
    VM_DISK_IMAGE="$found"
    printf '%s\n' "$found"
    return 0
  fi
  driver="$(storage_driver "$pool")"
  case "$driver" in
    lvm)
      found="$(find_lvm_block "$vm" "$pool" || true)"
      if [[ -n "$found" ]]; then
        VM_DISK_IMAGE="$found"
        printf '%s\n' "$found"
        return 0
      fi
      die "Could not find LVM block volume for '$vm' in pool '$pool' (expected /dev/<vg>/virtual-machines_<vm>.block from lvm.vg_name)."
      ;;
    zfs)
      found="$(find_zfs_block "$vm" "$pool" || true)"
      if [[ -n "$found" ]]; then
        VM_DISK_IMAGE="$found"
        printf '%s\n' "$found"
        return 0
      fi
      die "Could not find ZFS zvol for '$vm' in pool '$pool' (expected /dev/zvol/<zfs.pool_name>/virtual-machines/<vm>.block)."
      ;;
    "")
      return 1
      ;;
    *)
      die "Unsupported Incus storage driver '$driver' for offline rescue of '$vm'."
      ;;
  esac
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

# Overridable so tests can inject late-appearing partition nodes.
# Use -nrpo, not the quoted -P pairs: FSTYPE="ext4" contains the substring
# TYPE="ext4", which breaks parsers that look for TYPE=.
lsblk_disk_rows() {
  lsblk -nrpo NAME,FSTYPE,LABEL "$1" 2>/dev/null || true
}

lsblk_has_child_rows() {
  local parent="$1" name
  while read -r name _; do
    [[ -n "$name" && "$name" != "$parent" ]] && return 0
  done
  return 1
}

settle_udev() {
  if command -v udevadm >/dev/null 2>&1; then
    udevadm settle --timeout=5 >/dev/null 2>&1 || true
  fi
}

refresh_partition_table() {
  local parent="$1"
  settle_udev
  if command -v partx >/dev/null 2>&1; then
    partx -u "$parent" >/dev/null 2>&1 || partx -a "$parent" >/dev/null 2>&1 || true
  elif command -v partprobe >/dev/null 2>&1; then
    partprobe "$parent" >/dev/null 2>&1 || true
  fi
  settle_udev
}

partition_nodes_exist() {
  local parent="$1" base
  base="$(basename "$parent")"
  lsblk_disk_rows "$parent" | lsblk_has_child_rows "$parent" && return 0
  if compgen -G "/dev/${base}p*" >/dev/null 2>&1 \
     || compgen -G "/dev/mapper/${base}p*" >/dev/null 2>&1; then
    return 0
  fi
  return 1
}

wait_for_partitions() {
  local parent="$1" i pttype
  [[ -n "$parent" ]] || return 1
  refresh_partition_table "$parent"
  for i in $(seq 1 40); do
    partition_nodes_exist "$parent" && return 0
    # After settle, an unpartitioned filesystem has no PTTYPE. A GPT disk
    # whose p* nodes are late still has PTTYPE and must keep waiting.
    if ((i == 5)); then
      pttype="$(blkid -o value -s PTTYPE "$parent" 2>/dev/null || true)"
      if [[ -z "$pttype" ]]; then
        return 1
      fi
    fi
    sleep 0.1
    if ((i % 5 == 0)); then
      refresh_partition_table "$parent"
    fi
  done
  if [[ -b "$parent" ]] && command -v kpartx >/dev/null 2>&1; then
    if kpartx -a -s "$parent" >/dev/null 2>&1; then
      ATTACHED_KPARTX="${ATTACHED_KPARTX:-$parent}"
    fi
  fi
  refresh_partition_table "$parent"
  partition_nodes_exist "$parent"
}

disk_is_held() {
  local image="$1"
  [[ -n "$image" ]] || return 1
  if [[ -f "$image" ]] && command -v losetup >/dev/null 2>&1; then
    [[ -n "$(losetup -j "$image" 2>/dev/null || true)" ]] && return 0
  fi
  if command -v fuser >/dev/null 2>&1 && fuser "$image" >/dev/null 2>&1; then
    return 0
  fi
  if pgrep -af 'qemu-system|qemu-kvm' 2>/dev/null | grep -F -- "$image" >/dev/null; then
    return 0
  fi
  if pgrep -af qemu-nbd 2>/dev/null | grep -F -- "$image" >/dev/null; then
    return 0
  fi
  return 1
}

assert_disk_free_for_attach() {
  local image="$1" loops
  if disk_is_held "$image"; then
    loops="$(losetup -j "$image" 2>/dev/null || true)"
    die "Refusing to attach '$image': a process still holds it${loops:+ ($loops)}. Stop the VM completely, then: losetup -d <loop>; qemu-nbd --disconnect /dev/nbdN; umount ${RESCUE_MOUNT_ROOT%/}/<vm>."
  fi
}

cleanup_stale_rescue_mount() {
  local vm="$1" mp
  mp="$(rescue_mountpoint_for "$vm")"
  if grep -q " $mp " /proc/mounts 2>/dev/null; then
    warn "Stale rescue mount $mp found; unmounting leftover from a previous crash."
    umount "$mp" 2>/dev/null || umount -l "$mp" 2>/dev/null \
      || die "Could not unmount stale $mp. Manual: umount $mp; losetup -d <loop>; qemu-nbd --disconnect /dev/nbdN."
  fi
  rmdir "$mp" 2>/dev/null || true
}

# After a crash the guest image may still have a leftover loop. Detach it only
# when qemu is not holding the file; otherwise refuse with manual steps.
reclaim_stale_loop() {
  local image="$1" loop
  [[ -f "$image" ]] || return 0
  command -v losetup >/dev/null 2>&1 || return 0
  loop="$(losetup -j "$image" 2>/dev/null | awk -F: 'NR==1 {print $1}')"
  [[ -n "$loop" ]] || return 0
  if pgrep -af 'qemu-system|qemu-kvm' 2>/dev/null | grep -F -- "$image" >/dev/null; then
    die "Refusing to attach '$image': qemu still holds it ($loop). Stop the VM, then: losetup -d $loop."
  fi
  warn "Detaching stale loop $loop from $image (previous rescue crash)."
  losetup -d "$loop" \
    || die "Could not detach stale $loop. Manual: losetup -d $loop; qemu-nbd --disconnect /dev/nbdN."
}

activate_lvm_volume() {
  local spec="$1"
  command -v lvchange >/dev/null 2>&1 \
    || die "lvchange is required to activate LVM volume $spec."
  lvchange -ay "$spec" \
    || die "Could not activate LVM volume $spec."
  ATTACHED_LVM="$spec"
}

is_lvm_vg_lv() {
  [[ "$1" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ && "$1" != /* ]]
}

attach_block_device() {
  local path="$1"
  if command -v kpartx >/dev/null 2>&1 && kpartx -a -s "$path" >/dev/null 2>&1; then
    ATTACHED_KPARTX="$path"
  fi
  wait_for_partitions "$path" || true
  ATTACHED_PARENT="$path"
}

attach_disk_image() {
  local image="$1" nbd loop path
  ATTACHED_PARENT=""
  [[ -n "$image" ]] || die "attach_disk_image: empty image path."

  if is_lvm_vg_lv "$image"; then
    activate_lvm_volume "$image"
    path="/dev/$image"
    [[ -e "$path" ]] || path="/dev/mapper/${image//\//-}"
    [[ -e "$path" ]] || die "LVM volume $image did not appear after lvchange -ay."
    assert_disk_free_for_attach "$path"
    attach_block_device "$path"
    return 0
  fi

  assert_disk_free_for_attach "$image"

  if [[ -b "$image" ]]; then
    attach_block_device "$image"
    return 0
  fi
  [[ -f "$image" ]] || die "Disk image '$image' is not a file or block device."
  if is_qcow2_image "$image" || [[ "$image" == *.qcow2 ]]; then
    command -v qemu-nbd >/dev/null 2>&1 \
      || die "qemu-nbd is required to attach qcow2 images (install qemu-utils)."
    nbd="$(find_free_nbd)" || die "No free NBD device. Is the nbd kernel module loaded?"
    if [[ "$APPLY" == 1 ]]; then
      qemu-nbd --connect="$nbd" -f qcow2 --discard=unmap "$image" \
        || die "Could not attach '$image' via qemu-nbd. Is the VM fully stopped?"
    else
      qemu-nbd --connect="$nbd" --read-only -f qcow2 "$image" \
        || die "Could not attach '$image' read-only via qemu-nbd. Is the VM fully stopped?"
    fi
    ATTACHED_NBD="$nbd"
    sleep 0.5
    settle_udev
    wait_for_partitions "$nbd" || true
    ATTACHED_PARENT="$nbd"
    return 0
  fi
  if [[ "$APPLY" == 1 ]]; then
    loop="$(losetup -f --show -P "$image")" \
      || die "Could not attach '$image' via losetup. Is the VM fully stopped?"
  else
    loop="$(losetup -f --show -r -P "$image")" \
      || die "Could not attach '$image' read-only via losetup. Is the VM fully stopped?"
  fi
  ATTACHED_LOOP="$loop"
  settle_udev
  wait_for_partitions "$loop" || true
  ATTACHED_PARENT="$loop"
}

fstype_is_guest_root() {
  case "$1" in
    ext2|ext3|ext4|xfs|btrfs) return 0 ;;
    *) return 1 ;;
  esac
}

fstype_is_skipped() {
  case "$1" in
    vfat|fat|fat12|fat16|fat32|exfat|ntfs|swap|iso9660|udf) return 0 ;;
    *) return 1 ;;
  esac
}

disk_has_partition_table() {
  local parent="$1" pttype
  lsblk_disk_rows "$parent" | lsblk_has_child_rows "$parent" && return 0
  pttype="$(blkid -o value -s PTTYPE "$parent" 2>/dev/null || true)"
  [[ -n "$pttype" ]]
}

ro_mount_opts() {
  local fstype="$1"
  local base="ro,nosuid,nodev,noatime"
  case "$fstype" in
    ext2|ext3|ext4) printf '%s,noload\n' "$base" ;;
    xfs) printf '%s,norecovery\n' "$base" ;;
    btrfs) printf '%s,rescue=nologreplay\n' "$base" ;;
    *) printf '%s\n' "$base" ;;
  esac
}

blk_fstype() {
  local t
  t="$(lsblk -ln -no FSTYPE "$1" 2>/dev/null | head -n1)"
  if [[ -n "$t" ]]; then
    printf '%s\n' "$t"
    return 0
  fi
  blkid -o value -s TYPE "$1" 2>/dev/null | head -n1
}

fstype_is_ext() {
  case "$1" in
    ext2|ext3|ext4) return 0 ;;
    *) return 1 ;;
  esac
}

# True when the kernel has this block device mounted. Never fsck a mounted fs.
device_is_mounted() {
  local part="$1" resolved
  [[ -n "$part" ]] || return 1
  if command -v findmnt >/dev/null 2>&1; then
    [[ -n "$(findmnt -n --source "$part" 2>/dev/null || true)" ]] && return 0
  fi
  grep -qE "^${part}[[:space:]]" /proc/mounts 2>/dev/null && return 0
  resolved="$(readlink -f "$part" 2>/dev/null || true)"
  [[ -n "$resolved" && "$resolved" != "$part" ]] || return 1
  grep -qE "^${resolved}[[:space:]]" /proc/mounts 2>/dev/null
}

# e2fsck exit bits: 0 clean, 1/2 fixed, 4 uncorrected, 8+ operational.
e2fsck_outcome() {
  local rc="$1"
  if ! [[ "$rc" =~ ^[0-9]+$ ]]; then
    printf 'unknown\n'
    return 0
  fi
  ((rc == 0)) && { printf 'clean\n'; return 0; }
  if (( (rc & 8) != 0 || (rc & 16) != 0 || (rc & 32) != 0 || (rc & 128) != 0 )); then
    printf 'operational\n'
    return 0
  fi
  if (( (rc & 4) != 0 )); then
    printf 'uncorrected\n'
    return 0
  fi
  if (( (rc & 1) != 0 || (rc & 2) != 0 )); then
    printf 'fixed\n'
    return 0
  fi
  printf 'unknown\n'
}

# Overridable so tests can inject exit codes without a real e2fsck binary.
run_e2fsck() {
  e2fsck "$@"
}

# Offline e2fsck -fy, re-run until clean, capped at FSCK_MAX_PASSES.
# Dry-run reports only. Never runs against a mounted filesystem.
# Empty/unknown fstype still runs e2fsck (a damaged primary superblock hides TYPE).
fsck_ext_partition() {
  local part="$1" fstype="${2:-}" pass rc outcome
  [[ -n "$part" ]] || die "fsck_ext_partition: empty device."
  if [[ -z "$fstype" ]]; then
    fstype="$(blk_fstype "$part")"
  fi
  if [[ -z "$fstype" ]]; then
    printf 'Filesystem type of %s is unknown; running e2fsck anyway.\n' "$part"
  elif ! fstype_is_ext "$fstype"; then
    printf 'Skipping e2fsck on %s (fstype %s; only ext2/3/4).\n' "$part" "$fstype"
    return 0
  fi
  if device_is_mounted "$part"; then
    die "Refusing to fsck '$part': it is currently mounted. Never fsck a mounted filesystem."
  fi
  if [[ -n "${MOUNTPOINT:-}" ]] && guest_root_is_mounted "$MOUNTPOINT"; then
    die "Refusing to fsck '$part': guest root $MOUNTPOINT is still mounted."
  fi
  if [[ "$APPLY" != 1 ]]; then
    printf 'dry-run: would run e2fsck -fy on %s (up to %s passes)\n' "$part" "$FSCK_MAX_PASSES"
    return 0
  fi
  command -v e2fsck >/dev/null 2>&1 \
    || die "e2fsck is required to repair ext filesystems (install e2fsprogs)."
  rescue_log "Running e2fsck -fy on $part (up to $FSCK_MAX_PASSES passes)."
  for pass in $(seq 1 "$FSCK_MAX_PASSES"); do
    set +e
    run_e2fsck -fy "$part"
    rc=$?
    set -e
    outcome="$(e2fsck_outcome "$rc")"
    case "$outcome" in
      clean)
        printf 'e2fsck pass %s/%s: %s is clean (exit %s).\n' \
          "$pass" "$FSCK_MAX_PASSES" "$part" "$rc"
        return 0
        ;;
      fixed)
        printf 'e2fsck pass %s/%s: errors corrected on %s (exit %s).\n' \
          "$pass" "$FSCK_MAX_PASSES" "$part" "$rc"
        if ((pass == FSCK_MAX_PASSES)); then
          warn "e2fsck still reported corrected errors after $FSCK_MAX_PASSES passes on $part (exit $rc); filesystem is not fully clean."
          return 0
        fi
        ;;
      uncorrected)
        printf 'e2fsck pass %s/%s: uncorrected errors on %s (exit %s).\n' \
          "$pass" "$FSCK_MAX_PASSES" "$part" "$rc"
        if ((pass == FSCK_MAX_PASSES)); then
          die "e2fsck left uncorrected errors on $part after $FSCK_MAX_PASSES passes (exit $rc). Aborting rescue of '${CURRENT_VM:-unknown}'."
        fi
        warn "Retrying e2fsck on $part (pass $((pass + 1))/$FSCK_MAX_PASSES)."
        ;;
      operational)
        # Exit 8 is e2fsck's operational error: abort this VM, do not retry.
        if ((rc == 8)); then
          die "e2fsck aborted on $part (exit 8). Aborting rescue of '${CURRENT_VM:-unknown}'."
        fi
        die "e2fsck operational error on $part (exit $rc). Aborting rescue of '${CURRENT_VM:-unknown}'."
        ;;
      *)
        die "e2fsck returned unexpected exit $rc on $part. Aborting rescue of '${CURRENT_VM:-unknown}'."
        ;;
    esac
  done
}

console_log_shows_initramfs_fsck() {
  local log="$1"
  grep -qE 'RUN fsck MANUALLY|\(initramfs\)' <<<"$log"
}

rescue_fsck_repair_cmd() {
  printf 'sudo ./rescue-runner-disks.sh --apply --fsck-only --start --vm %s' "$1"
}

# timeout(1) cannot invoke a shell-function mock of incus (tests override it).
incus_console_show_log() {
  if [[ "$(type -t incus)" == function ]] || ! command -v timeout >/dev/null 2>&1; then
    incus console --show-log "$1" 2>/dev/null || true
  else
    timeout 15 incus console --show-log "$1" 2>/dev/null || true
  fi
}

incus_agent_ping() {
  if [[ "$(type -t incus)" == function ]] || ! command -v timeout >/dev/null 2>&1; then
    incus exec "$1" -- true >/dev/null 2>&1
  else
    timeout 15 incus exec "$1" -- true >/dev/null 2>&1
  fi
}

vm_console_log() {
  incus_console_show_log "$1"
}

vm_agent_reachable() {
  incus_agent_ping "$1"
}

vm_seconds_since_last_used() {
  local vm="$1" ts epoch now
  ts="$(incus list "$vm" --format json 2>/dev/null | jq -r '.[0].last_used_at // empty' 2>/dev/null || true)"
  [[ -n "$ts" && "$ts" != null && "$ts" != "0001-01-01T00:00:00Z" ]] || return 1
  epoch="$(date -d "$ts" +%s 2>/dev/null || true)"
  [[ "$epoch" =~ ^[0-9]+$ ]] || return 1
  now="$(date +%s)"
  printf '%s\n' "$((now - epoch))"
}

# RUNNING + agent down + console shows initramfs fsck. "RUN fsck MANUALLY"
# is enough immediately; a bare (initramfs) waits N minutes after last_used.
vm_is_stuck_in_initramfs_fsck() {
  local vm="$1" state log age
  state="$(vm_state "$vm")"
  [[ "$state" == RUNNING ]] || return 1
  vm_agent_reachable "$vm" && return 1
  log="$(vm_console_log "$vm")"
  grep -q 'RUN fsck MANUALLY' <<<"$log" && return 0
  console_log_shows_initramfs_fsck "$log" || return 1
  age="$(vm_seconds_since_last_used "$vm" || true)"
  if [[ "$age" =~ ^[0-9]+$ ]]; then
    ((age >= INITRAMFS_AGENT_GRACE_SECONDS))
  else
    return 0
  fi
}

list_candidate_partitions() {
  local parent="$1" name fstype label p base
  local -a labelled=() fs=() unknown=()
  while read -r name fstype label; do
    [[ -n "$name" && "$name" != "$parent" ]] || continue
    fstype_is_skipped "$fstype" && continue
    case "$label" in
      rootfs|root) labelled+=("$name") ;;
      *)
        if partition_has_root_name "$name"; then
          labelled+=("$name")
        elif fstype_is_guest_root "$fstype"; then
          fs+=("$name")
        else
          unknown+=("$name")
        fi
        ;;
    esac
  done < <(lsblk_disk_rows "$parent")

  if ((${#labelled[@]} + ${#fs[@]} + ${#unknown[@]} == 0)); then
    base="$(basename "$parent")"
    for p in "/dev/${base}p"* "/dev/mapper/${base}p"*; do
      [[ -e "$p" || -b "$p" ]] || continue
      [[ "$p" == *'*' ]] && continue
      fstype="$(blk_fstype "$p")"
      fstype_is_skipped "$fstype" && continue
      label="$(lsblk -nrno LABEL "$p" 2>/dev/null | head -n1 || true)"
      case "$label" in
        rootfs|root) labelled+=("$p") ;;
        *)
          if partition_has_root_name "$p"; then
            labelled+=("$p")
          elif fstype_is_guest_root "$fstype"; then
            fs+=("$p")
          else
            unknown+=("$p")
          fi
          ;;
      esac
    done
  fi

  for p in ${labelled[@]+"${labelled[@]}"} ${fs[@]+"${fs[@]}"} ${unknown[@]+"${unknown[@]}"}; do
    printf '%s\n' "$p"
  done
}

partition_looks_like_root() {
  local mp="$1"
  [[ -e "$mp/etc/os-release" || -d "$mp/opt/actions-runner" || -d "$mp/home/runner" ]]
}

partition_has_root_name() {
  local part="$1" label partlabel
  [[ -n "$part" ]] || return 1
  label="$(lsblk -nrno LABEL "$part" 2>/dev/null | head -n1 || true)"
  partlabel="$(lsblk -nrno PARTLABEL "$part" 2>/dev/null | head -n1 || true)"
  case "$label" in
    rootfs|root) return 0 ;;
  esac
  case "$partlabel" in
    rootfs|root) return 0 ;;
  esac
  return 1
}

try_mount_ro() {
  local src="$1" dest="$2" fstype="${3:-}" opts
  local -a optlist=()
  if fstype_is_guest_root "$fstype"; then
    opts="$(ro_mount_opts "$fstype")"
    optlist+=("${opts},nosymfollow" "$opts")
  else
    opts="$(ro_mount_opts ext4)"
    optlist+=("${opts},nosymfollow" "$opts")
    opts="$(ro_mount_opts xfs)"
    optlist+=("${opts},nosymfollow" "$opts")
    opts="$(ro_mount_opts btrfs)"
    optlist+=("${opts},nosymfollow" "$opts")
  fi
  for opts in "${optlist[@]}"; do
    if mount -o "$opts" "$src" "$dest" 2>/dev/null; then
      return 0
    fi
  done
  return 1
}

try_mount_rw() {
  local src="$1" dest="$2"
  local opts="rw,nosuid,nodev,noatime"
  if mount -o "${opts},nosymfollow" "$src" "$dest" 2>/dev/null; then
    return 0
  fi
  mount -o "$opts" "$src" "$dest"
}

# A read-write remount keeps noload/norecovery/nologreplay from the RO probe
# (ext4 then FITRIM returns EROFS; xfs/btrfs refuse the remount). Umount first.
# The dest may already be unmounted (fsck runs between the RO probe and rw).
mount_guest_rw() {
  local src="$1" dest="$2" opts
  if guest_root_is_mounted "$dest" || grep -q " $dest " /proc/mounts 2>/dev/null; then
    umount "$dest" \
      || die "Could not unmount $dest after the read-only probe (refusing lazy umount)."
  fi
  try_mount_rw "$src" "$dest" \
    || die "Could not mount $src read-write at $dest after the read-only probe."
  opts="$(awk -v mp="$dest" '$2==mp {print $4}' /proc/mounts | tail -n1)"
  [[ -n "$opts" ]] || die "apply mount $dest is missing from /proc/mounts."
  [[ ",$opts," == *,rw,* ]] || die "apply mount $dest is not read-write ($opts)."
  case ",$opts," in
    *,noload,*|*,norecovery,*|*,nologreplay,*)
      die "apply mount $dest kept a no-journal option ($opts). Never remount rw from a noload/norecovery/nologreplay probe."
      ;;
  esac
}

# Pick the guest root partition and leave it unmounted so e2fsck can run.
# Prefer a candidate that RO-mounts and looks like root. If none do, fall
# back in order: filesystem/GPT label rootfs|root; an ext partition that
# mounted but did not look like root; the only remaining non-vfat/non-swap
# partition. A damaged superblock or unlinked /etc must still reach e2fsck.
select_rootfs_partition() {
  local parent="${ATTACHED_PARENT:-}" mp="${MOUNTPOINT:-}" part fstype
  local labelled_part="" mounted_not_root=""
  local -a parts=() usable=()
  [[ -n "$parent" ]] || die "select_rootfs_partition: disk is not attached (empty ATTACHED_PARENT)."
  [[ -n "$mp" ]] || die "select_rootfs_partition: MOUNTPOINT is empty."
  wait_for_partitions "$parent" || true
  mapfile -t parts < <(list_candidate_partitions "$parent")
  if ((${#parts[@]} == 0)); then
    if disk_has_partition_table "$parent"; then
      die "Found a partition table on $parent but no usable guest root (skipping vfat/swap; waited for ${parent}p*)."
    fi
    parts=("$parent")
  fi
  for part in "${parts[@]}"; do
    [[ -n "$part" ]] || continue
    fstype="$(blk_fstype "$part")"
    fstype_is_skipped "$fstype" && continue
    usable+=("$part")
    if partition_has_root_name "$part"; then
      [[ -n "$labelled_part" ]] || labelled_part="$part"
    fi
    if try_mount_ro "$part" "$mp" "$fstype"; then
      if partition_looks_like_root "$mp"; then
        umount "$mp" \
          || die "Could not unmount $mp after the read-only probe (refusing lazy umount before fsck)."
        ATTACHED_PARTITION="$part"
        return 0
      fi
      umount "$mp" 2>/dev/null || umount -l "$mp" 2>/dev/null || true
      if fstype_is_ext "$fstype" || [[ -z "$fstype" ]]; then
        [[ -n "$mounted_not_root" ]] || mounted_not_root="$part"
      fi
    fi
  done
  if [[ -n "$labelled_part" ]]; then
    warn "No candidate looked like a guest root; using labelled rootfs/root partition $labelled_part for fsck."
    ATTACHED_PARTITION="$labelled_part"
    return 0
  fi
  if [[ -n "$mounted_not_root" ]]; then
    warn "No candidate looked like a guest root; using ext filesystem $mounted_not_root that mounted read-only for fsck."
    ATTACHED_PARTITION="$mounted_not_root"
    return 0
  fi
  if ((${#usable[@]} == 1)); then
    warn "No candidate looked like a guest root; using the only remaining non-vfat, non-swap partition ${usable[0]} for fsck."
    ATTACHED_PARTITION="${usable[0]}"
    return 0
  fi
  die "Could not find a guest root filesystem on $parent."
}

mount_guest_root() {
  local parent="${ATTACHED_PARENT:-}" mp fstype
  [[ -n "$parent" ]] || die "mount_guest_root: disk is not attached (empty ATTACHED_PARENT)."
  [[ -n "$CURRENT_VM" ]] || die "mount_guest_root: CURRENT_VM is empty."
  mp="$(rescue_mountpoint_for "$CURRENT_VM")"
  mkdir -p "$mp" || die "Could not create mountpoint $mp (is /run full?)."
  MOUNTPOINT="$mp"
  ATTACHED_PARTITION=""

  select_rootfs_partition
  [[ -n "$ATTACHED_PARTITION" ]] \
    || die "mount_guest_root: no guest root partition selected."
  fstype="$(blk_fstype "$ATTACHED_PARTITION")"
  fsck_ext_partition "$ATTACHED_PARTITION" "$fstype"

  if [[ "$FSCK_ONLY" == 1 ]]; then
    return 0
  fi
  if [[ "$APPLY" == 1 ]]; then
    mount_guest_rw "$ATTACHED_PARTITION" "$mp"
    return 0
  fi
  if try_mount_ro "$ATTACHED_PARTITION" "$mp" "$fstype"; then
    return 0
  fi
  printf 'dry-run: would run e2fsck -fy; cannot preview cleanup\n'
}

# ---------------------------------------------------------------------------
# Guest cleanup against a mounted root
# ---------------------------------------------------------------------------
warn_skip_unsafe_guest_path() {
  local path="$1" rel="$2"
  path_is_safe_under_mount "$MOUNTPOINT" "$path" && return 0
  warn "Skipping $rel: symlink escape or path is outside $MOUNTPOINT."
  return 1
}

plan_or_rm_tree_contents() {
  local path="$1" kind="${2:-tree}"
  is_protected_guest_path "$path" && {
    warn "refusing to touch protected path $path"
    return 1
  }
  warn_skip_unsafe_guest_path "$path" "$path" || return 1
  if [[ ! -e "$path" ]]; then
    return 0
  fi
  if [[ "$APPLY" != 1 ]]; then
    printf 'dry-run: would remove %s (%s)\n' "$path" "$kind"
    return 0
  fi
  printf 'removing %s\n' "$path"
  if [[ -d "$path" ]]; then
    find -P "$path" -xdev -mindepth 1 -maxdepth 1 -exec rm -rf -- {} +
  else
    rm -f -- "$path"
  fi
}

wipe_allowlisted_dir() {
  local guest="$1" rel="$2" path
  is_allowlisted_relpath "$rel" || die "Internal error: '$rel' is not allowlisted."
  path="$(guest_abs "$guest" "$rel")"
  is_protected_guest_path "$path" && die "Refusing to wipe protected path $path."
  [[ -e "$path" ]] || return 0
  warn_skip_unsafe_guest_path "$path" "$rel" || return 0
  [[ -d "$path" ]] || return 0
  plan_or_rm_tree_contents "$path" "allowlisted $rel"
}

clean_apt_archives() {
  local guest="$1" path
  path="$(guest_abs "$guest" /var/cache/apt/archives)"
  [[ -d "$path" ]] || return 0
  warn_skip_unsafe_guest_path "$path" /var/cache/apt/archives || return 0
  if [[ "$APPLY" != 1 ]]; then
    printf 'dry-run: would delete *.deb under %s\n' "$path"
    return 0
  fi
  find -P "$path" -xdev -maxdepth 1 -type f -name '*.deb' -delete 2>/dev/null || true
  if [[ -d "$path/partial" ]]; then
    if warn_skip_unsafe_guest_path "$path/partial" /var/cache/apt/archives/partial; then
      find -P "$path/partial" -xdev -mindepth 1 -delete 2>/dev/null || true
    fi
  fi
  printf 'cleaned apt archives under %s\n' "$path"
}

clean_journals() {
  local guest="$1" path
  path="$(guest_abs "$guest" /var/log/journal)"
  [[ -d "$path" ]] || return 0
  warn_skip_unsafe_guest_path "$path" /var/log/journal || return 0
  if [[ "$APPLY" != 1 ]]; then
    printf 'dry-run: would delete journal files older than %s days under %s\n' \
      "$JOURNAL_MAX_AGE_DAYS" "$path"
    return 0
  fi
  find -P "$path" -xdev -type f -mtime "+${JOURNAL_MAX_AGE_DAYS}" -delete 2>/dev/null || true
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
  local guest="${1:-$MOUNTPOINT}" vm="${2:-${CURRENT_VM:-offline}}"
  assert_guest_mounted
  [[ "$guest" == "$MOUNTPOINT" ]] \
    || die "rescue_guest_root: guest root '$guest' does not match MOUNTPOINT '$MOUNTPOINT'."
  wipe_allowlisted_dir "$guest" /opt/actions-runner/_work
  wipe_allowlisted_dir "$guest" /opt/actions-runner/_diag
  wipe_allowlisted_dir "$guest" /home/runner/work
  if [[ -d "$(guest_abs "$guest" /opt/hostedtoolcache)" ]]; then
    if warn_skip_unsafe_guest_path "$(guest_abs "$guest" /opt/hostedtoolcache)" /opt/hostedtoolcache; then
      if [[ "$APPLY" == 1 ]]; then
        clean_cache_versions "$(guest_abs "$guest" /opt/hostedtoolcache)" "$CACHE_MAX_AGE_DAYS" 0
      else
        printf 'dry-run: would prune old versions under %s\n' \
          "$(guest_abs "$guest" /opt/hostedtoolcache)"
      fi
    fi
  fi
  clean_apt_archives "$guest"
  clean_journals "$guest"
  report_skipped_docker "$guest" "$vm"
}

# ---------------------------------------------------------------------------
# Per-VM rescue
# ---------------------------------------------------------------------------
prepare_vm_for_attach() {
  local vm="$1" state
  state="$(vm_state "$vm")"
  case "$state" in
    STOPPED) return 0 ;;
    RUNNING)
      if vm_is_stuck_in_initramfs_fsck "$vm"; then
        RESTART_AFTER_FSCK=1
        if [[ "$APPLY" != 1 ]]; then
          printf 'dry-run: would force-stop initramfs-fsck stuck VM %s, run e2fsck -fy, then start and wait for the agent.\n' "$vm"
          printf '    %s\n' "$(rescue_fsck_repair_cmd "$vm")"
          return 2
        fi
        rescue_log "Force-stopping initramfs-fsck stuck VM $vm."
        incus stop "$vm" --force \
          || die "incus stop --force failed for stuck VM '$vm'; refusing to attach a disk that may still be in use."
        LEFT_STOPPED_HINT="$vm"
        return 0
      fi
      warn "Skipping '$vm': it is RUNNING. Use: sudo ./cleanup-runner-disks.sh --vm $vm"
      return 2
      ;;
    ERROR)
      if [[ "$APPLY" != 1 ]]; then
        printf 'dry-run: would force-stop ERROR VM %s, then attach only if state becomes STOPPED.\n' "$vm"
        return 2
      fi
      rescue_log "Force-stopping ERROR VM $vm."
      incus stop "$vm" --force \
        || die "incus stop --force failed for '$vm'; refusing to attach a disk that may still be in use."
      return 0
      ;;
    *)
      warn "Skipping '$vm': state is ${state:-unknown} (need STOPPED, ERROR with --apply, or a RUNNING VM stuck in initramfs fsck)."
      return 2
      ;;
  esac
}

require_stopped_for_attach() {
  local vm="$1" state
  state="$(vm_state "$vm")"
  [[ "$state" == STOPPED ]] \
    || die "'$vm' is ${state:-unknown}; refusing to attach (must be exactly STOPPED)."
}

start_vm_after_rescue() {
  local vm="$1" service
  rescue_log "Starting $vm after rescue."
  incus start "$vm" || die "incus start failed for '$vm' after rescue."
  LEFT_STOPPED_HINT=""
  local tries=90
  until incus_agent_ping "$vm"; do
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

trim_pool_and_report() {
  local pool="${ATTACHED_POOL:-}" pool_dir
  [[ -n "$pool" ]] || return 0
  pool_dir="$INCUS_STORAGE_ROOT/$pool"
  if [[ -d "$pool_dir" ]] && command -v fstrim >/dev/null 2>&1; then
    fstrim -v "$pool_dir" || warn "fstrim failed on pool mount $pool_dir."
  fi
  print_pool_backing_usage After "$pool"
}

rescue_vm() {
  local vm="$1" state disk rc start_after
  CURRENT_VM="$vm"
  RESTART_AFTER_FSCK=0
  LEFT_STOPPED_HINT=""
  assert_owned_runner_vm "$vm"
  state="$(vm_state "$vm")"
  rescue_log "Target VM: $vm (state ${state:-unknown})"
  print_host_df Before

  prepare_vm_for_attach "$vm" && rc=0 || rc=$?
  ((rc != 2)) || return 0

  # Do not wrap find_vm_disk in $(...): it sets ATTACHED_POOL in this shell.
  find_vm_disk "$vm" >/dev/null || {
    warn "Could not locate the root disk for '$vm' under $INCUS_STORAGE_ROOT."
    emit_left_stopped_hint
    return 1
  }
  disk="$VM_DISK_IMAGE"
  [[ -n "$disk" ]] || {
    warn "Could not locate the root disk for '$vm' under $INCUS_STORAGE_ROOT."
    emit_left_stopped_hint
    return 1
  }
  printf 'Disk image: %s\n' "$disk"
  print_pool_backing_usage Before "${ATTACHED_POOL:-}"

  cleanup_stale_rescue_mount "$vm"
  reclaim_stale_loop "$disk"
  require_stopped_for_attach "$vm"
  assert_disk_free_for_attach "$disk"

  # Set attach globals in this shell. Do not wrap these in $(...).
  attach_disk_image "$disk"
  mount_guest_root
  if [[ "$FSCK_ONLY" == 1 ]]; then
    if [[ "$APPLY" == 1 ]]; then
      printf 'fsck-only: repaired %s; skipped allowlisted cleanup and fstrim.\n' \
        "${ATTACHED_PARTITION:-?}"
    else
      printf 'fsck-only: would repair %s; skipped allowlisted cleanup and fstrim.\n' \
        "${ATTACHED_PARTITION:-?}"
    fi
  elif guest_root_is_mounted "$MOUNTPOINT"; then
    printf 'Mounted %s at %s\n' "${ATTACHED_PARTITION:-?}" "$MOUNTPOINT"
    assert_guest_mounted
    rescue_guest_root "$MOUNTPOINT" "$vm"

    if [[ "$APPLY" == 1 ]]; then
      # ext4 only exposes deleted blocks to FITRIM after the journal commits.
      sync -f "$MOUNTPOINT" || warn "sync -f failed on $MOUNTPOINT; fstrim may not reclaim the deletions."
      if command -v fstrim >/dev/null 2>&1; then
        fstrim -v "$MOUNTPOINT" || warn "fstrim failed on $MOUNTPOINT; the sparse pool file may not shrink until the VM is trimmed later."
      else
        warn "fstrim is not installed; released guest blocks may stay allocated in the pool file."
      fi
      trim_pool_and_report
    else
      printf 'dry-run: would fstrim %s and the Incus pool mount\n' "$MOUNTPOINT"
    fi
  elif [[ "$APPLY" == 1 ]]; then
    die "Could not mount ${ATTACHED_PARTITION:-the guest root} after fsck."
  fi

  detach_disk
  print_host_df After

  start_after="$START_AFTER"
  ((RESTART_AFTER_FSCK == 1)) && start_after=1
  if [[ "$APPLY" == 1 && "$start_after" == 1 ]]; then
    start_vm_after_rescue "$vm"
  elif [[ "$start_after" == 1 ]]; then
    printf 'dry-run: would start %s after rescue.\n' "$vm"
  fi
}

rescue_all_owned() {
  local vm found=0 failed=0 rc
  local -a instances=()
  mapfile -t instances < <(discover_owned_runner_vms)
  for vm in "${instances[@]}"; do
    [[ -n "$vm" ]] || continue
    found=1
    # Foreground subshell, not `if ( )` (that disables set -e) and not
    # `( ) & wait` (SIGINT is ignored in the background; SIGTERM orphans it).
    set +e
    (
      set -e
      trap detach_disk EXIT
      trap 'exit 143' TERM INT HUP
      rescue_vm "$vm"
    )
    rc=$?
    set -e
    if ((rc == 0)); then
      :
    else
      warn "Rescue of '$vm' failed."
      failed=1
    fi
  done
  [[ "$found" == 1 ]] || warn "No provisioner-owned runner VMs were found in the current Incus project."
  ((failed == 0))
}

main() {
  parse_args "$@"
  require_rescue_privileges
  trap detach_disk EXIT
  command -v incus >/dev/null 2>&1 || die "Incus is not installed."
  incus admin waitready --timeout=60
  warn_near_zero_space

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
