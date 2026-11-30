#!/usr/bin/env bash
set -Eeuo pipefail

# Unit tests for offline rescue and host free-space prevention.
# Never touches Incus, qemu-nbd, or a real runner except an optional
# throwaway ext4 loop image created in $WORK.
#
#   ./tests/rescue-runner-disks.test.sh

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

# The real ext4 loop e2e needs root for losetup/mount. Re-exec under sudo
# when passwordless sudo is available so a normal `./tests/*.test.sh` run
# covers attach/detach, not only the stubbed path.
if [[ $EUID -ne 0 ]] && command -v sudo >/dev/null 2>&1 && sudo -n true 2>/dev/null; then
  exec sudo -n -- "$0" "$@"
fi

# shellcheck source=/dev/null
source "$SCRIPT_DIR/rescue-runner-disks.sh"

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
trap 'detach_disk 2>/dev/null || true; rm -rf -- "$WORK"' EXIT

RESCUE_MOUNT_ROOT="$WORK/rescue-mnt"
mkdir -p "$RESCUE_MOUNT_ROOT"

# Tests use a directory tree, not a kernel mount.
guest_root_is_mounted() { [[ -n "$1" && -d "$1" ]]; }

make_guest() {
  local root="$1"
  mkdir -p \
    "$root/opt/actions-runner/_work/job/checkout" \
    "$root/opt/actions-runner/_work/_temp/old" \
    "$root/opt/actions-runner/_work/_actions/actions/checkout/v4" \
    "$root/opt/actions-runner/_work/_tool/node/20.0.0" \
    "$root/opt/actions-runner/_diag" \
    "$root/opt/hostedtoolcache/node/18.20.0/x64/bin" \
    "$root/opt/hostedtoolcache/node/20.11.1/x64/bin" \
    "$root/var/cache/apt/archives" \
    "$root/var/log/journal/machine" \
    "$root/var/lib/docker/volumes/keepme/_data" \
    "$root/var/lib/docker/overlay2/layer" \
    "$root/etc" \
    "$root/home/runner/work/forgejo-job"
  printf 'ubuntu\n' >"$root/etc/os-release"
  printf 'secret-runner\n' >"$root/opt/actions-runner/.runner"
  printf 'secret-creds\n' >"$root/opt/actions-runner/.credentials"
  printf 'secret-rsa\n' >"$root/opt/actions-runner/.credentials_rsaparams"
  printf 'actions.runner.org.vm.service\n' >"$root/opt/actions-runner/.service"
  echo job >"$root/opt/actions-runner/_work/job/checkout/file"
  echo tmp >"$root/opt/actions-runner/_work/_temp/old/x"
  echo act >"$root/opt/actions-runner/_work/_actions/actions/checkout/v4/action.yml"
  echo tool >"$root/opt/actions-runner/_work/_tool/node/20.0.0/bin"
  echo log >"$root/opt/actions-runner/_diag/worker.log"
  echo fj >"$root/home/runner/work/forgejo-job/file"
  echo oldnode >"$root/opt/hostedtoolcache/node/18.20.0/x64/bin/node"
  echo newnode >"$root/opt/hostedtoolcache/node/20.11.1/x64/bin/node"
  touch "$root/opt/hostedtoolcache/node/18.20.0/x64.complete" \
    "$root/opt/hostedtoolcache/node/20.11.1/x64.complete"
  echo deb >"$root/var/cache/apt/archives/pkg.deb"
  echo keep >"$root/var/cache/apt/archives/lock"
  echo journal >"$root/var/log/journal/machine/system.journal"
  echo vol >"$root/var/lib/docker/volumes/keepme/_data/data"
  echo layer >"$root/var/lib/docker/overlay2/layer/diff"
}

echo "== allowlist and protected paths =="

check "runner _work is allowlisted" is_allowlisted_relpath /opt/actions-runner/_work
check "_diag is allowlisted" is_allowlisted_relpath /opt/actions-runner/_diag
check "forgejo work is allowlisted" is_allowlisted_relpath /home/runner/work
check "hostedtoolcache is allowlisted" is_allowlisted_relpath /opt/hostedtoolcache
check "apt archives are allowlisted" is_allowlisted_relpath /var/cache/apt/archives
check "journals are allowlisted" is_allowlisted_relpath /var/log/journal
check_not "/etc is not allowlisted" is_allowlisted_relpath /etc
check_not "the runner install dir is not allowlisted" is_allowlisted_relpath /opt/actions-runner
check_not "docker volumes are not allowlisted" is_allowlisted_relpath /var/lib/docker/volumes
check "runner credentials are protected" is_protected_guest_path /mnt/opt/actions-runner/.credentials
check "runner registration is protected" is_protected_guest_path /mnt/opt/actions-runner/.runner
check "docker volumes are protected" is_protected_guest_path /mnt/var/lib/docker/volumes/keepme/_data
check_not "a workspace path is not protected" is_protected_guest_path /mnt/opt/actions-runner/_work/job

echo
echo "== deletion guards =="

if ( guest_abs "" /opt/actions-runner/_work ) >/dev/null 2>&1; then
  fail "guest_abs refuses an empty root"
else
  pass "guest_abs refuses an empty root"
fi

MOUNTPOINT=""
if ( assert_guest_mounted ) >/dev/null 2>&1; then
  fail "assert_guest_mounted refuses an empty MOUNTPOINT"
else
  pass "assert_guest_mounted refuses an empty MOUNTPOINT"
fi

MOUNTPOINT=/opt/actions-runner
if ( assert_guest_mounted ) >/dev/null 2>&1; then
  fail "assert_guest_mounted refuses a host path"
else
  pass "assert_guest_mounted refuses a host path"
fi

MOUNTPOINT=/tmp
if ( assert_guest_mounted ) >/dev/null 2>&1; then
  fail "assert_guest_mounted refuses a path outside RESCUE_MOUNT_ROOT"
else
  pass "assert_guest_mounted refuses a path outside RESCUE_MOUNT_ROOT"
fi

check_eq "mountpoint is deterministic per VM" \
  "$RESCUE_MOUNT_ROOT/selee-trotter-01" "$(rescue_mountpoint_for selee-trotter-01)"
check_not "rescue does not use \$\$ in the mount path" \
  grep -q '\$\$' "$SCRIPT_DIR/rescue-runner-disks.sh"

check_not "attach_disk_image is not captured with \$( )" \
  grep -E '\$\([[:space:]]*attach_disk_image' "$SCRIPT_DIR/rescue-runner-disks.sh"
check_not "mount_guest_root is not captured with \$( )" \
  grep -E '\$\([[:space:]]*mount_guest_root' "$SCRIPT_DIR/rescue-runner-disks.sh"
check_not "find_vm_disk is not assigned from a subshell in rescue_vm" \
  grep -E 'disk="\$\(find_vm_disk' "$SCRIPT_DIR/rescue-runner-disks.sh"
check "rescue_vm calls attach_disk_image as a statement" \
  grep -qE '^[[:space:]]*attach_disk_image ' "$SCRIPT_DIR/rescue-runner-disks.sh"
check "rescue_vm calls mount_guest_root as a statement" \
  grep -qE '^[[:space:]]*mount_guest_root$' "$SCRIPT_DIR/rescue-runner-disks.sh"

echo
echo "== dry-run writes nothing =="

GUEST="$RESCUE_MOUNT_ROOT/dry-guest"
make_guest "$GUEST"
MOUNTPOINT="$GUEST"
APPLY=0
DRY_OUT="$(rescue_guest_root "$GUEST" dry-vm 2>&1)"
check "dry-run mentions _work" grep -q '_work' <<<"$DRY_OUT"
check "dry-run leaves the workspace" test -f "$GUEST/opt/actions-runner/_work/job/checkout/file"
check "dry-run leaves credentials" test -f "$GUEST/opt/actions-runner/.credentials"
check "dry-run leaves the apt deb" test -f "$GUEST/var/cache/apt/archives/pkg.deb"
check "dry-run leaves docker volumes" test -f "$GUEST/var/lib/docker/volumes/keepme/_data/data"
check "dry-run reports skipped Docker internals" grep -q 'Skipping Docker internals' <<<"$DRY_OUT"

echo
echo "== apply deletes only the allowlist =="

GUEST="$RESCUE_MOUNT_ROOT/apply-guest"
make_guest "$GUEST"
MOUNTPOINT="$GUEST"
touch -d '60 days ago' \
  "$GUEST/opt/hostedtoolcache/node/18.20.0" \
  "$GUEST/opt/hostedtoolcache/node/18.20.0/x64.complete" \
  "$GUEST/opt/hostedtoolcache/node/18.20.0/x64/bin/node"
touch -d '9 days ago' "$GUEST/var/log/journal/machine/system.journal"

APPLY=1
APPLY_OUT="$(rescue_guest_root "$GUEST" apply-vm 2>&1)"
check "apply removes the GitHub workspace" test ! -e "$GUEST/opt/actions-runner/_work/job"
check "apply removes _temp" test ! -e "$GUEST/opt/actions-runner/_work/_temp"
check "apply removes _actions" test ! -e "$GUEST/opt/actions-runner/_work/_actions"
check "apply removes _tool" test ! -e "$GUEST/opt/actions-runner/_work/_tool"
check "apply removes _diag logs" test ! -e "$GUEST/opt/actions-runner/_diag/worker.log"
check "apply removes the Forgejo workspace" test ! -e "$GUEST/home/runner/work/forgejo-job"
check "apply deletes apt debs" test ! -e "$GUEST/var/cache/apt/archives/pkg.deb"
check "apply leaves non-deb apt files" test -f "$GUEST/var/cache/apt/archives/lock"
check "apply deletes old journals" test ! -e "$GUEST/var/log/journal/machine/system.journal"
check "apply preserves .runner" test -f "$GUEST/opt/actions-runner/.runner"
check "apply preserves .credentials" test -f "$GUEST/opt/actions-runner/.credentials"
check "apply preserves .credentials_rsaparams" test -f "$GUEST/opt/actions-runner/.credentials_rsaparams"
check "apply preserves .service" test -f "$GUEST/opt/actions-runner/.service"
check "apply preserves docker volumes" test -f "$GUEST/var/lib/docker/volumes/keepme/_data/data"
check "apply preserves docker overlay" test -f "$GUEST/var/lib/docker/overlay2/layer/diff"
check "apply preserves /etc/os-release" test -f "$GUEST/etc/os-release"
check "apply prunes the stale hostedtoolcache version" test ! -d "$GUEST/opt/hostedtoolcache/node/18.20.0"
check "apply keeps the newest hostedtoolcache version" \
  test -f "$GUEST/opt/hostedtoolcache/node/20.11.1/x64/bin/node"
check "apply reports that Docker was skipped" grep -q 'Skipping Docker internals' <<<"$APPLY_OUT"
check "credentials files still contain their original data" \
  grep -qx 'secret-creds' "$GUEST/opt/actions-runner/.credentials"

echo
echo "== allowlist enforcement =="

if ( wipe_allowlisted_dir "$GUEST" /etc ) >/dev/null 2>&1; then
  fail "wiping /etc is rejected"
else
  pass "wiping /etc is rejected"
fi
check "/etc/os-release survived the rejected wipe" test -f "$GUEST/etc/os-release"

PROTECTED_OUT="$(plan_or_rm_tree_contents "$GUEST/opt/actions-runner/.credentials" 2>&1 || true)"
check "plan_or_rm refuses credentials" grep -q 'protected path' <<<"$PROTECTED_OUT"
check "credentials still exist after the refused wipe" test -f "$GUEST/opt/actions-runner/.credentials"

echo
echo "== symlink escape =="

SYM="$RESCUE_MOUNT_ROOT/symlink-guest"
mkdir -p "$SYM/opt/actions-runner" "$WORK/host-escape"
echo SECRET >"$WORK/host-escape/file"
ln -s "$WORK/host-escape" "$SYM/opt/actions-runner/_work"
MOUNTPOINT="$SYM"
APPLY=1
check_not "a symlinked _work is not a safe guest path" \
  path_is_safe_under_mount "$SYM" "$SYM/opt/actions-runner/_work"
SYM_OUT="$(wipe_allowlisted_dir "$SYM" /opt/actions-runner/_work 2>&1)"
check "wipe warns when skipping a symlinked allowlisted path" \
  grep -q 'Skipping /opt/actions-runner/_work' <<<"$SYM_OUT"
