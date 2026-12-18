#!/usr/bin/env bash
# Usage: fetch-thread.sh <dir>   (env: GH_TOKEN GH_REPO N IS_PR)
# Writes the files that build-task.sh reads; paginated lists become one flat array.
set -euo pipefail

dir=${1:?usage: fetch-thread.sh <dir>}
: "${GH_TOKEN:?}" "${GH_REPO:?}"
[[ ${N:-} =~ ^[0-9]+$ ]] || { echo "N not numeric" >&2; exit 2; }
mkdir -p "$dir"

list() { gh api --paginate --slurp "repos/$GH_REPO/$1" | jq 'add // []' > "$dir/$2"; }

if [[ ${IS_PR:-} == true ]]; then
  gh api "repos/$GH_REPO/pulls/$N" > "$dir/item.json"
  list "issues/$N/comments" comments.json
  list "pulls/$N/reviews" reviews.json
  list "pulls/$N/comments" review-comments.json
  ref=$(jq -r '.head.ref // ""' "$dir/item.json")
  if [[ $ref =~ ^feature/issue-([0-9]+)-[0-9]+$ ]]; then
    gh api "repos/$GH_REPO/issues/${BASH_REMATCH[1]}" > "$dir/origin.json"
    list "issues/${BASH_REMATCH[1]}/comments" origin-comments.json
  fi
else
  gh api "repos/$GH_REPO/issues/$N" > "$dir/item.json"
  list "issues/$N/comments" comments.json
fi
