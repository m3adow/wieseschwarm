#!/usr/bin/env bash
# Usage: run-hooks.sh <out-dir> [base]   (in the repository; base defaults to agent-base)
# Prints tree=<id> and nonempty=<bool> for $GITHUB_OUTPUT; the patch comes from that tree.
set -euo pipefail

out=${1:?usage: run-hooks.sh <out-dir> [base]}
base=${2:-agent-base}
list=$(mktemp)
trap 'rm -f "$list"' EXIT

pass() {
  git add -A
  git diff --cached --name-only --diff-filter=d -z "$base" > "$list"
  mapfile -d '' files < "$list"
  rc=0
  : > "$out/precommit.txt"
  ((${#files[@]})) || return 0
  local stage r
  for stage in pre-commit pre-push; do
    r=0
    env -u GITHUB_OUTPUT pre-commit run --hook-stage "$stage" --files "${files[@]}" >> "$out/precommit.txt" 2>&1 || r=$?
    ((rc)) || rc=$r
  done
}

pass
pass
git add -A
echo "$rc" > "$out/precommit.rc"
tree=$(git write-tree)
echo "tree=$tree"
if [[ $tree == "$(git rev-parse "$base^{tree}")" ]]; then
  echo "nonempty=false"
else
  echo "nonempty=true"
fi