check "the symlink escape target was not deleted" test -f "$WORK/host-escape/file"
check "find -P is used for guest walks" grep -qE 'find -P' "$SCRIPT_DIR/rescue-runner-disks.sh"
check "guest mounts request nosymfollow" grep -q 'nosymfollow' "$SCRIPT_DIR/rescue-runner-disks.sh"

echo
echo "== owned-only guard =="

INCUS_LOG="$WORK/incus.log"
incus() {
  printf '%s\n' "$*" >>"$INCUS_LOG"
  case "$*" in
    "info selee-trotter-01"|"info lux-poro-01"|"info loop-vm"|"info stub-vm") return 0 ;;
    "info foreign-vm") return 0 ;;
    "info missing-vm") return 1 ;;
    "config get selee-trotter-01 user.seele.role") printf 'github-runner-v1\n' ;;
    "config get lux-poro-01 user.seele.role") printf 'forgejo-runner-v1\n' ;;
    "config get loop-vm user.seele.role"|"config get stub-vm user.seele.role") printf 'github-runner-v1\n' ;;
    "config get foreign-vm user.seele.role") printf '\n' ;;
    "stop error-vm --force") return 1 ;;
    "config device get loop-vm root pool"|"config device get stub-vm root pool") printf 'seele-cow\n' ;;
    "list loop-vm --format csv -c s"|"list stub-vm --format csv -c s") printf 'STOPPED\n' ;;
    *) return 0 ;;
  esac
}

check "an owned GitHub runner is accepted" assert_owned_runner_vm selee-trotter-01
check "an owned Forgejo runner is accepted" assert_owned_runner_vm lux-poro-01
if ( assert_owned_runner_vm foreign-vm ) >/dev/null 2>&1; then
  fail "an unmarked VM is refused"
else
  pass "an unmarked VM is refused"
fi
if ( assert_owned_runner_vm missing-vm ) >/dev/null 2>&1; then
  fail "a missing VM is refused"
else
  pass "a missing VM is refused"
fi

echo
echo "== never act on RUNNING VMs =="

vm_state() {
  case "$1" in
    busy-vm|idle-vm) printf 'RUNNING\n' ;;
    error-vm) printf 'ERROR\n' ;;
    still-error) printf 'ERROR\n' ;;
    *) printf 'STOPPED\n' ;;
  esac
}

BUSY_OUT="$(prepare_vm_for_attach busy-vm 2>&1)" && BUSY_RC=0 || BUSY_RC=$?
check_eq "a running VM is skipped" "2" "$BUSY_RC"
check "the skip points at cleanup-runner-disks.sh" grep -q 'cleanup-runner-disks.sh' <<<"$BUSY_OUT"

IDLE_OUT="$(prepare_vm_for_attach idle-vm 2>&1)" && IDLE_RC=0 || IDLE_RC=$?
check_eq "an idle running VM is also skipped" "2" "$IDLE_RC"
check "an idle running VM also points at cleanup-runner-disks.sh" \
  grep -q 'cleanup-runner-disks.sh' <<<"$IDLE_OUT"
check_not "rescue does not stop idle running VMs" \
  grep -q 'idle running' "$SCRIPT_DIR/rescue-runner-disks.sh"

APPLY=0
ERROR_OUT="$(prepare_vm_for_attach error-vm 2>&1)" && ERROR_RC=0 || ERROR_RC=$?
check_eq "dry-run does not force-stop an ERROR VM" "2" "$ERROR_RC"
check "dry-run would force-stop an ERROR VM" grep -q 'would force-stop ERROR VM' <<<"$ERROR_OUT"

APPLY=1
if ( prepare_vm_for_attach error-vm ) >/dev/null 2>&1; then
  fail "a failed incus stop --force is not swallowed"
else
  pass "a failed incus stop --force is not swallowed"
fi

if ( require_stopped_for_attach still-error ) >/dev/null 2>&1; then
  fail "attach requires exactly STOPPED"
else
  pass "attach requires exactly STOPPED"
fi

_real_stuck="$(declare -f vm_is_stuck_in_initramfs_fsck)"
_real_incus_fn="$(declare -f incus)"
vm_is_stuck_in_initramfs_fsck() {
  [[ "$1" == stuck-vm ]]
}
vm_state() {
  case "$1" in
    busy-vm|idle-vm|stuck-vm) printf 'RUNNING\n' ;;
    error-vm) printf 'ERROR\n' ;;
    still-error) printf 'ERROR\n' ;;
    *) printf 'STOPPED\n' ;;
  esac
}
incus() {
  printf '%s\n' "$*" >>"$INCUS_LOG"
  case "$*" in
    "stop stuck-vm --force") return 0 ;;
    "stop error-vm --force") return 1 ;;
    *) return 0 ;;
  esac
}

APPLY=0
STUCK_OUT="$(prepare_vm_for_attach stuck-vm 2>&1)" && STUCK_RC=0 || STUCK_RC=$?
check_eq "dry-run does not force-stop an initramfs-fsck stuck VM" "2" "$STUCK_RC"
check "dry-run would force-stop an initramfs-fsck stuck VM" \
  grep -q 'would force-stop initramfs-fsck stuck VM' <<<"$STUCK_OUT"
check "dry-run prints the fsck-only repair command for a stuck VM" \
  grep -q -- '--apply --fsck-only --start --vm stuck-vm' <<<"$STUCK_OUT"

APPLY=1
: >"$INCUS_LOG"
prepare_vm_for_attach stuck-vm >/dev/null && STUCK_APPLY_RC=0 || STUCK_APPLY_RC=$?
check_eq "apply force-stop of a stuck VM succeeds" "0" "$STUCK_APPLY_RC"
check "apply force-stops an initramfs-fsck stuck VM" \
  grep -q 'stop stuck-vm --force' "$INCUS_LOG"
check_eq "apply marks a stuck VM to restart after fsck" "1" "$RESTART_AFTER_FSCK"
check_eq "force-stop of a stuck VM records a STOPPED hint" "stuck-vm" "$LEFT_STOPPED_HINT"
HINT_DIE_OUT="$(
  LEFT_STOPPED_HINT=stuck-vm
  die 'later failure after force-stop' 2>&1
)" && HINT_DIE_RC=0 || HINT_DIE_RC=$?
check_eq "die after a stuck force-stop still exits 1" "1" "$HINT_DIE_RC"
check "die after a stuck force-stop prints the original error" \
  grep -q 'later failure after force-stop' <<<"$HINT_DIE_OUT"
check "die after a stuck force-stop says how to start the VM" \
  grep -q 'VM left STOPPED; after fixing run: incus start stuck-vm' <<<"$HINT_DIE_OUT"
LEFT_STOPPED_HINT=""

APPLY=0
RESTART_AFTER_FSCK=0
HEALTHY_OUT="$(prepare_vm_for_attach busy-vm 2>&1)" && HEALTHY_RC=0 || HEALTHY_RC=$?
check_eq "a healthy running VM is still skipped" "2" "$HEALTHY_RC"
check "a healthy running VM still points at cleanup-runner-disks.sh" \
  grep -q 'cleanup-runner-disks.sh' <<<"$HEALTHY_OUT"
eval "$_real_stuck"
eval "$_real_incus_fn"

echo
echo "== detach trap on failure =="

TRACE="$WORK/detach.trace"
: >"$TRACE"
STUB="$WORK/bin"
mkdir -p "$STUB" "$WORK/mnt"
cat >"$STUB/mountpoint" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
cat >"$STUB/umount" <<EOF
#!/usr/bin/env bash
printf 'umount %s\n' "\$*" >>"$TRACE"
exit 0
EOF
cat >"$STUB/qemu-nbd" <<EOF
#!/usr/bin/env bash
printf 'qemu-nbd %s\n' "\$*" >>"$TRACE"
exit 0
EOF
cat >"$STUB/kpartx" <<EOF
#!/usr/bin/env bash
printf 'kpartx %s\n' "\$*" >>"$TRACE"
exit 0
EOF
cat >"$STUB/losetup" <<EOF
#!/usr/bin/env bash
printf 'losetup %s\n' "\$*" >>"$TRACE"
exit 0
EOF
cat >"$STUB/lvchange" <<EOF
#!/usr/bin/env bash
printf 'lvchange %s\n' "\$*" >>"$TRACE"
exit 0
EOF
chmod +x "$STUB"/mountpoint "$STUB"/umount "$STUB"/qemu-nbd "$STUB"/kpartx "$STUB"/losetup "$STUB"/lvchange

set +e
PATH="$STUB:$PATH" bash -c '
  set -Eeuo pipefail
  # shellcheck source=/dev/null
  source "'"$SCRIPT_DIR"'/rescue-runner-disks.sh"
  MOUNTPOINT="'"$WORK"'/mnt"
  ATTACHED_NBD=/dev/nbd0
  ATTACHED_LOOP=/dev/loop7
  ATTACHED_KPARTX=/dev/mapper/demo
  ATTACHED_LVM=seele-vg/virtual-machines_demo.block
  trap detach_disk EXIT
  false
'
set -e
check "trap unmounts the guest root" grep -q 'umount' "$TRACE"
check "trap disconnects qemu-nbd" grep -q 'qemu-nbd --disconnect /dev/nbd0' "$TRACE"
check "trap detaches the loop device" grep -q 'losetup -d /dev/loop7' "$TRACE"
check "trap removes kpartx maps" grep -q 'kpartx -d /dev/mapper/demo' "$TRACE"
check "trap deactivates the LVM volume" grep -q 'lvchange -an seele-vg/virtual-machines_demo.block' "$TRACE"

echo
echo "== disk location =="

POOL_ROOT="$WORK/incus-pools"
VM_DIR="$POOL_ROOT/seele-cow/virtual-machines/selee-trotter-01"
mkdir -p "$VM_DIR"
printf 'QFI\xfbnot-a-real-qcow\n' >"$VM_DIR/qemu.qcow2"
export INCUS_STORAGE_ROOT="$POOL_ROOT"
check_eq "find_vm_disk locates the qcow2" "$VM_DIR/qemu.qcow2" "$(find_vm_disk selee-trotter-01 seele-cow)"
# The previous $() was a subshell; call it as a statement so globals persist.
# shellcheck disable=SC2218
find_vm_disk selee-trotter-01 seele-cow >/dev/null
check_eq "find_vm_disk stores the path in VM_DISK_IMAGE" "$VM_DIR/qemu.qcow2" "$VM_DISK_IMAGE"
check_eq "find_vm_disk stores the pool in ATTACHED_POOL" "seele-cow" "$ATTACHED_POOL"
check "is_qcow2_image detects the QCOW magic" is_qcow2_image "$VM_DIR/qemu.qcow2"
printf 'not-qcow\n' >"$VM_DIR/root.img"
check_not "a raw file is not qcow2" is_qcow2_image "$VM_DIR/root.img"
check "qcow2 probe does not use head -c" bash -c '! grep -q "head -c" "$1"' _ "$SCRIPT_DIR/rescue-runner-disks.sh"
check "LVM volumes use virtual-machines_<vm>.block" \
  grep -q 'virtual-machines_${vm}.block' "$SCRIPT_DIR/rescue-runner-disks.sh"
check "non-default projects prefix the LVM volume" \
  grep -q 'virtual-machines_${project}_${vm}.block' "$SCRIPT_DIR/rescue-runner-disks.sh"
check "LVM VG comes from lvm.vg_name" grep -q 'lvm.vg_name' "$SCRIPT_DIR/rescue-runner-disks.sh"
check "ZFS volumes use zfs.pool_name" grep -q 'zfs.pool_name' "$SCRIPT_DIR/rescue-runner-disks.sh"
check "apply qcow2 attach enables discard unmap" grep -q 'discard=unmap' "$SCRIPT_DIR/rescue-runner-disks.sh"
check "dry-run losetup is read-only" grep -q 'losetup -f --show -r -P' "$SCRIPT_DIR/rescue-runner-disks.sh"
check "dry-run qemu-nbd is read-only" grep -q 'qemu-nbd --connect=.*--read-only' "$SCRIPT_DIR/rescue-runner-disks.sh"
check_not "apply does not remount rw onto a noload probe" \
  grep -qE 'mount -o remount' "$SCRIPT_DIR/rescue-runner-disks.sh"
check_not "all-VM mode does not background the per-VM subshell" \
  grep -q 'wait "$!"' "$SCRIPT_DIR/rescue-runner-disks.sh"
check "all-VM mode captures rc from a foreground subshell" \
  grep -q 'rc=$?' "$SCRIPT_DIR/rescue-runner-disks.sh"
