# shellcheck shell=bash
# Bounded, non-interactive Incus probes. Sourced by fleet scripts.
# timeout(1) cannot invoke a shell-function mock of incus (tests override it).
#
# A VM stuck at the initramfs fsck prompt is RUNNING but its agent never
# answers. `incus exec` then grabs the TTY, exits as a zombie, and
# `timeout` without -k waits forever. Ctrl+C is ignored because the
# shell is waiting on that timeout. These helpers:
#   - skip timeout when `incus` is a function (the test mock path)
#   - otherwise run `timeout -k` with stdin from /dev/null
#   - force non-interactive exec with -T (incus rejects combining that with --mode)
#   - kill the in-flight probe on SIGINT/SIGTERM so the script can exit

[[ -n "${_INCUS_BOUNDED_LOADED:-}" ]] && return 0
_INCUS_BOUNDED_LOADED=1

# Defaults; override per-process with INCUS_PROBE_SECONDS,
# INCUS_PROBE_KILL_AFTER, INCUS_AGENT_WAIT_SECONDS. Read at call time
# so tests can shorten them after sourcing.
# Set INCUS_AGENT_WAIT_SUGGEST_RESCUE=0 to suppress the fsck-only rescue
# hint (rescue --start already ran e2fsck).

_INCUS_PROBE_PIDS=()

incus_is_function_mock() {
  [[ "$(type -t incus 2>/dev/null || true)" == function ]]
}

incus_probe_forget() {
  local gone="$1" pid
  local -a keep=()
  for pid in ${_INCUS_PROBE_PIDS[@]+"${_INCUS_PROBE_PIDS[@]}"}; do
    [[ "$pid" == "$gone" ]] || keep+=("$pid")
  done
  _INCUS_PROBE_PIDS=("${keep[@]+"${keep[@]}"}")
}

# GNU timeout without --foreground puts itself in a new process group
# (pgid = timeout's pid) that also contains the command and its
# grandchildren. Signal that group so a TERM-ignoring incus child and
# any pty-holding grandchild die together.
incus_kill_probes() {
  local pid
  for pid in ${_INCUS_PROBE_PIDS[@]+"${_INCUS_PROBE_PIDS[@]}"}; do
    [[ -n "$pid" ]] || continue
    kill -TERM -- -"$pid" 2>/dev/null || true
    sleep 0.2
    kill -KILL -- -"$pid" 2>/dev/null || true
    kill -KILL "$pid" 2>/dev/null || true
  done
  _INCUS_PROBE_PIDS=()
}

incus_probe_on_int() {
  incus_kill_probes
  exit 130
}

incus_probe_on_term() {
  incus_kill_probes
  exit 143
}

# Run `incus "$@"`. Function mocks are called directly. Otherwise the
# command is bounded with timeout -k and stdin from /dev/null.
incus_run_bounded() {
  local seconds="$1"
  shift
  local rc=0 pid saved_int saved_term old_opts

  if incus_is_function_mock; then
    incus "$@"
    return
  fi
  if ! command -v timeout >/dev/null 2>&1; then
    incus "$@" </dev/null
    return
  fi

  saved_int="$(trap -p INT 2>/dev/null || true)"
  saved_term="$(trap -p TERM 2>/dev/null || true)"
  trap incus_probe_on_int INT
  trap incus_probe_on_term TERM

  # Background so INT/TERM traps can kill the probe instead of waiting
  # for timeout to reap a stuck grandchild. timeout -k still SIGKILLs
  # after TERM if the trap does not run first.
  old_opts="$-"
  set +e
  timeout -k "${INCUS_PROBE_KILL_AFTER:-5}" "$seconds" incus "$@" </dev/null &
  pid=$!
  _INCUS_PROBE_PIDS+=("$pid")
  wait "$pid"
  rc=$?
  [[ "$old_opts" == *e* ]] && set -e
  incus_probe_forget "$pid"

  if [[ -n "$saved_int" ]]; then eval "$saved_int"; else trap - INT; fi
  if [[ -n "$saved_term" ]]; then eval "$saved_term"; else trap - TERM; fi
  return "$rc"
}

