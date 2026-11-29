#!/usr/bin/env bash
set -Eeuo pipefail

# Unit tests for offline rescue and host free-space prevention.
# Never touches Incus, qemu-nbd, or a real runner: helpers run against a
# synthetic guest tree and mocked tools.
#
#   ./tests/rescue-runner-disks.test.sh

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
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
trap 'rm -rf -- "$WORK"' EXIT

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
echo "== dry-run writes nothing =="

GUEST="$WORK/dry-guest"
make_guest "$GUEST"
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

GUEST="$WORK/apply-guest"
make_guest "$GUEST"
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
echo "== owned-only guard =="

INCUS_LOG="$WORK/incus.log"
incus() {
  printf '%s\n' "$*" >>"$INCUS_LOG"
  case "$*" in
    "info selee-trotter-01"|"info lux-poro-01") return 0 ;;
    "info foreign-vm") return 0 ;;
    "info missing-vm") return 1 ;;
    "config get selee-trotter-01 user.seele.role") printf 'github-runner-v1\n' ;;
    "config get lux-poro-01 user.seele.role") printf 'forgejo-runner-v1\n' ;;
    "config get foreign-vm user.seele.role") printf '\n' ;;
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
echo "== skip busy running VMs =="

vm_state() {
  case "$1" in
    busy-vm) printf 'RUNNING\n' ;;
    idle-vm) printf 'RUNNING\n' ;;
    error-vm) printf 'ERROR\n' ;;
    *) printf 'STOPPED\n' ;;
  esac
}
vm_job_is_active() {
  [[ "$1" == busy-vm ]]
}

BUSY_OUT="$(ensure_vm_stopped busy-vm 2>&1)" && BUSY_RC=0 || BUSY_RC=$?
check_eq "a busy running VM is skipped" "2" "$BUSY_RC"
check "the skip mentions cleanup-runner-disks.sh --force" grep -q 'cleanup-runner-disks.sh --force' <<<"$BUSY_OUT"

APPLY=0
IDLE_OUT="$(ensure_vm_stopped idle-vm)"
check "dry-run would stop an idle running VM" grep -q 'would stop idle running VM' <<<"$IDLE_OUT"

ERROR_OUT="$(ensure_vm_stopped error-vm)"
check "dry-run would force-stop an ERROR VM" grep -q 'would force-stop ERROR VM' <<<"$ERROR_OUT"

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
chmod +x "$STUB"/mountpoint "$STUB"/umount "$STUB"/qemu-nbd "$STUB"/kpartx "$STUB"/losetup

set +e
PATH="$STUB:$PATH" bash -c '
  set -Eeuo pipefail
  # shellcheck source=/dev/null
  source "'"$SCRIPT_DIR"'/rescue-runner-disks.sh"
  MOUNTPOINT="'"$WORK"'/mnt"
  ATTACHED_NBD=/dev/nbd0
  ATTACHED_LOOP=/dev/loop7
  ATTACHED_KPARTX=/dev/mapper/demo
  trap detach_disk EXIT
  false
'
set -e
check "trap unmounts the guest root" grep -q 'umount' "$TRACE"
check "trap disconnects qemu-nbd" grep -q 'qemu-nbd --disconnect /dev/nbd0' "$TRACE"
check "trap detaches the loop device" grep -q 'losetup -d /dev/loop7' "$TRACE"
check "trap removes kpartx maps" grep -q 'kpartx -d /dev/mapper/demo' "$TRACE"

echo
echo "== disk location =="

POOL_ROOT="$WORK/incus-pools"
VM_DIR="$POOL_ROOT/seele-cow/virtual-machines/selee-trotter-01"
mkdir -p "$VM_DIR"
printf 'QFI\xfbnot-a-real-qcow\n' >"$VM_DIR/qemu.qcow2"
export INCUS_STORAGE_ROOT="$POOL_ROOT"
check_eq "find_vm_disk locates the qcow2" "$VM_DIR/qemu.qcow2" "$(find_vm_disk selee-trotter-01 seele-cow)"
check "is_qcow2_image detects the QCOW magic" is_qcow2_image "$VM_DIR/qemu.qcow2"
printf 'not-qcow\n' >"$VM_DIR/root.img"
check_not "a raw file is not qcow2" is_qcow2_image "$VM_DIR/root.img"

echo
echo "== host reserve =="

check "a 40 GiB pool on 60 GiB free with 12 GiB reserve fits" \
  pool_size_fits_host_reserve 60 40 12
check_not "a 50 GiB pool on 60 GiB free with 12 GiB reserve does not fit" \
  pool_size_fits_host_reserve 60 50 12
check_eq "host_reserve_remaining with a zero delta is free space" \
  "$(host_mount_free_bytes /)" "$(host_reserve_remaining / 0)"
FREE_BYTES="$(host_mount_free_bytes /)"
check "host_mount_free_bytes returns a number" bash -c '[[ "$1" =~ ^[0-9]+$ ]]' _ "$FREE_BYTES"
PCT="$(host_mount_percent /)"
check "host_mount_percent returns a number" bash -c '[[ "$1" =~ ^[0-9]+$ ]]' _ "$PCT"

echo
echo "== command line =="

parse_args --apply --start --vm selee-trotter-01
check_eq "--apply is parsed" "1" "$APPLY"
check_eq "--start is parsed" "1" "$START_AFTER"
check_eq "--vm is parsed" "selee-trotter-01" "$TARGET_VM"
check_eq "--vm selects single-VM mode" "vm" "$MODE"

parse_args --dry-run
check_eq "--dry-run clears apply" "0" "$APPLY"
check_eq "a fresh parse clears --start" "0" "$START_AFTER"
check_eq "a fresh parse clears --vm" "" "$TARGET_VM"

if ( parse_args --not-a-flag ) >/dev/null 2>&1; then
  fail "an unknown option is rejected"
else
  pass "an unknown option is rejected"
fi

echo
echo "== prevention wiring =="

check "the guest cleaner is valid bash" bash -n "$SCRIPT_DIR/rescue-runner-disks.sh"
check "cleanup points STOPPED/ERROR VMs at rescue" \
  grep -q 'rescue-runner-disks.sh --vm' "$SCRIPT_DIR/cleanup-runner-disks.sh"
check "the provisioner enforces MIN_HOST_FREE_GIB" \
  grep -q 'MIN_HOST_FREE_GIB' "$SCRIPT_DIR/provision-seele-runners.sh"
check "the provisioner refuses a pool that would eat the host reserve" \
  grep -q 'required reserve is' "$SCRIPT_DIR/provision-seele-runners.sh"
check "heal skips pool growth when the host is critically full" \
  grep -q 'Not growing pool' "$SCRIPT_DIR/heal-runners.sh"
check "heal runs live cleanup plus offline rescue when the host is critically full" \
  grep -q 'rescue-runner-disks.sh --apply' "$SCRIPT_DIR/heal-runners.sh"
check "status warns on host disks at 85%" \
  grep -q 'HOST_WARN_PERCENT=85' "$SCRIPT_DIR/runner-fleet-status.sh"
check "README documents the rescue commands" \
  grep -q 'sudo ./rescue-runner-disks.sh --apply --start --vm selee-trotter-01' \
    "$SCRIPT_DIR/README.md"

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