check_not "apply losetup does not pass --discard" \
  grep -qE 'losetup .*--discard' "$SCRIPT_DIR/rescue-runner-disks.sh"
check "rescue_vm syncs the guest before fstrim" \
  awk '/sync -f "\$MOUNTPOINT"/{s=NR} /fstrim -v "\$MOUNTPOINT"/{f=NR} END{exit !(s && f && s<f)}' \
    "$SCRIPT_DIR/rescue-runner-disks.sh"
check_not "mount_guest_rw does not lazy-umount the RO probe" \
  awk '/^mount_guest_rw\(\)/,/^}/ { if ($0 ~ /umount -l/) found=1 } END { exit !found }' \
    "$SCRIPT_DIR/rescue-runner-disks.sh"
check "seele lock is held for the attach window" \
  grep -q '/run/lock/seele-runners.lock' "$SCRIPT_DIR/rescue-runner-disks.sh"
check "partition wait uses udevadm settle" grep -q 'udevadm settle' "$SCRIPT_DIR/rescue-runner-disks.sh"
check "partition wait refreshes with partx" grep -q 'partx -u' "$SCRIPT_DIR/rescue-runner-disks.sh"
check "partition enumerate uses lsblk -nrpo NAME,FSTYPE,LABEL" \
  grep -q 'lsblk -nrpo NAME,FSTYPE,LABEL' "$SCRIPT_DIR/rescue-runner-disks.sh"
check_not "partition enumerate does not use lsblk -P (FSTYPE collides with TYPE)" \
  grep -qE 'lsblk -P' "$SCRIPT_DIR/rescue-runner-disks.sh"
check "vfat ESP partitions are skipped" grep -q 'vfat|fat|' "$SCRIPT_DIR/rescue-runner-disks.sh"
check "a partitioned disk does not fall back to the whole device" \
  grep -q 'Found a partition table on' "$SCRIPT_DIR/rescue-runner-disks.sh"

echo
echo "== partition probe =="

_real_lsblk_rows="$(declare -f lsblk_disk_rows)"
_real_refresh_pt="$(declare -f refresh_partition_table)"
LATE_FILE="$WORK/late-lsblk"
printf '0\n' >"$LATE_FILE"
lsblk_disk_rows() {
  local n
  n="$(cat "$LATE_FILE")"
  n=$((n + 1))
  printf '%s\n' "$n" >"$LATE_FILE"
  printf '/dev/loop9\n'
  if ((n >= 3)); then
    printf '/dev/loop9p1 vfat UEFI\n'
    printf '/dev/loop9p2 ext4 rootfs\n'
  fi
}
refresh_partition_table() { return 0; }
sleep() { :; }
wait_for_partitions /dev/loop9
check "wait_for_partitions retries until partition nodes appear" \
  bash -c '(( $(cat "$1") >= 3 ))' _ "$LATE_FILE"
mapfile -t CANDS < <(list_candidate_partitions /dev/loop9)
check_eq "labelled rootfs is preferred over UEFI" "/dev/loop9p2" "${CANDS[0]:-}"
check_eq "only the ext4 rootfs is a candidate" "1" "${#CANDS[@]}"
unset -f sleep
eval "$_real_lsblk_rows"
eval "$_real_refresh_pt"

lsblk_disk_rows() {
  printf '/dev/loop8\n'
  printf '/dev/loop8p1 vfat UEFI\n'
  printf '/dev/loop8p2 ext4 rootfs\n'
  printf '/dev/loop8p3 ext4 data\n'
}
mapfile -t CANDS < <(list_candidate_partitions /dev/loop8)
check_eq "rootfs label sorts before other ext4" "/dev/loop8p2" "${CANDS[0]:-}"
check_eq "the extra ext4 partition is still a candidate" "/dev/loop8p3" "${CANDS[1]:-}"
eval "$_real_lsblk_rows"

lsblk_disk_rows() {
  printf '/dev/loop7\n'
  printf '/dev/loop7p1 vfat UEFI\n'
}
ESP_OUT="$(
  trap - EXIT
  CURRENT_VM=esp-only
  ATTACHED_PARENT=/dev/loop7
  mount_guest_root 2>&1
)" && ESP_RC=0 || ESP_RC=$?
check "GPT with only a vfat ESP does not fall back to the whole disk" \
  bash -c '(( "$1" != 0 ))' _ "$ESP_RC"
check "the ESP-only error names the partition table" \
  grep -q 'Found a partition table on /dev/loop7' <<<"$ESP_OUT"
eval "$_real_lsblk_rows"

echo
echo "== select_rootfs_partition fallbacks =="

_real_wait_parts="$(declare -f wait_for_partitions)"
_real_list_cands="$(declare -f list_candidate_partitions)"
_real_blk_fstype="$(declare -f blk_fstype)"
_real_try_mount_ro="$(declare -f try_mount_ro)"
_real_looks_root="$(declare -f partition_looks_like_root)"
_real_has_root_name="$(declare -f partition_has_root_name)"
wait_for_partitions() { return 0; }
mkdir -p "$WORK/probe-mnt"
MOUNTPOINT="$WORK/probe-mnt"
ATTACHED_PARENT=/dev/loop0
ATTACHED_PARTITION=""

list_candidate_partitions() { printf '/dev/loop0p1\n/dev/loop0p2\n'; }
blk_fstype() {
  case "$1" in
    *p1) printf 'vfat\n' ;;
    *) printf 'ext4\n' ;;
  esac
}
try_mount_ro() { return 0; }
partition_looks_like_root() { return 1; }
partition_has_root_name() { [[ "$1" == /dev/loop0p2 ]]; }
select_rootfs_partition >"$WORK/select-labelled.out" 2>&1 && SELECT_RC=0 || SELECT_RC=$?
check_eq "labelled rootfs/root is used when nothing looks like root" "0" "$SELECT_RC"
check_eq "labelled fallback selects p2" "/dev/loop0p2" "$ATTACHED_PARTITION"
check "labelled fallback explains itself" \
  grep -q 'using labelled rootfs/root partition /dev/loop0p2' "$WORK/select-labelled.out"

list_candidate_partitions() { printf '/dev/loop0p2\n'; }
partition_has_root_name() { return 1; }
ATTACHED_PARTITION=""
select_rootfs_partition >"$WORK/select-mounted.out" 2>&1 && SELECT_RC=0 || SELECT_RC=$?
check_eq "ext that mounted but is not root is used next" "0" "$SELECT_RC"
check_eq "mounted-not-root fallback selects p2" "/dev/loop0p2" "$ATTACHED_PARTITION"
check "mounted-not-root fallback explains itself" \
  grep -q 'that mounted read-only' "$WORK/select-mounted.out"

try_mount_ro() { return 1; }
blk_fstype() { printf '\n'; }
partition_has_root_name() { return 1; }
ATTACHED_PARTITION=""
select_rootfs_partition >"$WORK/select-only.out" 2>&1 && SELECT_RC=0 || SELECT_RC=$?
check_eq "the only remaining non-vfat partition is used last" "0" "$SELECT_RC"
check_eq "only-remaining fallback selects p2" "/dev/loop0p2" "$ATTACHED_PARTITION"
check "only-remaining fallback explains itself" \
  grep -q 'only remaining non-vfat, non-swap partition /dev/loop0p2' "$WORK/select-only.out"

list_candidate_partitions() { printf '/dev/loop0p2\n/dev/loop0p3\n'; }
blk_fstype() { printf 'ext4\n'; }
try_mount_ro() { return 1; }
partition_has_root_name() { return 1; }
ATTACHED_PARTITION=""
if ( select_rootfs_partition ) >/dev/null 2>&1; then
  fail "two unmountable unlabelled partitions still fail closed"
else
  pass "two unmountable unlabelled partitions still fail closed"
fi

eval "$_real_wait_parts"
eval "$_real_list_cands"
eval "$_real_blk_fstype"
eval "$_real_try_mount_ro"
eval "$_real_looks_root"
eval "$_real_has_root_name"

lsblk() {
  case "$*" in
    "-nrno LABEL /dev/fakep2") printf '\n' ;;
    "-nrno PARTLABEL /dev/fakep2") printf 'rootfs\n' ;;
    "-nrno LABEL /dev/fakep3") printf 'root\n' ;;
    "-nrno PARTLABEL /dev/fakep3") printf '\n' ;;
    "-nrno LABEL /dev/fakep4"|"-nrno PARTLABEL /dev/fakep4") printf '\n' ;;
    *) printf '\n' ;;
  esac
}
check "partition_has_root_name matches GPT PARTLABEL rootfs" partition_has_root_name /dev/fakep2
check "partition_has_root_name matches filesystem label root" partition_has_root_name /dev/fakep3
check_not "partition_has_root_name rejects an unlabelled partition" partition_has_root_name /dev/fakep4
unset -f lsblk
ATTACHED_PARENT=""
ATTACHED_PARTITION=""
MOUNTPOINT=""

mkdir -p "$WORK/probe-mnt"
PROBE_OUT="$(
  set -e
  if try_mount_ro /dev/null "$WORK/probe-mnt" ext4; then
    printf 'mounted\n'
  else
    printf 'survived rc=1\n'
  fi
)"
check "a failed probe mount does not abort the candidate loop" grep -q 'survived rc=1' <<<"$PROBE_OUT"

echo
echo "== host free space =="

FREE_BYTES="$(host_mount_free_bytes /)"
check "host_mount_free_bytes returns a number" bash -c '[[ "$1" =~ ^[0-9]+$ ]]' _ "$FREE_BYTES"
PCT="$(host_mount_percent /)"
check "host_mount_percent returns a number" bash -c '[[ "$1" =~ ^[0-9]+$ ]]' _ "$PCT"
check_eq "host_mount_percent on a missing path is empty" "" "$(host_mount_percent /no/such/mount)"
check_not "dead host_reserve_remaining helper is gone" \
  grep -q 'host_reserve_remaining' "$SCRIPT_DIR/rescue-runner-disks.sh"
check_not "dead pool_size_fits_host_reserve helper is gone" \
  grep -q 'pool_size_fits_host_reserve' "$SCRIPT_DIR/rescue-runner-disks.sh"
if ( print_host_df Before >/dev/null ); then
  pass "print_host_df does not abort when optional paths are missing"
else
  fail "print_host_df does not abort when optional paths are missing"
fi
check_eq "ext4 ro uses noload" "ro,nosuid,nodev,noatime,noload" "$(ro_mount_opts ext4)"
check_eq "xfs ro uses norecovery" "ro,nosuid,nodev,noatime,norecovery" "$(ro_mount_opts xfs)"
check_eq "btrfs ro uses rescue=nologreplay" "ro,nosuid,nodev,noatime,rescue=nologreplay" "$(ro_mount_opts btrfs)"

echo
echo "== command line =="

parse_args --apply --start --vm selee-trotter-01
check_eq "--apply is parsed" "1" "$APPLY"
check_eq "--start is parsed" "1" "$START_AFTER"
check_eq "--vm is parsed" "selee-trotter-01" "$TARGET_VM"
check_eq "--vm selects single-VM mode" "vm" "$MODE"
check_eq "a parse without --fsck-only leaves FSCK_ONLY off" "0" "$FSCK_ONLY"

parse_args --fsck-only --apply --start --vm selee-trotter-01
check_eq "--fsck-only is parsed" "1" "$FSCK_ONLY"
check_eq "--fsck-only keeps --apply" "1" "$APPLY"
check_eq "--fsck-only keeps --start" "1" "$START_AFTER"

parse_args --dry-run
check_eq "--dry-run clears apply" "0" "$APPLY"
check_eq "a fresh parse clears --start" "0" "$START_AFTER"
check_eq "a fresh parse clears --vm" "" "$TARGET_VM"
check_eq "a fresh parse clears --fsck-only" "0" "$FSCK_ONLY"

if ( parse_args --not-a-flag ) >/dev/null 2>&1; then
  fail "an unknown option is rejected"
else
  pass "an unknown option is rejected"
fi

echo
echo "== all-VM failures are not swallowed =="

_real_rescue_vm="$(declare -f rescue_vm)"
_real_discover="$(declare -f discover_owned_runner_vms)"
discover_owned_runner_vms() { printf 'ok-vm\nfail-vm\n'; }
rescue_vm() {
  case "$1" in
    ok-vm) return 0 ;;
    *) return 1 ;;
  esac
}
ALL_OUT="$(rescue_all_owned 2>&1)" && ALL_RC=0 || ALL_RC=$?
check_eq "all-VM mode exits non-zero when any VM fails" "1" "$ALL_RC"
check "all-VM mode reports the failed VM" grep -q "Rescue of 'fail-vm' failed" <<<"$ALL_OUT"

