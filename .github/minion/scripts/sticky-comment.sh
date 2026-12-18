#!/usr/bin/env bash
# Usage: sticky-comment.sh <pr-number> <body-file>   (env: GH_TOKEN GH_REPO APP_SLUG [MARKER])
set -euo pipefail

pr=${1:?usage: sticky-comment.sh <pr-number> <body-file>}
body=${2:?usage: sticky-comment.sh <pr-number> <body-file>}
: "${GH_TOKEN:?}" "${GH_REPO:?}" "${APP_SLUG:?}"
[[ $pr =~ ^[0-9]+$ ]] || { echo "not a PR number: $pr" >&2; exit 2; }

marker=${MARKER:-'<!-- agent-assessment -->'}
tmp=$(mktemp)
trap 'rm -f "$tmp"' EXIT
{ cat "$body"; printf '\n\n%s\n' "$marker"; } > "$tmp"

id=$(gh api --paginate "repos/$GH_REPO/issues/$pr/comments" \
  | jq -r --arg login "$APP_SLUG[bot]" --arg marker "$marker" \
    '.[] | select(.user.login == $login and (.body | contains($marker))) | .id' \
  | tail -n 1)

if [[ -n $id ]]; then
  gh api -X PATCH "repos/$GH_REPO/issues/comments/$id" -F "body=@$tmp" > /dev/null
else
  gh api -X POST "repos/$GH_REPO/issues/$pr/comments" -F "body=@$tmp" > /dev/null
fi
