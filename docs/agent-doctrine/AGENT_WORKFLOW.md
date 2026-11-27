# Agent workflow — Limit Counter (local router)

This is the product-specific router for this repository. The shared contract is
[docs/agent-doctrine/WORK_CLAIM_LIFECYCLE.md](WORK_CLAIM_LIFECYCLE.md); read it
before creating, renewing, interpreting or removing any marker. Where this file
and the contract disagree, the contract wins. Nothing here grants permission or
extends the user's scope.

## 1. Claim before you edit

```bash
export LIMIT_COUNTER_AGENT_ID="<your-agent-id>"   # stable per session, e.g. vibe:dashboard-work
scripts/agent/claim.sh claim <slug> "<one-line task>" <path...>   # 20-minute lease
scripts/agent/claim.sh renew <slug>                               # when still working
scripts/agent/claim.sh list                                       # see all claims + liveness
scripts/agent/claim.sh release <slug>                             # after your scoped commit
```

- Markers are JSON at the repo root: `.WORK-IN-PROGRESS-<agent>-<slug>.json`,
  with `agent`, `task`, `started`, `expires` (never more than 20 minutes out),
  `heartbeat`, a live host `pid`, and the exact `paths` you intend to edit.
- Claim only clean paths. Check `git status --porcelain` first; dirty paths
  belong to their current contributors. Marker absence is absence of evidence,
  never evidence of quiescence — but a live claim with a dead PID or an
  expired lease does not block you; coordinate on the paths instead.
- Reserved prefixes `.WORK-IN-PROGRESS-taskwraith-runtime-` and
  `.WORK-IN-PROGRESS-taskwraith-contribution-` belong to the host. Never
  create, adopt, edit or delete them; incomplete or malformed projections
  stay protected.

## 2. Commit through a private index when peers may be active

```bash
export GIT_INDEX_FILE="$PWD/.git/private-index-$$"
git read-tree HEAD
git add -- <explicit paths only>
git commit -m "..."
unset GIT_INDEX_FILE
```

Never bulk-stage, stash the shared checkout, or revert another contributor's
work. Re-sync only your own paths in the shared index afterwards. The
`post-commit` hook releases your claim automatically once its paths are
committed; release it manually if you did not commit.

## 3. Keep heavy jobs behind the resource gate

CPU/RAM-heavy events (test compiles, `xcodebuild`, notarisation) go through
the gate so parallel agents queue instead of colliding — the gate limits only
the named resource, never how many agents or tasks run:

```bash
scripts/agent/gate.sh --resource build -- xcodebuild -project LLMUsageCounter.xcodeproj -scheme LLMUsageCounter build
scripts/agent/gate.sh --resource test  -- scripts/run_tests.sh all
```

Slot counts come from `scripts/agent/gates.conf` (`test=2`, `build=1`,
`notary=1`); override per run with `LIMIT_COUNTER_GATE_MAX_BUILD=2` etc.
`scripts/run_tests.sh` already holds the `test` gate for every suite
(`--no-gate` opts out). Gate state lives in `.git/agent-gates/` (untracked);
a slot whose owner PID is dead is reclaimed automatically.

## 4. Hooks

`scripts/install_hooks.sh` copies the tracked `hooks/` into `.git/hooks/`.

- `pre-commit` — `bash -n` on staged shell scripts, and refuses to commit
  paths inside a **live** foreign manual claim. Deliberately cheap: hooks
  never build or test, so they never add CPU load themselves.
- `post-commit` — releases your own auto-release claims whose paths are now
  fully committed.

## 5. Tests

One registry, one runner: suites are declared in `scripts/test_suites.sh`;
run them with `scripts/run_tests.sh <suite|all> [--list]`. The old
`scripts/run_*_tests.sh` names are thin shims that delegate to it — keep them
working, add new suites to the registry, never a new one-off script.

## 6. Never

- Publish, tag, notarise or install — the artifact-first release plan governs
  that, and source changes + green tests do not authorise it.
- Remove or restrict user-facing capabilities without the user's explicit
  approval of that exact change.
- Put private paths, credentials, recovery records or machine-specific
  configuration into tracked docs or distributable artifacts.
- Delete or force-remove runtime projections in a marker sweep; use the
  host's durable lock recovery.