ALL_INT_RC=0
ALL_INT_OUT="$(
  discover_owned_runner_vms() { printf 'a-vm\nb-vm\n'; }
  rescue_vm() {
    printf 'rescued %s\n' "$1"
    if [[ "$1" == a-vm ]]; then
      exit 130
    fi
  }
  rescue_all_owned
)" || ALL_INT_RC=$?
check_eq "all-VM SIGINT exits 130 instead of continuing" "130" "$ALL_INT_RC"
check "all-VM SIGINT ran the current VM" grep -q 'rescued a-vm' <<<"$ALL_INT_OUT"
check_not "all-VM SIGINT does not start the next VM" grep -q 'rescued b-vm' <<<"$ALL_INT_OUT"

ALL_TERM_RC=0
ALL_TERM_OUT="$(
  discover_owned_runner_vms() { printf 'a-vm\nb-vm\n'; }
  rescue_vm() {
    printf 'rescued %s\n' "$1"
    if [[ "$1" == a-vm ]]; then
      exit 143
    fi
  }
  rescue_all_owned
)" || ALL_TERM_RC=$?
check_eq "all-VM SIGTERM exits 143 instead of continuing" "143" "$ALL_TERM_RC"
check_not "all-VM SIGTERM does not start the next VM" grep -q 'rescued b-vm' <<<"$ALL_TERM_OUT"

eval "$_real_rescue_vm"
eval "$_real_discover"

echo
echo "== stubbed end-to-end rescue_vm =="

HOST_BAIT="$WORK/host-bait"
mkdir -p \
  "$HOST_BAIT/opt/actions-runner/_work" \
  "$HOST_BAIT/home/runner/work" \
  "$HOST_BAIT/var/cache/apt/archives" \
  "$HOST_BAIT/var/log/journal"
echo HOSTKEEP >"$HOST_BAIT/opt/actions-runner/_work/file"
echo HOSTKEEP >"$HOST_BAIT/home/runner/work/file"
echo HOSTKEEP >"$HOST_BAIT/var/cache/apt/archives/pkg.deb"
echo HOSTKEEP >"$HOST_BAIT/var/log/journal/system.journal"

STUB_IMG="$WORK/stub-vm.img"
: >"$STUB_IMG"
E2E_DETACH="$WORK/e2e-detach.log"
: >"$E2E_DETACH"

_real_assert_owned="$(declare -f assert_owned_runner_vm)"
_real_vm_state="$(declare -f vm_state)"
_real_disk_is_held="$(declare -f disk_is_held)"
_real_reclaim_stale="$(declare -f reclaim_stale_loop)"
_real_cleanup_stale="$(declare -f cleanup_stale_rescue_mount)"
_real_print_host_df="$(declare -f print_host_df)"
_real_print_pool="$(declare -f print_pool_backing_usage)"
_real_trim_pool="$(declare -f trim_pool_and_report)"
_real_find_vm_disk="$(declare -f find_vm_disk)"
_real_attach="$(declare -f attach_disk_image)"
_real_mount_guest="$(declare -f mount_guest_root)"
_real_detach_disk="$(declare -f detach_disk)"

assert_owned_runner_vm() { return 0; }
vm_state() { printf 'STOPPED\n'; }
disk_is_held() { return 1; }
reclaim_stale_loop() { return 0; }
cleanup_stale_rescue_mount() { return 0; }
print_host_df() { printf 'host-df %s\n' "$1"; }
print_pool_backing_usage() { return 0; }
trim_pool_and_report() { return 0; }
fstrim() { printf 'fstrim %s\n' "$*"; return 0; }
find_vm_disk() {
  VM_DISK_IMAGE="$STUB_IMG"
  ATTACHED_POOL="seele-cow"
  printf '%s\n' "$STUB_IMG"
}
attach_disk_image() {
  ATTACHED_LOOP=/dev/loop99
  ATTACHED_PARENT=/dev/loop99
  ATTACHED_NBD=""
  ATTACHED_KPARTX=""
}
mount_guest_root() {
  MOUNTPOINT="$(rescue_mountpoint_for "$CURRENT_VM")"
  mkdir -p "$MOUNTPOINT"
  make_guest "$MOUNTPOINT"
  ATTACHED_PARTITION=/dev/loop99p1
}
# Wrap the real detach so we can assert it ran without touching host devices.
detach_disk() {
  printf 'loop=%s nbd=%s kpartx=%s lvm=%s mp=%s parent=%s part=%s\n' \
    "${ATTACHED_LOOP:-}" "${ATTACHED_NBD:-}" "${ATTACHED_KPARTX:-}" "${ATTACHED_LVM:-}" \
    "${MOUNTPOINT:-}" "${ATTACHED_PARENT:-}" "${ATTACHED_PARTITION:-}" \
    >>"$E2E_DETACH"
  ATTACHED_LOOP=""
  ATTACHED_NBD=""
  ATTACHED_KPARTX=""
  ATTACHED_LVM=""
  ATTACHED_PARENT=""
  ATTACHED_PARTITION=""
  MOUNTPOINT=""
}

APPLY=1
START_AFTER=0
CURRENT_VM=""
rescue_vm stub-vm >/dev/null

GUEST_MP="$(rescue_mountpoint_for stub-vm)"
check "stubbed e2e removed guest _work" test ! -e "$GUEST_MP/opt/actions-runner/_work/job"
check "stubbed e2e left guest credentials" test -f "$GUEST_MP/opt/actions-runner/.credentials"
check "stubbed e2e left docker volumes" test -f "$GUEST_MP/var/lib/docker/volumes/keepme/_data/data"
check "stubbed e2e did not touch host _work bait" grep -qx HOSTKEEP "$HOST_BAIT/opt/actions-runner/_work/file"
check "stubbed e2e did not touch host home/work bait" grep -qx HOSTKEEP "$HOST_BAIT/home/runner/work/file"
check "stubbed e2e did not touch host apt bait" grep -qx HOSTKEEP "$HOST_BAIT/var/cache/apt/archives/pkg.deb"
check "stubbed e2e did not touch host journal bait" grep -qx HOSTKEEP "$HOST_BAIT/var/log/journal/system.journal"
check "stubbed e2e detach ran with the loop set" grep -q 'loop=/dev/loop99' "$E2E_DETACH"
check_eq "stubbed e2e cleared ATTACHED_LOOP" "" "${ATTACHED_LOOP:-}"
check_eq "stubbed e2e cleared MOUNTPOINT" "" "${MOUNTPOINT:-}"
check_eq "stubbed e2e kept ATTACHED_POOL from find_vm_disk" "seele-cow" "$ATTACHED_POOL"

FSCK_ONLY=1
APPLY=1
START_AFTER=0
CURRENT_VM=""
rescue_vm stub-fsck-vm >/dev/null
FSCK_MP="$(rescue_mountpoint_for stub-fsck-vm)"
check "fsck-only stubbed e2e left guest _work" \
  test -f "$FSCK_MP/opt/actions-runner/_work/job/checkout/file"
check "fsck-only stubbed e2e left credentials" \
  test -f "$FSCK_MP/opt/actions-runner/.credentials"
FSCK_ONLY=0

# Prove a subshell capture would have dropped attach state (the original bug).
ATTACHED_LOOP=""
ATTACHED_PARENT=""
_sub="$(attach_disk_image "$STUB_IMG")"
check_eq "\$(attach_disk_image) drops ATTACHED_LOOP in the parent" "" "${ATTACHED_LOOP:-}"
attach_disk_image "$STUB_IMG"
check_eq "attach_disk_image as a statement sets ATTACHED_LOOP" "/dev/loop99" "$ATTACHED_LOOP"
ATTACHED_LOOP=""
ATTACHED_PARENT=""

eval "$_real_assert_owned"
eval "$_real_vm_state"
eval "$_real_disk_is_held"
eval "$_real_reclaim_stale"
eval "$_real_cleanup_stale"
eval "$_real_print_host_df"
eval "$_real_print_pool"
eval "$_real_trim_pool"
eval "$_real_find_vm_disk"
eval "$_real_attach"
eval "$_real_mount_guest"
eval "$_real_detach_disk"
unset -f fstrim

echo
echo "== real ext4 loop end-to-end =="

run_real_loop_e2e() {
  local img populate="$WORK/populate" vm=loop-vm
  local mp guest_check before_kb after_kb dropped_kb file_kb=51200
  mkdir -p "$INCUS_STORAGE_ROOT/seele-cow/virtual-machines/$vm"
  img="$INCUS_STORAGE_ROOT/seele-cow/virtual-machines/$vm/root.img"
  dd if=/dev/zero of="$img" bs=1M count=128 status=none
  mkfs.ext4 -F -q "$img"

  mkdir -p "$populate"
  mount -o loop "$img" "$populate"
  make_guest "$populate"
  dd if=/dev/urandom of="$populate/opt/actions-runner/_work/big.bin" \
    bs=1M count=50 status=none
  umount "$populate"

  guest_root_is_mounted() {
    local p="$1"
    [[ -n "$p" ]] || return 1
    if command -v mountpoint >/dev/null 2>&1; then
      mountpoint -q "$p"
    else
      grep -q " $p " /proc/mounts 2>/dev/null
    fi
  }
  assert_owned_runner_vm() { return 0; }
  vm_state() { printf 'STOPPED\n'; }
  find_vm_pool() { printf 'seele-cow\n'; }
  storage_driver() { printf 'dir\n'; }
  disk_is_held() { return 1; }
  print_host_df() { printf 'host-df %s\n' "$1"; }
  print_pool_backing_usage() { return 0; }

  local apply_mounts="$WORK/apply-mounts" guest_fstrim="$WORK/guest-fstrim.out"
  eval "$(declare -f mount_guest_root | sed '1s/mount_guest_root/_orig_mount_guest_root/')"
  mount_guest_root() {
    _orig_mount_guest_root
    awk -v mp="$MOUNTPOINT" '$2==mp {print}' /proc/mounts >"$apply_mounts"
  }
  fstrim() { command fstrim "$@" | tee -a "$guest_fstrim"; }

  APPLY=1
  START_AFTER=0
  CURRENT_VM=""
  ATTACHED_LOOP=""
  MOUNTPOINT=""
  before_kb="$(du -k "$img" | awk '{print $1}')"
  rescue_vm "$vm"
  after_kb="$(du -k "$img" | awk '{print $1}')"
  dropped_kb=$((before_kb - after_kb))

  check_not "apply mount lacks noload" grep -q noload "$apply_mounts"
  check_not "apply mount lacks norecovery" grep -q norecovery "$apply_mounts"
  check "apply mount is read-write" grep -q ' rw,' "$apply_mounts"
  check "fstrim -v succeeded on the loop-backed ext4 guest" test -s "$guest_fstrim"
  if ((dropped_kb >= file_kb * 7 / 10)); then
    pass "sync+fstrim dropped ${dropped_kb}KiB of ${file_kb}KiB from the image (${before_kb} -> ${after_kb})"
  else
    fail "sync+fstrim dropped ${dropped_kb}KiB of ${file_kb}KiB from the image (${before_kb} -> ${after_kb})"
  fi

  check_eq "real loop e2e cleared ATTACHED_LOOP" "" "${ATTACHED_LOOP:-}"
  check_eq "real loop e2e cleared MOUNTPOINT" "" "${MOUNTPOINT:-}"
  check "real loop e2e left no losetup on the image" \
    bash -c '[[ -z "$(losetup -j "$1" 2>/dev/null || true)" ]]' _ "$img"
  mp="$(rescue_mountpoint_for "$vm")"
  check_not "real loop e2e did not leave the guest mounted" grep -q " $mp " /proc/mounts

  mkdir -p "$populate"
  mount -o loop,ro "$img" "$populate"
  guest_check="$populate"
  check "real loop e2e deleted guest _work" test ! -e "$guest_check/opt/actions-runner/_work/job"
  check "real loop e2e left guest credentials" test -f "$guest_check/opt/actions-runner/.credentials"
  check "real loop e2e left guest docker volumes" test -f "$guest_check/var/lib/docker/volumes/keepme/_data/data"
  umount "$populate"

  check "real loop e2e did not touch host _work bait" grep -qx HOSTKEEP "$HOST_BAIT/opt/actions-runner/_work/file"
  check "real loop e2e did not touch host home/work bait" grep -qx HOSTKEEP "$HOST_BAIT/home/runner/work/file"
  check "real loop e2e did not touch host apt bait" grep -qx HOSTKEEP "$HOST_BAIT/var/cache/apt/archives/pkg.deb"
  unset -f fstrim
  eval "$(declare -f _orig_mount_guest_root | sed '1s/_orig_mount_guest_root/mount_guest_root/')"
  unset -f _orig_mount_guest_root
}

