#!/usr/bin/env bash
set -euo pipefail

root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
runner="$root/run-bounded.sh"
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT

fail() {
  printf 'FAIL: %s\n' "$1" >&2
  exit 1
}

printf 'hello' | "$runner" 16 16 2 bash -c \
  'read -r value; printf "%s world" "$value"' >"$work/stdout" 2>"$work/stderr"
[[ $(<"$work/stdout") == 'hello world' ]] || fail 'stdin/stdout forwarding'
[[ ! -s "$work/stderr" ]] || fail 'unexpected stderr on success'

"$runner" 16 16 2 bash -c 'printf 1234567890123456' >"$work/stdout" 2>"$work/stderr"
[[ $(<"$work/stdout") == '1234567890123456' ]] || fail 'exact limit rejected'

"$runner" 32 16 2 printf '%s' '${value} $$' >"$work/stdout" 2>"$work/stderr"
[[ $(<"$work/stdout") == '${value} $$' ]] || fail 'command arguments were expanded'

if "$runner" 16 16 2 bash -c 'printf "%020d" 1' >"$work/stdout" 2>"$work/stderr"; then
  fail 'stdout overflow succeeded'
else
  status=$?
fi
[[ $status -eq 125 ]] || fail 'stdout overflow status'
[[ ! -s "$work/stdout" ]] || fail 'stdout overflow reached the consumer'
[[ $(<"$work/stderr") == 'Process stdout exceeded its output limit.' ]] \
  || fail 'stdout overflow error'

if "$runner" 16 16 2 bash -c 'printf "%020d" 1 >&2' >"$work/stdout" 2>"$work/stderr"; then
  fail 'stderr overflow succeeded'
else
  status=$?
fi
[[ $status -eq 125 ]] || fail 'stderr overflow status'
[[ $(<"$work/stderr") == 'Process stderr exceeded its output limit.' ]] \
  || fail 'stderr overflow error'

SECONDS=0
if "$runner" 16 16 10 bash -c \
  'trap "" TERM PIPE; printf "%020d" 1; while :; do sleep 1; done' \
  >"$work/stdout" 2>"$work/stderr"; then
  fail 'TERM-resistant overflow succeeded'
else
  status=$?
fi
[[ $status -eq 125 ]] || fail 'TERM-resistant overflow status'
(( SECONDS < 6 )) || fail 'overflow did not trigger TERM-to-KILL cleanup'

SECONDS=0
if "$runner" 16 16 1 bash -c \
  "setsid sh -c 'printf %s \$\$ >\"$work/escaped.pid\"; trap \"\" TERM; sleep 30' & while [[ ! -e \"$work/escaped.pid\" ]]; do sleep 0.01; done" \
  >"$work/stdout" 2>"$work/stderr"; then
  fail 'open descendant stream succeeded'
else
  status=$?
fi
[[ $status -ne 0 ]] || fail 'open descendant stream status'
(( SECONDS < 6 )) || fail 'descendant retained streams beyond cleanup deadline'
escaped_pid=$(<"$work/escaped.pid")
if kill -0 "$escaped_pid" 2>/dev/null; then
  fail 'session-escaping descendant survived cleanup'
fi

if "$runner" 16 16 1 bash -c 'trap "" TERM; sleep 30' \
  >"$work/stdout" 2>"$work/stderr"; then
  fail 'deadline succeeded'
else
  status=$?
fi
[[ $status -eq 137 ]] || fail 'deadline status'
[[ $(<"$work/stderr") == 'Process exceeded its 1 second deadline.' ]] \
  || fail 'deadline error'

printf 'security limit tests passed\n'