# Agent ping: `incus exec … -- true`. Real incus gets -T only; passing
# -T together with --mode is rejected (cmd/incus/exec.go).
incus_agent_ping() {
  if incus_is_function_mock; then
    incus exec "$1" -- true </dev/null >/dev/null 2>&1
    return
  fi
  incus_run_bounded "${INCUS_PROBE_SECONDS:-15}" \
    exec -T "$1" -- true >/dev/null 2>&1
}

incus_console_show_log() {
  if incus_is_function_mock || ! command -v timeout >/dev/null 2>&1; then
    incus console --show-log "$1" </dev/null 2>/dev/null || true
    return 0
  fi
  incus_run_bounded "${INCUS_PROBE_SECONDS:-15}" console --show-log "$1" 2>/dev/null || true
}

incus_console_shows_initramfs_fsck() {
  grep -qE 'RUN fsck MANUALLY|\(initramfs\)' <<<"$1"
}

incus_agent_wait_report() {
  local vm="$1" reason="$2"
  local state log=""
  state="$(incus list "$vm" --format csv -c s 2>/dev/null | head -n1 || true)"
  printf 'WARNING: %s\n' "$reason" >&2
  printf '    VM state: %s\n' "${state:-unknown}" >&2
  log="$(incus_console_show_log "$vm")"
  if [[ "$state" != RUNNING ]]; then
    incus info "$vm" --show-log 2>/dev/null | tail -n 20 | sed 's/^/    /' >&2 || true
  elif [[ -n "$log" ]]; then
    printf '    last console log:\n' >&2
    printf '%s\n' "$log" | tail -n 20 | sed 's/^/    /' >&2
  else
    printf '    last console log: (empty)\n' >&2
  fi
  if [[ "${INCUS_AGENT_WAIT_SUGGEST_RESCUE:-1}" == 1 ]] \
     && incus_console_shows_initramfs_fsck "$log"; then
    printf '    next: sudo ./rescue-runner-disks.sh --apply --fsck-only --start --vm %s\n' "$vm" >&2
  fi
  printf '    or inspect: incus console %s --show-log\n' "$vm" >&2
}

# Poll the agent until it answers, the VM leaves RUNNING, or the overall
# deadline is hit. Each probe is itself bounded; the deadline is wall-clock
# so a hung guest cannot stretch 90 tries into tens of minutes.
#
# INCUS_AGENT_WAIT_SECONDS (default 180) is the budget before the next
# ping or console check is *started*. A ping already in flight can overrun
# by about INCUS_PROBE_SECONDS + INCUS_PROBE_KILL_AFTER (15+5s), and a
# console check similarly, so the observed wait can be ~40s longer.
wait_for_incus_agent() {
  local vm="$1"
  local wait_s="${INCUS_AGENT_WAIT_SECONDS:-180}"
  local deadline=$((SECONDS + wait_s))
  local state log iter=0 now remaining sleep_for
  while :; do
    if incus_agent_ping "$vm"; then
      return 0
    fi
    state="$(incus list "$vm" --format csv -c s 2>/dev/null | head -n1 || true)"
    if [[ "$state" != RUNNING ]]; then
      incus_agent_wait_report "$vm" \
        "$vm stopped while waiting for its Incus agent (state: ${state:-unknown})."
      return 1
    fi
    iter=$((iter + 1))
    if ((iter % 5 == 0)); then
      log="$(incus_console_show_log "$vm")"
      if grep -q 'RUN fsck MANUALLY' <<<"$log"; then
        incus_agent_wait_report "$vm" \
          "$vm is RUNNING but stuck in initramfs fsck (agent never came up)."
        return 1
      fi
    fi
    now=$SECONDS
    ((now < deadline)) || break
    remaining=$((deadline - now))
    sleep_for=2
    ((remaining < sleep_for)) && sleep_for=$remaining
    ((sleep_for > 0)) || break
    sleep "$sleep_for"
  done
  log="$(incus_console_show_log "$vm")"
  if incus_console_shows_initramfs_fsck "$log"; then
    incus_agent_wait_report "$vm" \
      "$vm is RUNNING but stuck in initramfs fsck after ${wait_s} seconds (agent never came up)."
  else
    incus_agent_wait_report "$vm" \
      "$vm agent did not become available within ${wait_s} seconds."
  fi
  return 1
}