run_signal_interrupt_e2e() {
  local sig="$1"
  local vm="sig-${sig}-vm" img populate ready leader mp
  local helper="$WORK/sig-${sig}-run.sh" log="$WORK/sig-${sig}.log"
  local pidfile="$WORK/sig-${sig}.pid"
  populate="$WORK/sig-${sig}-pop"
  ready="$WORK/sig-${sig}.ready"
  mkdir -p "$INCUS_STORAGE_ROOT/seele-cow/virtual-machines/$vm" "$populate"
  img="$INCUS_STORAGE_ROOT/seele-cow/virtual-machines/$vm/root.img"
  dd if=/dev/zero of="$img" bs=1M count=64 status=none
  mkfs.ext4 -F -q "$img"
  mount -o loop "$img" "$populate"
  make_guest "$populate"
  umount "$populate"
  rm -f "$ready" "$pidfile"

  cat >"$helper" <<EOF
#!/usr/bin/env bash
set -Eeuo pipefail
shopt -s inherit_errexit
printf '%s\n' "\$\$" >"$pidfile"
# shellcheck source=/dev/null
source "$SCRIPT_DIR/rescue-runner-disks.sh"
RESCUE_MOUNT_ROOT="$RESCUE_MOUNT_ROOT"
INCUS_STORAGE_ROOT="$INCUS_STORAGE_ROOT"
INCUS_DISKS_DIR="$INCUS_DISKS_DIR"
APPLY=1
START_AFTER=0
trap detach_disk EXIT
trap 'exit 143' TERM INT
assert_owned_runner_vm() { return 0; }
vm_state() { printf 'STOPPED\\n'; }
find_vm_pool() { printf 'seele-cow\\n'; }
storage_driver() { printf 'dir\\n'; }
print_host_df() { return 0; }
print_pool_backing_usage() { return 0; }
trim_pool_and_report() { return 0; }
discover_owned_runner_vms() { printf '%s\\n' "$vm"; }
rescue_guest_root() {
  printf 'ready\\n' >"$ready"
  sleep 60
}
rescue_all_owned
EOF
  chmod +x "$helper"

  # Reset SIGINT to default before exec: a bash \`&\` child inherits SIG_IGN
  # and a non-interactive shell cannot un-ignore it.
  python3 -c 'import os, signal, sys
signal.signal(signal.SIGINT, signal.SIG_DFL)
signal.signal(signal.SIGTERM, signal.SIG_DFL)
os.setsid()
os.execv("/bin/bash", ["bash", sys.argv[1]])' "$helper" >"$log" 2>&1 &
  for _ in $(seq 1 80); do
    [[ -f "$ready" && -s "$pidfile" ]] && break
    sleep 0.25
  done
  leader="$(cat "$pidfile" 2>/dev/null || true)"
  if [[ ! -f "$ready" || -z "$leader" ]]; then
    [[ -n "$leader" ]] && { kill -KILL -"$leader" 2>/dev/null || kill -KILL "$leader" 2>/dev/null || true; }
    fail "all-VM SIG${sig}: guest cleanup never became ready ($(tail -n 8 "$log" 2>/dev/null))"
    return 0
  fi
  kill -s "$sig" -- -"$leader" 2>/dev/null || kill -s "$sig" "$leader" 2>/dev/null || true
  for _ in $(seq 1 40); do
    kill -0 "$leader" 2>/dev/null || break
    sleep 0.25
  done
  if kill -0 "$leader" 2>/dev/null; then
    kill -KILL -"$leader" 2>/dev/null || kill -KILL "$leader" 2>/dev/null || true
    fail "all-VM SIG${sig}: helper process still running after the signal"
  else
    pass "all-VM SIG${sig}: helper process exited"
  fi
  sleep 0.5
  mp="$(rescue_mountpoint_for "$vm")"
  if grep -q " $mp " /proc/mounts 2>/dev/null; then
    umount "$mp" 2>/dev/null || umount -l "$mp" 2>/dev/null || true
    fail "all-VM SIG${sig}: leftover mount $mp"
  else
    pass "all-VM SIG${sig}: no leftover mount"
  fi
  local loops
  loops="$(losetup -j "$img" 2>/dev/null || true)"
  if [[ -n "$loops" ]]; then
    local loopdev
    loopdev="$(awk -F: 'NR==1 {print $1}' <<<"$loops")"
    [[ -n "$loopdev" ]] && losetup -d "$loopdev" 2>/dev/null || true
    fail "all-VM SIG${sig}: leftover loop $loops"
  else
    pass "all-VM SIG${sig}: no leftover loop"
  fi
}

# losetup -P does not emit /dev/loopNp* until udev or partx runs. This
# environment has partx but no udevadm; Seele has both. Always partx -u.
attach_gpt_loop() {
  local img="$1"
  shift
  local loop i
  loop="$(losetup -f --show "$@" -P "$img")"
  command -v udevadm >/dev/null 2>&1 && udevadm settle --timeout=5 >/dev/null 2>&1 || true
  if command -v partx >/dev/null 2>&1; then
    partx -u "$loop" >/dev/null 2>&1 || partx -a "$loop" >/dev/null 2>&1 || true
  fi
  for _try in $(seq 1 40); do
    [[ -b "${loop}p1" && -b "${loop}p2" ]] && break
    sleep 0.1
  done
  printf '%s\n' "$loop"
}

make_gpt_root_image() {
  local img="$1" populate="$2" loop p1 p2
  dd if=/dev/zero of="$img" bs=1M count=128 status=none
  printf 'label: gpt\n,64M,U\n,,L\n' | sfdisk -q "$img"
  loop="$(attach_gpt_loop "$img")"
  p1="${loop}p1"
  p2="${loop}p2"
  [[ -b "$p1" && -b "$p2" ]] || { losetup -d "$loop" || true; return 1; }
  if command -v mkfs.vfat >/dev/null 2>&1; then
    mkfs.vfat -n UEFI "$p1" >/dev/null
  else
    mkfs.fat -n UEFI "$p1" >/dev/null
  fi
  mkfs.ext4 -F -q -L rootfs "$p2"
  mkdir -p "$populate"
  mount "$p2" "$populate"
  make_guest "$populate"
  umount "$populate"
  losetup -d "$loop"
}

run_gpt_loop_e2e() {
  local img populate="$WORK/gpt-populate" vm=gpt-vm
  local part_file="$WORK/gpt-part" apply_mounts="$WORK/gpt-mounts"
  mkdir -p "$INCUS_STORAGE_ROOT/seele-cow/virtual-machines/$vm"
  img="$INCUS_STORAGE_ROOT/seele-cow/virtual-machines/$vm/root.img"
  make_gpt_root_image "$img" "$populate" \
    || { fail "could not build a GPT test image (need sfdisk, mkfs.vfat/fat, losetup)"; return 0; }

  guest_root_is_mounted() {
    local p="$1"
    [[ -n "$p" ]] || return 1
    if command -v mountpoint >/dev/null 2>&1; then
      mountpoint -q "$p"
    else
      grep -q " $p " /proc/mounts 2>/dev/null
    fi
  }
  assert_owned_runner_vm() { return 0; }
  vm_state() { printf 'STOPPED\n'; }
  find_vm_pool() { printf 'seele-cow\n'; }
  storage_driver() { printf 'dir\n'; }
  disk_is_held() { return 1; }
  print_host_df() { printf 'host-df %s\n' "$1"; }
  print_pool_backing_usage() { return 0; }
  trim_pool_and_report() { return 0; }
  fstrim() { command fstrim "$@" || true; }

  eval "$(declare -f mount_guest_root | sed '1s/mount_guest_root/_orig_mount_guest_root/')"
  mount_guest_root() {
    _orig_mount_guest_root
    printf '%s\n' "${ATTACHED_PARTITION:-}" >"$part_file"
    awk -v mp="$MOUNTPOINT" '$2==mp {print}' /proc/mounts >"$apply_mounts"
  }

  APPLY=0
  START_AFTER=0
  CURRENT_VM=""
  ATTACHED_LOOP=""
  MOUNTPOINT=""
  ATTACHED_PARTITION=""
  rescue_vm "$vm" >/dev/null
  check "GPT dry-run picked the ext4 rootfs partition" grep -Eq 'p2$' "$part_file"
  check_not "GPT dry-run did not mount the whole disk" grep -Eq 'loop[0-9]+$' "$part_file"
  check "GPT dry-run left guest _work" \
    bash -c '
      loop=$(losetup -f --show -r -P "$1")
      command -v udevadm >/dev/null 2>&1 && udevadm settle --timeout=5 >/dev/null 2>&1 || true
      command -v partx >/dev/null 2>&1 && { partx -u "$loop" >/dev/null 2>&1 || partx -a "$loop" >/dev/null 2>&1 || true; }
      mkdir -p "$2"
      mount -o ro,noload "${loop}p2" "$2"
      test -f "$2/opt/actions-runner/_work/job/checkout/file"
      rc=$?
      umount "$2"
      losetup -d "$loop"
      exit $rc
    ' _ "$img" "$populate"

  APPLY=1
  ATTACHED_LOOP=""
  MOUNTPOINT=""
  ATTACHED_PARTITION=""
  : >"$part_file"
  rescue_vm "$vm" >/dev/null
  check "GPT apply picked the ext4 rootfs partition" grep -Eq 'p2$' "$part_file"
  check_not "GPT apply mount lacks noload" grep -q noload "$apply_mounts"
  check "GPT apply is read-write" grep -q ' rw,' "$apply_mounts"
  check_eq "GPT apply cleared ATTACHED_LOOP" "" "${ATTACHED_LOOP:-}"
  check "GPT apply left no losetup on the image" \
    bash -c '[[ -z "$(losetup -j "$1" 2>/dev/null || true)" ]]' _ "$img"

  mkdir -p "$populate"
  loop="$(attach_gpt_loop "$img" -r)"
  mount -o ro,noload "${loop}p2" "$populate"
  check "GPT apply deleted guest _work" test ! -e "$populate/opt/actions-runner/_work/job"
  check "GPT apply left guest credentials" test -f "$populate/opt/actions-runner/.credentials"
  umount "$populate"
  losetup -d "$loop"

  check "GPT e2e did not touch host _work bait" grep -qx HOSTKEEP "$HOST_BAIT/opt/actions-runner/_work/file"
  unset -f fstrim
  eval "$(declare -f _orig_mount_guest_root | sed '1s/_orig_mount_guest_root/mount_guest_root/')"
  unset -f _orig_mount_guest_root
}

stub_offline_loop_rescue() {
  guest_root_is_mounted() {
    local p="$1"
    [[ -n "$p" ]] || return 1
    if command -v mountpoint >/dev/null 2>&1; then
      mountpoint -q "$p"
    else
      grep -q " $p " /proc/mounts 2>/dev/null
    fi
  }
  assert_owned_runner_vm() { return 0; }
  vm_state() { printf 'STOPPED\n'; }
  find_vm_pool() { printf 'seele-cow\n'; }
  storage_driver() { printf 'dir\n'; }
  disk_is_held() { return 1; }
  print_host_df() { return 0; }
  print_pool_backing_usage() { return 0; }
  trim_pool_and_report() { return 0; }
}

# Case (a): ext4 still RO-mounts but /etc /opt /home are gone, so it does
# not "look like root". Rescue must still select it and run e2fsck.
run_unlink_root_dirs_fsck_e2e() {
  local img populate="$WORK/unlink-pop" vm=unlink-vm out rc=0
  if ! command -v debugfs >/dev/null 2>&1; then
    pass "unlink-/etc fsck e2e skipped (need debugfs)"
    return 0
  fi
  mkdir -p "$INCUS_STORAGE_ROOT/seele-cow/virtual-machines/$vm" "$populate"
  img="$INCUS_STORAGE_ROOT/seele-cow/virtual-machines/$vm/root.img"
  dd if=/dev/zero of="$img" bs=1M count=64 status=none
  mkfs.ext4 -F -q "$img"
  mount -o loop "$img" "$populate"
  make_guest "$populate"
  umount "$populate"
  debugfs -w -R 'unlink /etc' "$img" >/dev/null
  debugfs -w -R 'unlink /opt' "$img" >/dev/null
  debugfs -w -R 'unlink /home' "$img" >/dev/null
  stub_offline_loop_rescue
  APPLY=1
  FSCK_ONLY=1
  START_AFTER=0
  CURRENT_VM=""
  ATTACHED_LOOP=""
  MOUNTPOINT=""
  ATTACHED_PARTITION=""
  out="$(rescue_vm "$vm" 2>&1)" || rc=$?
  check_eq "unlinked /etc still reaches e2fsck (rescue exits 0)" "0" "$rc"
  check_not "unlinked /etc is not reported as a missing guest root" \
    grep -q 'Could not find a guest root filesystem' <<<"$out"
  check "unlinked /etc falls back to the ext that mounted read-only" \
    grep -q 'that mounted read-only' <<<"$out"
  FSCK_ONLY=0
}

