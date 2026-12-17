#!/usr/bin/env bash
# Usage: publish-issue.sh   (in the workspace root: repo/ at the base commit, out/ = artifact)
# env: GH_TOKEN GH_REPO APP_SLUG N TITLE OWNER RUN_URL RUN_NUMBER HAS_CHANGES WORK_RESULT
set -euo pipefail

tmp=$(mktemp -d)
pr=''

on_exit() {
  local rc=$?
  rm -rf "$tmp"
  ((rc == 0)) && return 0
  trap - EXIT
  {
    printf 'Publishing failed. [Run](%s)\n' "${RUN_URL:-}"
    [[ -z $pr ]] || printf '\nPull request: %s\n' "$pr"
  } | gh issue comment "${N:-}" --body-file - > /dev/null || true
  gh issue edit "${N:-}" --remove-label minion > /dev/null || true
  exit "$rc"
}
trap on_exit EXIT

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
config=$here/../opencode.json
: "${GH_TOKEN:?}" "${GH_REPO:?}" "${APP_SLUG:?}" "${TITLE:?}" "${OWNER:?}" "${RUN_URL:?}"
[[ ${N:-} =~ ^[0-9]+$ && ${RUN_NUMBER:-} =~ ^[0-9]+$ ]] || { echo "N or RUN_NUMBER not numeric" >&2; exit 2; }

work=$PWD

unlabel() { gh issue edit "$N" --remove-label minion > /dev/null; }

usable() { [[ -f $1 && ! -L $1 ]] && grep -q '[^[:space:]]' "$1"; }

stop_with() {
  printf '%s\n\n[Run](%s)\n' "$1" "$RUN_URL" > "$tmp/c.md"
  gh issue comment "$N" --body-file "$tmp/c.md" > /dev/null
  unlabel
  exit 0
}

if usable out/summary.md; then
  "$here/sanitize.sh" out/summary.md "$tmp/summary.md"
else
  echo "The agent wrote no summary." > "$tmp/summary.md"
fi

if [[ ${WORK_RESULT:-} != success ]]; then
  stop_with "The run failed before it finished; nothing was published."
fi
if [[ ${HAS_CHANGES:-} != true ]]; then
  stop_with "$(cat "$tmp/summary.md")"
fi

branch=feature/issue-$N-$RUN_NUMBER
cd repo
git switch -q -c "$branch"
rc=0
sensitive=$("$here/apply-patch.sh" "$work/out/change.patch") || rc=$?
if ((rc == 3)); then
  stop_with "The change touched workflow files, which the agent may not change; nothing was published."
elif ((rc != 0)); then
  stop_with "The patch could not be applied (exit $rc); nothing was published."
fi

bot_id=$(gh api "users/${APP_SLUG}%5Bbot%5D" --jq .id)
git -c "user.name=$APP_SLUG[bot]" -c "user.email=$bot_id+$APP_SLUG[bot]@users.noreply.github.com" \
  commit -q -m "$TITLE (#$N)"
git push -q origin "$branch"
cd "$work"

{
  if [[ -n $sensitive ]]; then
    # a 60000-byte summary leaves room for 50 paths of 90 characters below the 65536 limit
    total=$(printf '%s\n' "$sensitive" | wc -l)
    printf '%s\n' "$sensitive" | sed -n '1,50p' | cut -c1-90 | tr '`' "'" > "$tmp/paths"
    "$here/sanitize.sh" "$tmp/paths" "$tmp/paths.safe"
    printf '> [!WARNING]\n> This change touches files that run code or steer automation:\n>\n'
    sed 's/^/> - `/; s/$/`/' "$tmp/paths.safe"
    if ((total > 50)); then printf '> - and %d more\n' "$((total - 50))"; fi
    printf '\n'
  fi
  printf 'Closes #%s\n\n' "$N"
  printf '<sub>Model: %s. [Run](%s)</sub>\n\n' "$(jq -r .agent.worker.model "$config")" "$RUN_URL"
  cat "$tmp/summary.md"
} > "$tmp/body.md"

pr=$(cd repo && gh pr create --head "$branch" --title "$TITLE" --body-file "$tmp/body.md" --reviewer "$OWNER")

if usable out/review.md && "$here/sanitize.sh" out/review.md "$tmp/review.md"; then
  { printf 'Review of the final version by %s.\n\n' "$(jq -r .agent.reader.model "$config")"; cat "$tmp/review.md"; } > "$tmp/c.md"
else
  printf 'The final review produced no result. [Run](%s)\n' "$RUN_URL" > "$tmp/c.md"
fi
gh pr comment "$pr" --body-file "$tmp/c.md" > /dev/null
unlabel
