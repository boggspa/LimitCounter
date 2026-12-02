#!/usr/bin/env bash
# run_tests.sh — one entry point for all swiftc one-off test suites.
#
#   run_tests.sh --list              list registered suites
#   run_tests.sh <suite...>          run suites (legacy names like
#                                    run_claude_usage_tests.sh also work)
#   run_tests.sh all                 run every suite
#   run_tests.sh --no-gate <suite>   skip the resource gate
#   run_tests.sh --gate NAME <suite> use a different gate resource (default: test)
#
# Suites are declared in scripts/test_suites.sh. Each suite compiles and runs
# under the "test" resource gate (scripts/agent/gate.sh), so parallel agents
# running tests queue on compile slots instead of colliding on CPU/RAM.
# Binaries land in .build/test-bin/ (gitignored).
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"
shopt -s nullglob # registry globs like Dir/*/*.swift must vanish when unmatched
TEST_BIN_DIR="$ROOT_DIR/.build/test-bin"
TEST_SRC_DIR="$ROOT_DIR/.build/test-src"

# shellcheck source=test_suites.sh
source "$ROOT_DIR/scripts/test_suites.sh"
# shellcheck source=agent/gate.sh
source "$ROOT_DIR/scripts/agent/gate.sh"

usage() {
  sed -n '2,13p' "${BASH_SOURCE[0]}"
}

list_suites() {
  declare -F | awk '{print $3}' | grep '^suite__' | sed 's/^suite__//' | sort
}

normalize_name() {
  local n="$1"
  n="${n%.sh}"
  case "$n" in run_*) n="${n#run_}";; esac
  case "$n" in *_tests) n="${n%_tests}";; esac
  printf '%s' "$n"
}

use_gate=1
gate_res="test"
suites=()
while [ $# -gt 0 ]; do
  case "$1" in
    --list|-l) list_suites; exit 0;;
    --no-gate) use_gate=0; shift;;
    --gate) gate_res="$2"; shift 2;;
    -h|--help) usage; exit 0;;
    all) while IFS= read -r s; do suites+=("$s"); done < <(list_suites); shift;;
    *) suites+=("$(normalize_name "$1")"); shift;;
  esac
done

if [ "${#suites[@]}" -eq 0 ]; then
  usage
  echo "no suite given; use 'all' to run every suite" >&2
  exit 2
fi

# shellcheck disable=SC2034
run_one() {
  local name="$1" fn out start rc dur
  fn="suite__$name"
  if ! declare -f "$fn" >/dev/null 2>&1; then
    echo "run_tests: unknown suite '$name' (see --list)" >&2
    return 1
  fi
  SOURCES=() FLAGS=() FRAMEWORKS=() LIBS=() RUN_ARGS_FROM_ROOT=0 PRE=""
  "$fn"
  [ -n "$PRE" ] && "$PRE"

  out="$TEST_BIN_DIR/$name"
  mkdir -p "$TEST_BIN_DIR" "$TEST_SRC_DIR"
  local run_args=()
  if [ "$RUN_ARGS_FROM_ROOT" -eq 1 ]; then run_args+=("$ROOT_DIR"); fi

  # These are single-use test programs. Compile the split sources in one frontend pass.
  local args=(xcrun --sdk macosx swiftc -whole-module-optimization)
  args+=(${FLAGS[@]+"${FLAGS[@]}"})
  args+=("${SOURCES[@]}")
  local f
  for f in ${FRAMEWORKS[@]+"${FRAMEWORKS[@]}"}; do args+=(-framework "$f"); done
  args+=(${LIBS[@]+"${LIBS[@]}"})
  args+=(-o "$out")

  start="$(date +%s)"
  if [ "$use_gate" -eq 1 ]; then gate_acquire "$gate_res"; fi
  set +e
  "${args[@]}"
  rc=$?
  if [ "$rc" -eq 0 ]; then
    "$out" ${run_args[@]+"${run_args[@]}"}
    rc=$?
  fi
  set -e
  if [ "$use_gate" -eq 1 ]; then gate_release; fi
  dur=$(( $(date +%s) - start ))
  if [ "$rc" -eq 0 ]; then
    echo "[PASS] $name (${dur}s)"
  else
    echo "[FAIL] $name (${dur}s, rc=$rc)"
  fi
  return "$rc"
}

failed=()
for s in "${suites[@]}"; do
  if ! run_one "$s"; then
    failed+=("$s")
  fi
done

echo
if [ "${#failed[@]}" -eq 0 ]; then
  echo "run_tests: all ${#suites[@]} suite(s) passed"
else
  echo "run_tests: ${#failed[@]} of ${#suites[@]} suite(s) FAILED: ${failed[*]}" >&2
  exit 1
fi