# Case (b): primary superblock magic at offset 1080 is zeroed. blkid sees
# no TYPE, but e2fsck -fy recovers from a backup superblock.
run_zeroed_superblock_magic_fsck_e2e() {
  local img populate="$WORK/magic-pop" vm=magic-vm out rc=0 recovered=""
  mkdir -p "$INCUS_STORAGE_ROOT/seele-cow/virtual-machines/$vm" "$populate"
  img="$INCUS_STORAGE_ROOT/seele-cow/virtual-machines/$vm/root.img"
  # Need a backup superblock (group 1 at 128MiB with 4k blocks).
  truncate -s 256M "$img"
  mkfs.ext4 -F -q "$img"
  mount -o loop "$img" "$populate"
  make_guest "$populate"
  umount "$populate"
  dd if=/dev/zero of="$img" bs=1 seek=1080 count=2 conv=notrunc status=none
  recovered="$(blkid -c /dev/null -o value -s TYPE "$img" 2>/dev/null || true)"
  check_eq "zeroed ext4 magic hides TYPE from blkid" "" "$recovered"
  stub_offline_loop_rescue
  APPLY=1
  FSCK_ONLY=1
  START_AFTER=0
  CURRENT_VM=""
  ATTACHED_LOOP=""
  MOUNTPOINT=""
  ATTACHED_PARTITION=""
  out="$(rescue_vm "$vm" 2>&1)" || rc=$?
  check_eq "zeroed superblock magic still reaches e2fsck (rescue exits 0)" "0" "$rc"
  check_not "zeroed superblock magic is not reported as a missing guest root" \
    grep -q 'Could not find a guest root filesystem' <<<"$out"
  check "unknown fstype still runs e2fsck" \
    grep -q 'running e2fsck anyway' <<<"$out"
  mkdir -p "$populate"
  if mount -o loop,ro "$img" "$populate" 2>/dev/null; then
    check "e2fsck recovered a mountable root from the backup superblock" \
      test -f "$populate/etc/os-release"
    umount "$populate"
  else
    fail "e2fsck recovered a mountable root from the backup superblock"
  fi
  FSCK_ONLY=0
}

if [[ $EUID -eq 0 ]] && command -v mkfs.ext4 >/dev/null 2>&1 && command -v losetup >/dev/null 2>&1 && command -v e2fsck >/dev/null 2>&1; then
  run_real_loop_e2e
  echo
  echo "== GPT UEFI+rootfs loop end-to-end =="
  if command -v sfdisk >/dev/null 2>&1 && { command -v mkfs.vfat >/dev/null 2>&1 || command -v mkfs.fat >/dev/null 2>&1; }; then
    run_gpt_loop_e2e
  else
    pass "GPT loop e2e skipped (need sfdisk and mkfs.vfat/fat)"
  fi
  echo
  echo "== corrupted root still reaches e2fsck =="
  run_unlink_root_dirs_fsck_e2e
  run_zeroed_superblock_magic_fsck_e2e
  echo
  echo "== all-VM SIGTERM/SIGINT leave no attach =="
  if command -v python3 >/dev/null 2>&1; then
    run_signal_interrupt_e2e TERM
    run_signal_interrupt_e2e INT
  else
    pass "signal e2e skipped (python3 not available)"
  fi
else
  pass "real loop e2e skipped (need root, losetup, mkfs.ext4, e2fsck); stubbed e2e still ran"
fi

echo
echo "== e2fsck exit codes and pass cap =="

check_eq "e2fsck 0 is clean" "clean" "$(e2fsck_outcome 0)"
check_eq "e2fsck 1 is fixed" "fixed" "$(e2fsck_outcome 1)"
check_eq "e2fsck 2 is fixed" "fixed" "$(e2fsck_outcome 2)"
check_eq "e2fsck 3 (1+2) is fixed" "fixed" "$(e2fsck_outcome 3)"
check_eq "e2fsck 4 is uncorrected" "uncorrected" "$(e2fsck_outcome 4)"
check_eq "e2fsck 5 (4+1) is uncorrected" "uncorrected" "$(e2fsck_outcome 5)"
check_eq "e2fsck 8 is operational" "operational" "$(e2fsck_outcome 8)"
check_eq "e2fsck 16 is operational" "operational" "$(e2fsck_outcome 16)"
check_eq "e2fsck 32 is operational" "operational" "$(e2fsck_outcome 32)"
check "e2fsck_outcome is used by fsck_ext_partition" \
  grep -q 'e2fsck_outcome' "$SCRIPT_DIR/rescue-runner-disks.sh"
check_eq "fsck pass cap is 3" "3" "$FSCK_MAX_PASSES"

FSCK_LOG="$WORK/e2fsck.log"
FSCK_SEQ=()
FSCK_CALLS=0
run_e2fsck() {
  local idx rc
  FSCK_CALLS=$((FSCK_CALLS + 1))
  printf 'e2fsck %s\n' "$*" >>"$FSCK_LOG"
  idx=$((FSCK_CALLS - 1))
  rc="${FSCK_SEQ[idx]:-0}"
  return "$rc"
}
_real_device_mounted="$(declare -f device_is_mounted)"
device_is_mounted() { return 1; }
MOUNTPOINT=""

: >"$FSCK_LOG"
FSCK_CALLS=0
FSCK_SEQ=(0)
APPLY=1
fsck_ext_partition /dev/fake-clean ext4 >/dev/null
check_eq "clean fsck stops after one pass" "1" "$FSCK_CALLS"
check "apply fsck invokes e2fsck -fy" grep -q -- '-fy /dev/fake-clean' "$FSCK_LOG"

: >"$FSCK_LOG"
FSCK_CALLS=0
FSCK_SEQ=(1 0)
fsck_ext_partition /dev/fake-fixed ext4 >/dev/null
check_eq "fixed then clean uses two passes" "2" "$FSCK_CALLS"

: >"$FSCK_LOG"
FSCK_CALLS=0
FSCK_SEQ=(1 1 1)
fsck_ext_partition /dev/fake-fixed-cap ext4 >"$WORK/fixed-cap.out" 2>&1
check_eq "three fixed exits stop at the pass cap" "3" "$FSCK_CALLS"
check "third pass still returning 1/2 warns that the filesystem is not fully clean" \
  grep -q 'filesystem is not fully clean' "$WORK/fixed-cap.out"

: >"$FSCK_LOG"
FSCK_CALLS=0
FSCK_SEQ=(4 4 4)
if ( fsck_ext_partition /dev/fake-uncorrected ext4 ) >/dev/null 2>&1; then
  fail "uncorrected errors after 3 passes abort"
else
  pass "uncorrected errors after 3 passes abort"
fi
check_eq "uncorrected fsck uses three passes then aborts" "3" "$(grep -c '^e2fsck ' "$FSCK_LOG")"

: >"$FSCK_LOG"
FSCK_CALLS=0
FSCK_SEQ=(8)
OPS_OUT="$(
  fsck_ext_partition /dev/fake-ops ext4 2>&1
)" && OPS_RC=0 || OPS_RC=$?
check_eq "operational e2fsck exit aborts immediately" "1" "$OPS_RC"
check_eq "operational e2fsck does not retry" "1" "$(grep -c '^e2fsck ' "$FSCK_LOG")"
check "exit 8 is reported as a clean abort" \
  grep -q 'e2fsck aborted on /dev/fake-ops (exit 8)' <<<"$OPS_OUT"

: >"$FSCK_LOG"
FSCK_CALLS=0
FSCK_SEQ=(0)
_real_blk_for_unknown="$(declare -f blk_fstype)"
blk_fstype() { printf '\n'; }
fsck_ext_partition /dev/fake-unknown >"$WORK/unknown-fs.out" 2>&1
check "empty fstype still runs e2fsck" grep -q 'running e2fsck anyway' "$WORK/unknown-fs.out"
check_eq "empty fstype invokes e2fsck once" "1" "$FSCK_CALLS"
eval "$_real_blk_for_unknown"

: >"$FSCK_LOG"
FSCK_CALLS=0
APPLY=0
fsck_ext_partition /dev/fake-dry ext4 >/dev/null
check_eq "dry-run fsck does not invoke e2fsck" "0" "$FSCK_CALLS"
DRY_FSCK_OUT="$(APPLY=0 fsck_ext_partition /dev/fake-dry ext4)"
check "dry-run fsck reports e2fsck -fy" grep -q 'would run e2fsck -fy' <<<"$DRY_FSCK_OUT"

APPLY=1
SKIP_FSCK_OUT="$(fsck_ext_partition /dev/fake-vfat vfat)"
check "vfat is not fscked" grep -q 'Skipping e2fsck' <<<"$SKIP_FSCK_OUT"
check_eq "vfat skip does not invoke e2fsck" "0" "$FSCK_CALLS"

device_is_mounted() { return 0; }
if ( APPLY=1 fsck_ext_partition /dev/fake-mounted ext4 ) >/dev/null 2>&1; then
  fail "fsck refuses a mounted filesystem"
else
  pass "fsck refuses a mounted filesystem"
fi
eval "$_real_device_mounted"
unset -f run_e2fsck
run_e2fsck() { e2fsck "$@"; }

check "mount_guest_root fscks before the rw mount" \
  awk '/^mount_guest_root\(\)/,/^}/ {
         if ($0 ~ /fsck_ext_partition/) f=NR
         if ($0 ~ /mount_guest_rw/) m=NR
       }
       END { exit !(f && m && f<m) }' \
    "$SCRIPT_DIR/rescue-runner-disks.sh"
check "select_rootfs_partition umounts before fsck" \
  grep -q 'refusing lazy umount before fsck' "$SCRIPT_DIR/rescue-runner-disks.sh"

_real_select_root="$(declare -f select_rootfs_partition)"
_real_fsck_ext="$(declare -f fsck_ext_partition)"
_real_try_mount_for_dry="$(declare -f try_mount_ro)"
_real_blk_for_dry="$(declare -f blk_fstype)"
select_rootfs_partition() { ATTACHED_PARTITION=/dev/fake-unmountable; }
fsck_ext_partition() { printf 'dry-run: would run e2fsck -fy on %s (up to %s passes)\n' "$1" "$FSCK_MAX_PASSES"; }
try_mount_ro() { return 1; }
blk_fstype() { printf 'ext4\n'; }
APPLY=0
FSCK_ONLY=0
CURRENT_VM=dry-unmount
ATTACHED_PARENT=/dev/loop0
DRY_UNMOUNT_OUT="$(mount_guest_root 2>&1)" && DRY_UNMOUNT_RC=0 || DRY_UNMOUNT_RC=$?
check_eq "dry-run unmountable root does not die" "0" "$DRY_UNMOUNT_RC"
check "dry-run unmountable root reports cannot preview cleanup" \
  grep -q 'would run e2fsck -fy; cannot preview cleanup' <<<"$DRY_UNMOUNT_OUT"
check_not "dry-run unmountable root does not claim a missing guest root" \
  grep -q 'Could not find a guest root filesystem' <<<"$DRY_UNMOUNT_OUT"
eval "$_real_select_root"
eval "$_real_fsck_ext"
eval "$_real_try_mount_for_dry"
eval "$_real_blk_for_dry"
CURRENT_VM=""
ATTACHED_PARENT=""
ATTACHED_PARTITION=""
APPLY=0

echo
echo "== stuck VM console detection =="

SAMPLE_CONSOLE=$'rootfs: Inodes that were part of a corrupted orphan linked list found.\nrootfs: UNEXPECTED INCONSISTENCY; RUN fsck MANUALLY.\nfsck exited with status code 4\nThe root filesystem on /dev/sda2 requires a manual fsck\n(initramfs)\n'
check "sample initramfs fsck console log is detected" \
  console_log_shows_initramfs_fsck "$SAMPLE_CONSOLE"
