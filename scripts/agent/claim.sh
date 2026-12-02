#!/usr/bin/env bash
# claim.sh — manual WIP work claims for parallel agents.
#
# Implements the manual-claim half of docs/agent-doctrine/WORK_CLAIM_LIFECYCLE.md:
# bounded 20-minute leases, explicit path scoping, a verified host PID, and
# release after the scoped commit. The lifecycle contract in
# docs/agent-doctrine/ stays authoritative; this tool never grants permission
# and never creates, adopts or removes the reserved runtime/contribution
# projections (.WORK-IN-PROGRESS-taskwraith-runtime-*,
# .WORK-IN-PROGRESS-taskwraith-contribution-*).
#
# Usage:
#   claim.sh claim <slug> <task> <path...>   create a 20-minute claim
#   claim.sh renew <slug>                    extend the lease by 20 minutes
#   claim.sh release <slug>                  remove your claim (after commit)
#   claim.sh list                            all root markers with status
#   claim.sh mine                            your markers
#   claim.sh check <path...>                 exit 1 if a live foreign claim
#                                            overlaps any path (used by hooks)
#
# The agent identity is $LIMIT_COUNTER_AGENT_ID, defaulting to user@host.
# The recorded PID is the long-lived host process: $LIMIT_COUNTER_HOST_PID if
# set, else the parent process (the agent session that invoked this script).
# Markers are JSON at the repo root: .WORK-IN-PROGRESS-<agent>-<slug>.json

set -euo pipefail

CLAIM_ROOT="$(git -C "$(dirname "${BASH_SOURCE[0]}")" rev-parse --show-toplevel 2>/dev/null \
  || { cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd; })"
CLAIM_LEASE_MINUTES=20

agent_id() {
  local id="${LIMIT_COUNTER_AGENT_ID:-$(id -un)@$(hostname -s)}"
  printf '%s' "$id" | tr '[:upper:]' '[:lower:]' | sed 's/[^a-z0-9._-]/_/g'
}

now_iso() { date -u +%Y-%m-%dT%H:%M:%SZ; }
plus_minutes_iso() { date -u -v+"$1"M +%Y-%m-%dT%H:%M:%SZ; }

# Accepts 2026-11-08T02:23:04Z and 2026-11-08T02:23:04+00:00 (fractional
# seconds tolerated). Empty output when unparseable.
iso_to_epoch() {
  local ts
  ts="$(printf '%s' "$1" | sed -e 's/\.[0-9]*//' -e 's/+00:00$/Z/' -e 's/\([+-][0-9][0-9]:\?[0-9][0-9]\)$//')"
  date -u -j -f '%Y-%m-%dT%H:%M:%SZ' "$ts" +%s 2>/dev/null || true
}

pid_alive() { kill -0 "$1" 2>/dev/null; }

marker_files() {
  local f
  for f in "$CLAIM_ROOT"/.WORK-IN-PROGRESS-*.json; do
    [ -e "$f" ] && printf '%s\n' "$f"
  done
  return 0
}

marker_is_reserved() {
  case "$(basename "$1")" in
    .WORK-IN-PROGRESS-taskwraith-runtime-*|.WORK-IN-PROGRESS-taskwraith-contribution-*) return 0;;
  esac
  jq -e '.derived == true or .agent == "taskwraith-runtime" or .agent == "taskwraith-contribution"' "$1" >/dev/null 2>&1
}

# Only well-formed manual claims can be changed by this tool.
manual_claim_owned() {
  local marker="$1"
  [ -f "$marker" ] && [ ! -L "$marker" ] && ! marker_is_reserved "$marker" &&
    jq -e --arg agent "$(agent_id)" '
      .kind == "manual-claim" and .derived == false and .agent == $agent
      and (.pid | type == "number" and . > 0)
      and (.paths | type == "array" and length > 0 and all(.[]; type == "string" and length > 0))
    ' "$marker" >/dev/null 2>&1
}

marker_field() { jq -r "$2" "$1" 2>/dev/null || true; }

# A claim blocks others only while its lease is unexpired and its recorded host
# PID lives. An expired lease has ended its promise; a dead PID means the
# claiming session is gone, so the lease alone no longer blocks.
marker_is_live() {
  local m="$1" expires epoch pid
  expires="$(marker_field "$m" '.expires')"
  epoch="$(iso_to_epoch "$expires")"
  [ -n "$epoch" ] || return 0   # unparseable expiry: treat as live (protected)
  [ "$epoch" -ge "$(date -u +%s)" ] || return 1
  pid="$(marker_field "$m" '.pid // empty')"
  [ -n "$pid" ] || return 0     # no recorded PID: the lease alone decides
  pid_alive "$pid" || return 1
  return 0
}

