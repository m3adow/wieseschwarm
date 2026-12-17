#!/usr/bin/env bash
# Usage: run-hooks.sh <out-dir>   (run in the repository; the base is the tag agent-base)
# Pass 1 applies auto-fixes, pass 2 reports what is left. Writes precommit.txt and precommit.rc.
set -euo pipefail

out=${1:?usage: run-hooks.sh <out-dir>}
list=$(mktemp)
trap 'rm -f "$list"' EXIT

pass() {
  git add -A
  git diff --cached --name-only --diff-filter=d -z agent-base > "$list"
  mapfile -d '' files < "$list"
  rc=0
  : > "$out/precommit.txt"
  ((${#files[@]})) || return 0
  local stage r
  for stage in pre-commit pre-push; do
    r=0
    pre-commit run --hook-stage "$stage" --files "${files[@]}" >> "$out/precommit.txt" 2>&1 || r=$?
    ((rc)) || rc=$r
  done
}

pass
pass
git add -A
echo "$rc" > "$out/precommit.rc"