check "RUN fsck MANUALLY alone is detected" \
  console_log_shows_initramfs_fsck $'EXT4-fs error\nRUN fsck MANUALLY.\n'
check "(initramfs) prompt alone is detected" \
  console_log_shows_initramfs_fsck $'BusyBox v1.36.1\n(initramfs)\n'
check_not "a healthy console log is not detected as initramfs fsck" \
  console_log_shows_initramfs_fsck $'Booting Linux\nReached target Graphical Interface.\n'
check_eq "repair command for selee-trotter-01" \
  "sudo ./rescue-runner-disks.sh --apply --fsck-only --start --vm selee-trotter-01" \
  "$(rescue_fsck_repair_cmd selee-trotter-01)"

STATUS_STUCK="$(bash -c '
  set -Eeuo pipefail
  status_script="$1"
  sample="$2"
  # shellcheck source=/dev/null
  source "$status_script"
  if console_log_shows_initramfs_fsck "$sample"; then
    printf "status-detects-sample\n"
  fi
  printf "cmd=%s\n" "$(rescue_fsck_repair_cmd selee-trotter-01)"
' _ "$SCRIPT_DIR/runner-fleet-status.sh" "$SAMPLE_CONSOLE")"
check "status detects the sample console log" \
  grep -q 'status-detects-sample' <<<"$STATUS_STUCK"
check "status prints the same repair command" \
  grep -q 'sudo ./rescue-runner-disks.sh --apply --fsck-only --start --vm selee-trotter-01' \
    <<<"$STATUS_STUCK"

check "heal prints the fsck-only repair command" \
  grep -q 'sudo ./rescue-runner-disks.sh --apply --fsck-only --start --vm' \
    "$SCRIPT_DIR/heal-runners.sh"
check "bounded helper reads the guest console log" \
  grep -q 'console --show-log' "$SCRIPT_DIR/incus-bounded.sh"
check "bounded helper uses timeout -k" \
  grep -q 'timeout -k' "$SCRIPT_DIR/incus-bounded.sh"
check "bounded helper uses -T for exec" \
  grep -qE 'exec -T "' "$SCRIPT_DIR/incus-bounded.sh"
check_not "bounded helper does not pass -T together with --mode" \
  grep -E 'exec -T.*--mode=|--mode=.*-T' "$SCRIPT_DIR/incus-bounded.sh"
check "bounded helper stdin is /dev/null" \
  grep -q '</dev/null' "$SCRIPT_DIR/incus-bounded.sh"
check "bounded helper keeps the function-mock path" \
  grep -q 'incus_is_function_mock' "$SCRIPT_DIR/incus-bounded.sh"
check "rescue sources the bounded probe helper via cleanup" \
  grep -q 'incus-bounded.sh' "$SCRIPT_DIR/cleanup-runner-disks.sh"
check "status sources the bounded probe helper" \
  grep -q 'incus-bounded.sh' "$SCRIPT_DIR/runner-fleet-status.sh"
check "heal sources the bounded probe helper" \
  grep -q 'incus-bounded.sh' "$SCRIPT_DIR/heal-runners.sh"
check "restart sources the bounded probe helper" \
  grep -q 'incus-bounded.sh' "$SCRIPT_DIR/restart-runners.sh"
check "rescue --start waits with wait_for_incus_agent" \
  grep -q 'wait_for_incus_agent' "$SCRIPT_DIR/rescue-runner-disks.sh"
check "restart wait_for_agent uses wait_for_incus_agent" \
  grep -q 'wait_for_incus_agent' "$SCRIPT_DIR/restart-runners.sh"
check "heal wait_for_agent uses wait_for_incus_agent" \
  grep -q 'wait_for_incus_agent' "$SCRIPT_DIR/heal-runners.sh"
check_not "heal wait_for_agent does not also call diagnose_vm_boot" \
  bash -c 'awk "/^wait_for_agent\\(\\)/,/^}/" "$1" | grep -q diagnose_vm_boot' \
    _ "$SCRIPT_DIR/heal-runners.sh"
check "bounded helper kills the timeout process group" \
  grep -q 'kill -TERM -- -"$pid"' "$SCRIPT_DIR/incus-bounded.sh"
check "rescue --start disables the fsck-only hint" \
  grep -q 'INCUS_AGENT_WAIT_SUGGEST_RESCUE=0' "$SCRIPT_DIR/rescue-runner-disks.sh"
check "all-VM rescue exits on SIGINT/SIGTERM instead of continuing" \
  grep -qE 'rc == 130 \|\| rc == 143' "$SCRIPT_DIR/rescue-runner-disks.sh"
check "agent wait has an overall wall-clock deadline" \
  grep -q 'INCUS_AGENT_WAIT_SECONDS' "$SCRIPT_DIR/incus-bounded.sh"
check "agent wait reads the console every 5th iteration" \
  grep -q 'iter % 5' "$SCRIPT_DIR/incus-bounded.sh"
check "cleanup pings the agent before exec on a RUNNING VM" \
  grep -q 'incus_agent_ping' "$SCRIPT_DIR/cleanup-runner-disks.sh"
check_not "heal does not execute rescue --fsck-only unattended" \
  grep -E 'rescue-runner-disks\.sh" --apply --fsck-only' "$SCRIPT_DIR/heal-runners.sh"
check "status reports INITRAMFS_FSCK health" \
  grep -q 'INITRAMFS_FSCK' "$SCRIPT_DIR/runner-fleet-status.sh"
check "README documents --fsck-only repair of selee-trotter-01" \
  grep -q 'sudo ./rescue-runner-disks.sh --apply --fsck-only --start --vm selee-trotter-01' \
    "$SCRIPT_DIR/README.md"

echo
echo "== hanging incus exec is bounded =="

HANG_BIN="$WORK/hang-bin"
mkdir -p "$HANG_BIN"
CHILD_PID_FILE="$WORK/hang.child"
INCUS_HANG_LOG="$WORK/hang.incus.log"
: >"$INCUS_HANG_LOG"
cat >"$HANG_BIN/incus" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >>"$INCUS_HANG_LOG"
# Mirror incus: -T / -t cannot be combined with --mode.
tflag=0 modeflag=0
for arg in "\$@"; do
  case "\$arg" in
    -T|-t) tflag=1 ;;
    --mode|--mode=*) modeflag=1 ;;
  esac
done
if ((tflag && modeflag)); then
  printf "You can't pass -t or -T at the same time as --mode\n" >&2
  exit 1
fi
case "\$*" in
  exec\ *\ --\ true)
    trap '' TERM INT
    sleep 600 &
    printf '%s\n' "\$!" >"$CHILD_PID_FILE"
    while :; do sleep 60; done
    ;;
  console\ --show-log*)
    printf '%s\n' 'rootfs: UNEXPECTED INCONSISTENCY; RUN fsck MANUALLY.'
    printf '%s\n' '(initramfs)'
    ;;
  list\ *\ --format\ csv\ -c\ s)
    printf 'RUNNING\n'
    ;;
  list\ *\ --format\ json)
    printf '[{"last_used_at":"0001-01-01T00:00:00Z"}]\n'
    ;;
  stop\ *\ --force)
    printf 'stop-force %s\n' "\$*" >>"$INCUS_HANG_LOG"
    ;;
  info\ *\ --show-log)
    printf 'qemu: machine stopped\n'
    ;;
  *)
    exit 0
    ;;
esac
EOF
chmod +x "$HANG_BIN/incus"

BOTH_RC=0
"$HANG_BIN/incus" exec -T --mode=non-interactive both-vm -- true >/dev/null 2>&1 || BOTH_RC=$?
check_eq "PATH fake incus rejects -T together with --mode" "1" "$BOTH_RC"
: >"$INCUS_HANG_LOG"

HANG_START="$(date +%s)"
HANG_RC=0
INCUS_PROBE_SECONDS=1 INCUS_PROBE_KILL_AFTER=1 \
  PATH="$HANG_BIN:$PATH" bash -c '
    set -Eeuo pipefail
    unset -f incus 2>/dev/null || true
    # shellcheck source=/dev/null
    source "$1"
    incus_agent_ping hung-vm
  ' _ "$SCRIPT_DIR/incus-bounded.sh" >/dev/null 2>&1 || HANG_RC=$?
HANG_ELAPSED=$(( $(date +%s) - HANG_START ))
check "hanging incus exec ping is classified as failure" \
  bash -c '(( "$1" != 0 ))' _ "$HANG_RC"
if ((HANG_ELAPSED <= 8)); then
  pass "hanging incus exec ping returned in ${HANG_ELAPSED}s"
else
  fail "hanging incus exec ping took ${HANG_ELAPSED}s (expected <=8s)"
fi
sleep 0.4
if [[ -s "$CHILD_PID_FILE" ]] && kill -0 "$(cat "$CHILD_PID_FILE")" 2>/dev/null; then
  kill -KILL "$(cat "$CHILD_PID_FILE")" 2>/dev/null || true
  fail "hanging incus exec left a child after timeout -k"
else
  pass "hanging incus exec child was killed"
fi
check "hanging ping used -T" grep -qE '(^| )-T( |$)' "$INCUS_HANG_LOG"
check_not "hanging ping did not pass --mode with -T" \
  grep -E -- '--mode=' "$INCUS_HANG_LOG"

HEALTH_BIN="$WORK/health-bin"
mkdir -p "$HEALTH_BIN"
HEALTH_LOG="$WORK/health.incus.log"
: >"$HEALTH_LOG"
cat >"$HEALTH_BIN/incus" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >>"$HEALTH_LOG"
tflag=0 modeflag=0
for arg in "\$@"; do
  case "\$arg" in
    -T|-t) tflag=1 ;;
    --mode|--mode=*) modeflag=1 ;;
  esac
done
if ((tflag && modeflag)); then
  printf "You can't pass -t or -T at the same time as --mode\n" >&2
  exit 1
fi
case "\$*" in
  exec\ -T\ healthy-vm\ --\ true) exit 0 ;;
  exec\ *\ --\ true) exit 1 ;;
  *) exit 0 ;;
esac
EOF
chmod +x "$HEALTH_BIN/incus"
HEALTH_RC=0
PATH="$HEALTH_BIN:$PATH" bash -c '
  set -Eeuo pipefail
  unset -f incus 2>/dev/null || true
  # shellcheck source=/dev/null
  source "$1"
  incus_agent_ping healthy-vm
' _ "$SCRIPT_DIR/incus-bounded.sh" >/dev/null 2>&1 || HEALTH_RC=$?
check_eq "PATH incus ping of a healthy VM succeeds" "0" "$HEALTH_RC"
check "healthy PATH ping used -T" grep -qE '(^| )exec -T ' "$HEALTH_LOG"
check_not "healthy PATH ping did not pass --mode with -T" \
  grep -E -- '--mode=' "$HEALTH_LOG"

: >"$INCUS_HANG_LOG"
STUCK_HANG_RC=0
STUCK_HANG_OUT="$(
  INCUS_PROBE_SECONDS=1 INCUS_PROBE_KILL_AFTER=1 \
    PATH="$HANG_BIN:$PATH" bash -c '
      set -Eeuo pipefail
      unset -f incus 2>/dev/null || true
      # shellcheck source=/dev/null
      source "$1/rescue-runner-disks.sh"
      APPLY=1
      prepare_vm_for_attach hung-vm
      printf "hint=%s restart=%s\n" "$LEFT_STOPPED_HINT" "$RESTART_AFTER_FSCK"
    ' _ "$SCRIPT_DIR"
)" || STUCK_HANG_RC=$?
check_eq "timed-out probe still force-stops a stuck VM" "0" "$STUCK_HANG_RC"
check "timed-out probe classified as agent-down proceeds to stop --force" \
  grep -q 'stop hung-vm --force' "$INCUS_HANG_LOG"
check "timed-out stuck VM is marked to restart after fsck" \
  grep -q 'restart=1' <<<"$STUCK_HANG_OUT"
check "timed-out stuck VM records the STOPPED hint" \
  grep -q 'hint=hung-vm' <<<"$STUCK_HANG_OUT"

echo
echo "== agent wait overall deadline =="

