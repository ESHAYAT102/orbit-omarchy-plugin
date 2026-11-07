#!/usr/bin/env bash
set -uo pipefail

stdout_limit=${1-}
stderr_limit=${2-}
deadline=${3-}
shift 3 2>/dev/null || true

if [[ ! "$stdout_limit" =~ ^[1-9][0-9]*$ || ! "$stderr_limit" =~ ^[1-9][0-9]*$ \
    || ! "$deadline" =~ ^[1-9][0-9]*$ || $# -eq 0 ]]; then
  printf 'Usage: run-bounded.sh <stdout-bytes> <stderr-bytes> <seconds> <command> [args...]\n' >&2
  exit 2
fi

runtime=${XDG_RUNTIME_DIR:-/tmp}
capture_dir=$(mktemp -d "$runtime/orbit-process.XXXXXX") || exit 1
stdout_pipe="$capture_dir/stdout.pipe"
stderr_pipe="$capture_dir/stderr.pipe"
stdout_file="$capture_dir/stdout"
stderr_file="$capture_dir/stderr"
runner_file="$capture_dir/runner.pid"
overflow_file="$capture_dir/overflow"
lingering_file="$capture_dir/lingering"
scope_unit="orbit-process-$BASHPID.scope"
runner_pid=
stdout_pid=
stderr_pid=

terminate_group() {
  local pid=${1-}
  [[ "$pid" =~ ^[0-9]+$ ]] || return
  kill -TERM -- "-$pid" 2>/dev/null || return
  for ((attempt = 0; attempt < 20; attempt++)); do
    kill -0 -- "-$pid" 2>/dev/null || return
    sleep 0.1
  done
  kill -KILL -- "-$pid" 2>/dev/null || true
}

scope_active() {
  systemctl --user is-active --quiet "$scope_unit" >/dev/null 2>&1
}

terminate_scope() {
  scope_active || return
  systemctl --user kill --kill-whom=all --signal=TERM "$scope_unit" >/dev/null 2>&1 || true
  for ((attempt = 0; attempt < 20; attempt++)); do
    scope_active || return
    sleep 0.1
  done
  systemctl --user kill --kill-whom=all --signal=KILL "$scope_unit" >/dev/null 2>&1 || true
  for ((attempt = 0; attempt < 20; attempt++)); do
    scope_active || return
    sleep 0.1
  done
}

terminate_runner() {
  local pid=${runner_pid-}
  [[ -n "$pid" ]] || pid=$(<"$runner_file" 2>/dev/null || true)
  terminate_scope
  terminate_group "$pid"
}

cleanup() {
  terminate_runner
  [[ -z "$stdout_pid" ]] || kill "$stdout_pid" 2>/dev/null || true
  [[ -z "$stderr_pid" ]] || kill "$stderr_pid" 2>/dev/null || true
  rm -rf -- "$capture_dir"
}

on_signal() {
  trap - INT TERM HUP
  terminate_runner
  exit 130
}

on_overflow() {
  terminate_runner
}

capture_stream() {
  local pipe=$1 file=$2 limit=$3 stream=$4
  head -c "$((limit + 1))" <"$pipe" >"$file"
  if (( $(stat -c %s "$file") > limit )); then
    printf '%s' "$stream" >"$overflow_file"
    : >"$file.done"
    kill -USR1 "$$" 2>/dev/null || true
    return
  fi
  : >"$file.done"
}

trap cleanup EXIT
trap on_signal INT TERM HUP
trap on_overflow USR1
mkfifo -- "$stdout_pipe" "$stderr_pipe"
exec 4>&2 2>/dev/null

capture_stream "$stdout_pipe" "$stdout_file" "$stdout_limit" stdout &
stdout_pid=$!
capture_stream "$stderr_pipe" "$stderr_file" "$stderr_limit" stderr &
stderr_pid=$!

# An explicit stdin duplicate prevents bash from replacing a background job's stdin with /dev/null.
exec 3<&0
timeout --signal=TERM --kill-after=2 "$deadline" \
  systemd-run --user --scope --quiet --expand-environment=no --unit="$scope_unit" -- "$@" \
  <&3 >"$stdout_pipe" 2>"$stderr_pipe" &
runner_pid=$!
printf '%s\n' "$runner_pid" >"$runner_file"
wait "$runner_pid" 2>/dev/null
status=$?
if (( status == 0 )); then
  for ((attempt = 0; attempt < 20; attempt++)); do
    scope_active || break
    sleep 0.05
  done
  scope_active && : >"$lingering_file"
fi
terminate_scope
terminate_group "$runner_pid"
runner_pid=
: >"$runner_file"
for ((attempt = 0; attempt < 20; attempt++)); do
  if [[ -e "$stdout_file.done" && -e "$stderr_file.done" ]]; then
    break
  fi
  sleep 0.1
done
streams_open=false
if [[ ! -e "$stdout_file.done" || ! -e "$stderr_file.done" ]]; then
  streams_open=true
  kill "$stdout_pid" "$stderr_pid" 2>/dev/null || true
fi
wait "$stdout_pid" 2>/dev/null || true
wait "$stderr_pid" 2>/dev/null || true
stdout_pid=
stderr_pid=

if [[ -s "$overflow_file" ]]; then
  printf 'Process %s exceeded its output limit.\n' "$(<"$overflow_file")" >&4
  exit 125
fi

if [[ -e "$lingering_file" || "$streams_open" == true ]]; then
  printf 'Process did not close its output streams.\n' >&4
  exit 124
fi

/usr/bin/cat -- "$stdout_file"
/usr/bin/cat -- "$stderr_file" >&4
if (( status == 124 || status == 137 )); then
  printf 'Process exceeded its %s second deadline.\n' "$deadline" >&4
fi
exit "$status"
