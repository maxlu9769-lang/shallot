#!/usr/bin/env bash
# Slices every file twice: both results must be the same, and nothing may crash.
#
#   tests/check-slicing.sh                 the fixtures
#   tests/check-slicing.sh FILE...         other models or projects
#   KIND=asan tests/check-slicing.sh ...   with address checks, slower; a memory error counts as a crash
#
# Needs tests/build-session.sh (or tests/build-session.sh asan) once before.
source "$(dirname "$0")/../scripts/env.sh"
export TEST="$SHALLOT_BUILD/session-test${KIND:+-$KIND}" RESOURCES="$(realpath "$SHALLOT_BUILD/resources")" WORK="$(mktemp -d)"
export ASAN_OPTIONS=detect_leaks=0
trap 'rm -rf "$WORK"' EXIT
[ $# -gt 0 ] || set -- "$ROOT"/tests/fixtures/{cube20,overhang,shallot}.stl

check() {
  local file="$1" dir op=add sums=() rc
  dir="$(mktemp -d -p "$WORK")"
  case "$file" in *.3mf) op=open ;; esac
  for run in 1 2; do
    timeout 300 "$TEST" "$RESOURCES" "$dir/data" "$op:$file" "slice:0:$dir/$run.gcode" >"$dir/log" 2>&1; rc=$?
    if [ $rc -ne 0 ]; then
      echo "FAILED  $(basename "$file"): $(grep -m1 -oE 'AddressSanitizer: .{0,40}|slice rc=.*' "$dir/log" | cut -c1-160)"; return 1
    fi
    sums+=("$(grep -v '^; ' "$dir/$run.gcode" | md5sum)")
  done
  [ "${sums[0]}" = "${sums[1]}" ] && echo "ok      $(basename "$file")" || { echo "DIFFERS $(basename "$file")"; return 1; }
}
export -f check
printf '%s\0' "$@" | xargs -0 -P "${JOBS_TEST:-4}" -I{} bash -c 'check "$1"' _ {}