WAIT_START="$(date +%s)"
WAIT_RC=0
WAIT_OUT="$(
  INCUS_AGENT_WAIT_SECONDS=1 INCUS_PROBE_SECONDS=1 \
    bash -c '
      set -Eeuo pipefail
      # shellcheck source=/dev/null
      source "$1"
      incus() {
        case "$*" in
          exec*) return 1 ;;
          "list wait-vm --format csv -c s") printf "RUNNING\n" ;;
          console*) printf "last console line\n(initramfs)\n" ;;
          *) return 0 ;;
        esac
      }
      wait_for_incus_agent wait-vm
    ' _ "$SCRIPT_DIR/incus-bounded.sh" 2>&1
)" || WAIT_RC=$?
WAIT_ELAPSED=$(( $(date +%s) - WAIT_START ))
check "agent wait returns non-zero when the guest never answers" \
  bash -c '(( "$1" != 0 ))' _ "$WAIT_RC"
if ((WAIT_ELAPSED <= 6)); then
  pass "agent wait deadline elapsed in ${WAIT_ELAPSED}s"
else
  fail "agent wait took ${WAIT_ELAPSED}s (expected <=6s)"
fi
check "agent wait reports VM state" grep -q 'VM state: RUNNING' <<<"$WAIT_OUT"
check "agent wait prints last console log lines" \
  grep -q 'last console line' <<<"$WAIT_OUT"
check "agent wait prints the next rescue command" \
  grep -q -- '--apply --fsck-only --start --vm wait-vm' <<<"$WAIT_OUT"

START_WAIT_RC=0
START_WAIT_OUT="$(
  INCUS_AGENT_WAIT_SECONDS=1 \
    bash -c '
      set -Eeuo pipefail
      # shellcheck source=/dev/null
      source "$1/rescue-runner-disks.sh"
      INCUS_AGENT_WAIT_SECONDS=1
      incus() {
        case "$*" in
          "start wait-vm") return 0 ;;
          exec*) return 1 ;;
          list*) printf "RUNNING\n" ;;
          console*) printf "post-fsck console\n(initramfs)\n" ;;
          *) return 0 ;;
        esac
      }
      vm_runner_service() { printf ""; }
      start_vm_after_rescue wait-vm
    ' _ "$SCRIPT_DIR" 2>&1
)" || START_WAIT_RC=$?
check "rescue --start fails clearly when the agent never comes up" \
  bash -c '(( "$1" != 0 ))' _ "$START_WAIT_RC"
check "rescue --start wait reports VM state" \
  grep -q 'VM state: RUNNING' <<<"$START_WAIT_OUT"
check "rescue --start wait prints console lines" \
  grep -q 'post-fsck console' <<<"$START_WAIT_OUT"
check_not "rescue --start does not suggest running rescue --fsck-only again" \
  grep -q -- '--apply --fsck-only --start --vm wait-vm' <<<"$START_WAIT_OUT"
check "rescue --start wait names the agent failure" \
  grep -q 'Incus agent did not become ready' <<<"$START_WAIT_OUT"

RESTART_WAIT_OUT="$(
  INCUS_AGENT_WAIT_SECONDS=1 \
    bash -c '
      set -Eeuo pipefail
      # shellcheck source=/dev/null
      source "$1/incus-bounded.sh"
      incus() {
        case "$*" in
          exec*) return 1 ;;
          list*) printf "RUNNING\n" ;;
          console*) printf "restart console\n" ;;
          *) return 0 ;;
        esac
      }
      wait_for_incus_agent restart-vm
    ' _ "$SCRIPT_DIR" 2>&1
)" || true
check "restart wait loop reports instead of hanging" \
  grep -q 'agent did not become available' <<<"$RESTART_WAIT_OUT"
check_not "restart wait does not suggest rescue when the console is not initramfs fsck" \
  grep -q -- '--apply --fsck-only --start --vm restart-vm' <<<"$RESTART_WAIT_OUT"

STOPPED_WAIT_OUT="$(
  INCUS_AGENT_WAIT_SECONDS=1 \
    bash -c '
      set -Eeuo pipefail
      # shellcheck source=/dev/null
      source "$1/incus-bounded.sh"
      incus() {
        case "$*" in
          exec*) return 1 ;;
          list*) printf "STOPPED\n" ;;
          info*) printf "qemu: machine stopped\n" ;;
          console*) printf "booting\n" ;;
          *) return 0 ;;
        esac
      }
      wait_for_incus_agent stopped-vm
    ' _ "$SCRIPT_DIR" 2>&1
)" || true
check "stopped-VM wait prints incus info --show-log" \
  grep -q 'qemu: machine stopped' <<<"$STOPPED_WAIT_OUT"
check_not "stopped-VM wait does not suggest rescue --fsck-only" \
  grep -q -- '--apply --fsck-only --start --vm stopped-vm' <<<"$STOPPED_WAIT_OUT"

run_probe_signal_e2e() {
  local sig="$1"
  local helper="$WORK/probe-${sig}.sh" log="$WORK/probe-${sig}.log"
  local pidfile="$WORK/probe-${sig}.pid" childfile="$WORK/probe-${sig}.child"
  local bin="$WORK/hang-bin-${sig}"
  mkdir -p "$bin"
  cat >"$bin/incus" <<EOF
#!/usr/bin/env bash
tflag=0 modeflag=0
for arg in "\$@"; do
  case "\$arg" in
    -T|-t) tflag=1 ;;
    --mode|--mode=*) modeflag=1 ;;
  esac
done
if ((tflag && modeflag)); then
  printf "You can't pass -t or -T at the same time as --mode\n" >&2
  exit 1
fi
case "\$*" in
  exec\ *\ --\ true)
    trap '' TERM INT
    sleep 600 &
    printf '%s\n' "\$!" >"$childfile"
    while :; do sleep 60; done
    ;;
  *) exit 0 ;;
esac
EOF
  chmod +x "$bin/incus"
  cat >"$helper" <<EOF
#!/usr/bin/env bash
set -Eeuo pipefail
printf '%s\n' "\$\$" >"$pidfile"
export INCUS_PROBE_SECONDS=30
export INCUS_PROBE_KILL_AFTER=5
export PATH="$bin:\$PATH"
unset -f incus 2>/dev/null || true
# shellcheck source=/dev/null
source "$SCRIPT_DIR/incus-bounded.sh"
incus_agent_ping hung-vm
printf 'ping-returned\n' >>"$log"
EOF
  chmod +x "$helper"
  : >"$log"
  rm -f "$childfile" "$pidfile"
  python3 -c 'import os, signal, sys
signal.signal(signal.SIGINT, signal.SIG_DFL)
signal.signal(signal.SIGTERM, signal.SIG_DFL)
os.setsid()
os.execv("/bin/bash", ["bash", sys.argv[1]])' "$helper" >>"$log" 2>&1 &
  for _ in $(seq 1 40); do
    [[ -s "$pidfile" && -s "$childfile" ]] && break
    sleep 0.1
  done
  local leader child leftover
  leader="$(cat "$pidfile" 2>/dev/null || true)"
  child="$(cat "$childfile" 2>/dev/null || true)"
  if [[ -z "$leader" ]]; then
    fail "SIG${sig} during probe: helper never started"
    return 0
  fi
  sleep 0.2
  kill -s "$sig" -- -"$leader" 2>/dev/null || kill -s "$sig" "$leader" 2>/dev/null || true
  for _ in $(seq 1 40); do
    kill -0 "$leader" 2>/dev/null || break
    sleep 0.1
  done
  if kill -0 "$leader" 2>/dev/null; then
    kill -KILL -"$leader" 2>/dev/null || kill -KILL "$leader" 2>/dev/null || true
    if [[ -n "$child" ]]; then kill -KILL "$child" 2>/dev/null || true; fi
    pkill -KILL -f "$bin/incus" 2>/dev/null || true
    fail "SIG${sig} during probe: helper still running"
    return 0
  fi
  pass "SIG${sig} during probe stops the run"
  sleep 0.3
  leftover=0
  if [[ -n "$child" ]] && kill -0 "$child" 2>/dev/null; then
    leftover=1
  fi
  if pgrep -f "$bin/incus" >/dev/null 2>&1; then
    leftover=1
  fi
  if ((leftover)); then
    if [[ -n "$child" ]]; then kill -KILL "$child" 2>/dev/null || true; fi
    pkill -KILL -f "$bin/incus" 2>/dev/null || true
    fail "SIG${sig} during probe left a descendant"
  else
    pass "SIG${sig} during probe left no descendants"
  fi
  check_not "SIG${sig} during probe does not let the ping return as agent-down" \
    grep -q 'ping-returned' "$log"
}

if command -v python3 >/dev/null 2>&1; then
  run_probe_signal_e2e INT
  run_probe_signal_e2e TERM
else
  pass "SIGINT during probe skipped (python3 not available)"
  pass "SIGTERM during probe skipped (python3 not available)"
fi

echo
echo "== prevention wiring =="

check "the guest cleaner is valid bash" bash -n "$SCRIPT_DIR/rescue-runner-disks.sh"
check "incus-bounded.sh is valid bash" bash -n "$SCRIPT_DIR/incus-bounded.sh"
check "heal-runners.sh is valid bash" bash -n "$SCRIPT_DIR/heal-runners.sh"
check "runner-fleet-status.sh is valid bash" bash -n "$SCRIPT_DIR/runner-fleet-status.sh"
check "restart-runners.sh is valid bash" bash -n "$SCRIPT_DIR/restart-runners.sh"
check "cleanup-runner-disks.sh is valid bash" bash -n "$SCRIPT_DIR/cleanup-runner-disks.sh"
check "cleanup points STOPPED/ERROR VMs at rescue" \
  grep -q 'rescue-runner-disks.sh --vm' "$SCRIPT_DIR/cleanup-runner-disks.sh"
check "the provisioner enforces MIN_HOST_FREE_GIB" \
  grep -q 'MIN_HOST_FREE_GIB' "$SCRIPT_DIR/provision-seele-runners.sh"
check "the provisioner refuses a pool that would eat the host reserve" \
  grep -q 'required reserve is' "$SCRIPT_DIR/provision-seele-runners.sh"
check "heal skips pool growth when the host is critically full" \
  grep -q 'Not growing pool' "$SCRIPT_DIR/heal-runners.sh"
check "heal prints the rescue command instead of running it" \
  grep -q 'sudo ./rescue-runner-disks.sh --apply' "$SCRIPT_DIR/heal-runners.sh"
check_not "heal does not execute rescue --apply unattended" \
  grep -E 'rescue-runner-disks\.sh" --apply' "$SCRIPT_DIR/heal-runners.sh"
check "heal validates MIN_HOST_FREE_GIB" \
  grep -q 'MIN_HOST_FREE_GIB must be a positive integer' "$SCRIPT_DIR/heal-runners.sh"
check "status warns on host disks at 85%" \
  grep -q 'HOST_WARN_PERCENT=85' "$SCRIPT_DIR/runner-fleet-status.sh"
check "README documents the rescue commands" \
  grep -q 'sudo ./rescue-runner-disks.sh --apply --start --vm selee-trotter-01' \
    "$SCRIPT_DIR/README.md"
check "README notes rescue cannot help if the pool fs fails to mount" \
  grep -q 'pool filesystem itself fails to mount' "$SCRIPT_DIR/README.md"
check "near-zero space uses btrfs filesystem usage" \
  grep -q 'btrfs filesystem usage' "$SCRIPT_DIR/rescue-runner-disks.sh"

STATUS_REPORT="$(bash -c '
  set -Eeuo pipefail
  status_script="$1"
  # shellcheck source=/dev/null
  source "$status_script"
  WARNINGS=()
  percent_warning "host root disk" 84 85 95
  printf "count84=%s\n" "${#WARNINGS[@]}"
  WARNINGS=()
  percent_warning "host root disk" 85 85 95
  printf "count85=%s\n" "${#WARNINGS[@]}"
  printf "warn85=%s\n" "${WARNINGS[0]}"
  WARNINGS=()
  percent_warning "Incus pool seele-cow" 95 85 95
  printf "warn95=%s\n" "${WARNINGS[0]}"
' _ "$SCRIPT_DIR/runner-fleet-status.sh")"
check_eq "84% is below the host warning threshold" "0" "$(sed -n "s/^count84=//p" <<<"$STATUS_REPORT")"
check_eq "85% raises an orange host warning" "1" "$(sed -n "s/^count85=//p" <<<"$STATUS_REPORT")"
check "the 85% warning is orange" grep -q "🟠" <<<"$STATUS_REPORT"
check "95% raises a red pool warning" grep -q "🔴" <<<"$STATUS_REPORT"

echo
printf 'passed: %s   failed: %s\n' "$PASSED" "$FAILED"
((FAILED == 0))
