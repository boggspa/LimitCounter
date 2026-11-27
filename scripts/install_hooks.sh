#!/usr/bin/env bash
# Installs the tracked hooks from hooks/ into .git/hooks/. Idempotent.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
HOOKS_SRC="$ROOT/hooks"
HOOKS_DST="$ROOT/.git/hooks"

for hook in "$HOOKS_SRC"/*; do
  name="$(basename "$hook")"
  cp "$hook" "$HOOKS_DST/$name"
  chmod +x "$HOOKS_DST/$name"
  echo "installed $name"
done

echo "Hooks live in .git/hooks (untracked); the source of truth is hooks/ in the repo."
