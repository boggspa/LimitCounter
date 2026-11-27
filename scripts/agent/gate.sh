#!/usr/bin/env bash
# gate.sh — cooperative gate for CPU/RAM-heavy jobs (test compiles, xcodebuild,
# notarisation). Only the named resource is serialized, up to a slot count from
# scripts/agent/gates.conf (or LIMIT_COUNTER_GATE_MAX_<RESOURCE>); every other
# kind of work keeps running concurrently, so agents are never throttled as a
# whole — only the resource-colliding events queue.
#
# Pure bash: slots are atomic mkdir locks under .git/agent-gates/ (inside .git,
# so never tracked). A slot owned by a dead PID is stale and is reclaimed.
#
# Usage (run a command under the gate):
#   gate.sh [--resource NAME] [--max N] [--timeout SECONDS] -- cmd [args...]
#
# Usage (source it and manage the slot yourself):
#   source scripts/agent/gate.sh
#   gate_acquire test        # blocks until a slot is free
#   ... heavy work ...
#   gate_release

set -euo pipefail

GATE_ROOT="$(git -C "$(dirname "${BASH_SOURCE[0]}")" rev-parse --show-toplevel 2>/dev/null \
  || { cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd; })"
GATE_STATE_DIR="${LIMIT_COUNTER_GATE_DIR:-$GATE_ROOT/.git/agent-gates}"
GATE_TIMEOUT_SECONDS="${LIMIT_COUNTER_GATE_TIMEOUT_S:-3600}"
# A slot whose owner PID is dead is stale immediately; one whose owner file is
# missing is stale after this long. A live PID is never stolen from.
GATE_ORPHAN_SECONDS="${LIMIT_COUNTER_GATE_ORPHAN_S:-21600}"

GATE_RESOURCE=""
GATE_SLOT=-1
GATE_ACQUIRED_AT=0

gate_default_max() {
  local res="$1" conf="$GATE_ROOT/scripts/agent/gates.conf" key value envname
  envname="LIMIT_COUNTER_GATE_MAX_$(printf '%s' "$res" | tr '[:lower:]' '[:upper:]' | sed 's/[^A-Z0-9]/_/g')"
  if [ -n "${!envname:-}" ]; then printf '%s' "${!envname}"; return; fi
  if [ -f "$conf" ]; then
    while IFS='=' read -r key value; do
      case "$key" in ''|\#*) continue ;; esac
      key="$(printf '%s' "$key" | sed 's/[[:space:]]*$//')"
      if [ "$key" = "$res" ]; then printf '%s' "$value"; return; fi
    done < "$conf"
    while IFS='=' read -r key value; do
      case "$key" in ''|\#*) continue ;; esac
      key="$(printf '%s' "$key" | sed 's/[[:space:]]*$//')"
      if [ "$key" = "default" ]; then printf '%s' "$value"; return; fi
    done < "$conf"
  fi
  echo 1
}

_gate_pid_alive() { kill -0 "$1" 2>/dev/null; }

# Reclaim slot dirs whose owner is provably gone.
_gate_reclaim_stale() {
  local dir="$1" slot owner pid dir_epoch now
  now="$(date +%s)"
  for slot in "$dir"/slot.*; do
    [ -d "$slot" ] || continue
    owner="$slot/owner"
    if [ -f "$owner" ]; then
      pid="$(awk '{print $1}' "$owner")"
      if [ -n "$pid" ] && ! _gate_pid_alive "$pid"; then
        rm -rf "$slot"
        echo "gate: reclaimed stale slot ${slot##*/} (pid $pid is gone)" >&2
      fi
    else
      dir_epoch="$(stat -f %m "$slot" 2>/dev/null || echo 0)"
      if [ $((now - dir_epoch)) -gt "$GATE_ORPHAN_SECONDS" ]; then
        rm -rf "$slot"
        echo "gate: reclaimed orphaned slot ${slot##*/} (no owner, older than ${GATE_ORPHAN_SECONDS}s)" >&2
      fi
    fi
  done
  return 0
}

gate_acquire() {
  local res="${1:?resource name}" max="${2:-}" i started waited
  [ -n "$max" ] || max="$(gate_default_max "$res")"
  case "$max" in ''|*[!0-9]*) echo "gate: max must be a positive integer" >&2; return 2;; esac
  local dir="$GATE_STATE_DIR/$res"
  mkdir -p "$dir"
  started="$(date +%s)"
  GATE_RESOURCE="$res"
  while true; do
    _gate_reclaim_stale "$dir"
    for ((i = 0; i < max; i++)); do
      if mkdir "$dir/slot.$i" 2>/dev/null; then
        printf '%s %s\n' "$$" "$(date +%s)" > "$dir/slot.$i/owner"
        GATE_SLOT="$i"
        GATE_ACQUIRED_AT="$(date +%s)"
        waited=$((GATE_ACQUIRED_AT - started))
        if [ "$waited" -ge 1 ]; then
          echo "gate[$res]: waited ${waited}s for a free slot (max $max)" >&2
        fi
        return 0
      fi
    done
    if [ $(( $(date +%s) - started )) -ge "$GATE_TIMEOUT_SECONDS" ]; then
      echo "gate[$res]: timed out after ${GATE_TIMEOUT_SECONDS}s waiting for a slot" >&2
      return 1
    fi
    sleep "0.$((RANDOM % 3 + 2))"
  done
}

gate_release() {
  if [ -n "$GATE_RESOURCE" ] && [ "$GATE_SLOT" -ge 0 ]; then
    rm -rf "$GATE_STATE_DIR/$GATE_RESOURCE/slot.$GATE_SLOT"
  fi
  GATE_SLOT=-1
  return 0
}

gate_main() {
  local res="default" max="" timeout=""
  while [ $# -gt 0 ]; do
    case "$1" in
      --resource|-r) res="$2"; shift 2;;
      --max|-m)      max="$2"; shift 2;;
      --timeout|-t)  timeout="$2"; shift 2;;
      --)            shift; break;;
      *) echo "gate: unknown option $1" >&2; return 2;;
    esac
  done
  [ $# -ge 1 ] || { echo "usage: gate.sh [--resource NAME] [--max N] [--timeout S] -- cmd [args...]" >&2; return 2; }
  [ -n "$timeout" ] && GATE_TIMEOUT_SECONDS="$timeout"
  gate_acquire "$res" "$max"
  trap gate_release EXIT INT TERM
  "$@"
  local rc=$?
  gate_release
  trap - EXIT INT TERM
  return "$rc"
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  gate_main "$@"
fi