paths_overlap() {
  # exact match, or one path is a directory of the other (trailing slashes ok)
  local a="${1%/}" b="${2%/}"
  [ -z "$a" ] && a="/"
  [ -z "$b" ] && b="/"
  [ "$a" = "$b" ] && return 0
  case "$a" in "$b"/*) return 0;; esac
  case "$b" in "$a"/*) return 0;; esac
  return 1
}

# claim_check_paths <path...> — exit status 1 when a live claim owned by a
# different agent overlaps any given path.
claim_check_paths() {
  local m agent mine path other_paths op overlap
  mine="$(agent_id)"
  while IFS= read -r m; do
    marker_is_reserved "$m" && continue
    agent="$(marker_field "$m" '.agent // empty')"
    [ "$agent" = "$mine" ] && continue
    marker_is_live "$m" || continue
    while IFS= read -r op; do
      [ -z "$op" ] && continue
      for path in "$@"; do
        if paths_overlap "$op" "$path"; then
          echo "pre-commit: '$path' is inside a live claim by '$agent' ($(basename "$m")):" >&2
          jq -r '.task, (.paths | join("\n"))' "$m" | sed 's/^/    /' >&2
          overlap=1
        fi
      done
    done < <(jq -r '.paths[]?' "$m" 2>/dev/null)
  done < <(marker_files)
  [ "${overlap:-0}" -eq 0 ]
}

cmd_claim() {
  local slug="$1" task="$2"; shift 2
  [ $# -ge 1 ] || { echo "claim: need at least one path" >&2; return 2; }
  case "$slug" in
    ''|*[!a-z0-9-]*) echo "claim: slug must be [a-z0-9-]+" >&2; return 2;;
  esac
  if ! claim_check_paths "$@"; then
    echo "claim: refusing to claim paths owned by a live peer claim; coordinate first." >&2
    return 2
  fi
  local me started expires marker
  me="$(agent_id)"
  started="$(now_iso)"
  expires="$(plus_minutes_iso "$CLAIM_LEASE_MINUTES")"
  marker="$CLAIM_ROOT/.WORK-IN-PROGRESS-$me-$slug.json"
  if [ -e "$marker" ]; then echo "claim: $marker already exists; renew or release it first" >&2; return 2; fi
  local host_pid="${LIMIT_COUNTER_HOST_PID:-$PPID}"
  case "$host_pid" in ''|*[!0-9]*|0) echo "claim: invalid host PID" >&2; return 2;; esac
  pid_alive "$host_pid" || { echo "claim: host PID is not alive" >&2; return 2; }
  local paths_json
  paths_json="$(printf '%s\n' "$@" | jq -R . | jq -s .)"
  jq -n \
    --arg agent "$me" --arg task "$task" \
    --arg started "$started" --arg expires "$expires" --arg heartbeat "$started" \
    --arg host "$(hostname -s)" --argjson pid "$host_pid" --argjson paths "$paths_json" \
    '{agent: $agent, task: $task, started: $started, expires: $expires,
      heartbeat: $heartbeat, pid: $pid, host: $host, paths: $paths,
      kind: "manual-claim", derived: false, auto_release: true}' > "$marker"
  echo "claimed '$slug' for $CLAIM_LEASE_MINUTES min: $marker"
  jq -r '.paths[]' "$marker" | sed 's/^/  /'
}

cmd_renew() {
  local slug="$1" me marker expires
  me="$(agent_id)"
  marker="$CLAIM_ROOT/.WORK-IN-PROGRESS-$me-$slug.json"
  [ -f "$marker" ] || { echo "renew: no such claim: $marker" >&2; return 2; }
  [ "$(marker_field "$marker" '.agent')" = "$me" ] || { echo "renew: not your claim" >&2; return 2; }
  expires="$(plus_minutes_iso "$CLAIM_LEASE_MINUTES")"
  jq --arg expires "$expires" --arg heartbeat "$(now_iso)" \
    '.started = $heartbeat | .expires = $expires | .heartbeat = $heartbeat' "$marker" > "$marker.tmp" && mv "$marker.tmp" "$marker"
  echo "renewed '$slug' until $expires"
}

cmd_release() {
  local slug="$1" me marker
  me="$(agent_id)"
  marker="$CLAIM_ROOT/.WORK-IN-PROGRESS-$me-$slug.json"
  [ -f "$marker" ] || { echo "release: no such claim: $marker" >&2; return 2; }
  [ "$(marker_field "$marker" '.agent')" = "$me" ] || { echo "release: not your claim" >&2; return 2; }
  rm "$marker"
  echo "released '$slug'"
}

cmd_list() {
  local m agent expires pid state
  while IFS= read -r m; do
    agent="$(marker_field "$m" '.agent // "?"')"
    expires="$(marker_field "$m" '.expires // "?"')"
    pid="$(marker_field "$m" '.pid // empty')"
    if marker_is_reserved "$m"; then
      state="reserved-projection (protected)"
    elif marker_is_live "$m"; then
      state="LIVE"
    else
      state="expired"
    fi
    printf '%-52s %-28s %-24s pid=%-7s %s\n' \
      "$(basename "$m")" "$agent" "$expires" "${pid:-?}" "$state"
    jq -r '.task // empty' "$m" 2>/dev/null | sed 's/^/    task: /'
  done < <(marker_files)
  return 0
}

cmd_mine() {
  local me m
  me="$(agent_id)"
  while IFS= read -r m; do
    [ "$(marker_field "$m" '.agent // empty')" = "$me" ] && printf '%s\n' "$m"
  done < <(marker_files)
  return 0
}

cmd_check() {
  claim_check_paths "$@" && echo "check: no live foreign claim overlaps the given paths"
}

main() {
  local cmd="${1:-}"; [ $# -gt 0 ] && shift
  case "$cmd" in
    claim)   [ $# -ge 3 ] || { echo "usage: claim.sh claim <slug> <task> <path...>" >&2; return 2; }; cmd_claim "$@";;
    renew)   [ $# -ge 1 ] || { echo "usage: claim.sh renew <slug>" >&2; return 2; }; cmd_renew "$@";;
    release) [ $# -ge 1 ] || { echo "usage: claim.sh release <slug>" >&2; return 2; }; cmd_release "$@";;
    list)    cmd_list;;
    mine)    cmd_mine;;
    check)   cmd_check "$@";;
    *) echo "usage: claim.sh {claim|renew|release|list|mine|check} ..." >&2; return 2;;
  esac
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  main "$@"
fi
