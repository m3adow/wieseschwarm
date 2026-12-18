#!/usr/bin/env bash
# Usage: publish-issue.sh   (in the workspace root: repo/ at the base, out/ the artifact)
set -euo pipefail

tmp=$(mktemp -d)
pr=''
on_branch=''

on_exit() {
  local rc=$?
  rm -rf "$tmp"
  ((rc == 0)) && return 0
  trap - EXIT
  {
    printf 'Publishing failed. [Run](%s)\n' "${RUN_URL:-}"
    [[ -z $on_branch ]] || printf '\nThe change is already on the branch %s.\n' "$on_branch"
    [[ -z $pr ]] || printf '\nPull request: %s\n' "$pr"
  } | gh issue comment "${N:-}" --body-file - > /dev/null || true
  [[ ${IS_PR:-} == true ]] || gh issue edit "${N:-}" --remove-label minion > /dev/null || true
  exit "$rc"
}
trap on_exit EXIT

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
config=$here/../opencode.json
: "${GH_TOKEN:?}" "${GH_REPO:?}" "${APP_SLUG:?}" "${TITLE:?}" "${OWNER:?}" "${RUN_URL:?}"
[[ ${N:-} =~ ^[0-9]+$ && ${RUN_NUMBER:-} =~ ^[0-9]+$ ]] || { echo "N or RUN_NUMBER not numeric" >&2; exit 2; }

work=$PWD

if [[ ${IS_PR:-} == true ]]; then
  gh api "repos/$GH_REPO/pulls/$N" > "$tmp/pr.json"
  jq -e --arg bot "$APP_SLUG[bot]" --arg repo "$GH_REPO" '
    .state == "open" and .user.login == $bot
    and (.head.repo.full_name // "" | ascii_downcase) == ($repo | ascii_downcase)
    and (.head.ref // "" | test("^feature/issue-[0-9]+-[0-9]+$"))' "$tmp/pr.json" > /dev/null \
    || { echo "PR #$N is not an open pull request of this bot from this repository" >&2; exit 1; }
  head_ref=$(jq -r .head.ref "$tmp/pr.json")
fi

unlabel() { [[ ${IS_PR:-} == true ]] || gh issue edit "$N" --remove-label minion > /dev/null; }

usable() { [[ -f $1 && ! -L $1 ]] && grep -q '[^[:space:]]' "$1"; }

stop_with() {
  printf '%s\n\n[Run](%s)\n' "$1" "$RUN_URL" > "$tmp/c.md"
  gh issue comment "$N" --body-file "$tmp/c.md" > /dev/null
  unlabel
  exit 0
}

cut_to() {
  perl -CS -0777 -e '
    $n = shift; $t = <STDIN>; $cut = length($t) > $n; $t = substr($t, 0, $n) if $cut;
    for (split /\n/, $t, -1) {
      if ($c) { $c = "" if /^ {0,3}\Q$c\E{$l,}[ \t\r]*$/; next }
      next unless /^ {0,3}(`{3,}|~{3,})(.*)$/ && !(substr($1, 0, 1) eq "`" && $2 =~ /`/);
      ($c, $l) = (substr($1, 0, 1), length $1);
    }
    $t .= ($t =~ /\n\z/ ? "" : "\n") . ($c x $l) . "\n" if $c;
    $t .= "\n[cut: too long for one comment]\n" if $cut;
    print $t' "$1"
}

model() { jq -r --arg a "$1" '.agent[$a].model' "$config"; }

if [[ ${REVIEW_ONLY:-} == true ]]; then
  if [[ ${WORK_RESULT:-} == cancelled ]]; then
    printf 'The review was cancelled. [Run](%s)\n' "$RUN_URL" > "$tmp/body.md"
  elif [[ ${WORK_RESULT:-} == success ]] && usable out/review.md && "$here/sanitize.sh" out/review.md "$tmp/review.md"; then
    {
      printf 'Review of the whole pull request by %s.\n\n' "$(model reader-big)"
      cat "$tmp/review.md"
    } > "$tmp/c.md"
    printf '%s\n\nNothing was changed. To have findings fixed, comment `/minion` and say which.\n\n<sub>Model: %s. [Run](%s)</sub>\n' \
      "$(cut_to 60000 < "$tmp/c.md")" "$(model reader-big)" "$RUN_URL" > "$tmp/body.md"
  else
    printf 'The review produced no result. [Run](%s)\n' "$RUN_URL" > "$tmp/body.md"
  fi
  gh pr comment "$N" --body-file "$tmp/body.md" > /dev/null
  exit 0
fi

near=''
if [[ ${NEAR_MISS:-} == true ]]; then
  near=$'\n\nThis ran as an instruction. To ask the bigger model for a review, comment exactly `/minion review`.'
fi

if usable out/summary.md; then
  "$here/sanitize.sh" out/summary.md "$tmp/summary.md"
else
  echo "The agent wrote no summary." > "$tmp/summary.md"
fi

if [[ ${WORK_RESULT:-} == cancelled ]]; then
  stop_with "The run was cancelled; nothing was published."
fi
if [[ ${WORK_RESULT:-} != success ]]; then
  stop_with "The run failed before it finished; nothing was published."
fi
if [[ ${HAS_CHANGES:-} != true ]]; then
  stop_with "$(cut_to 60000 < "$tmp/summary.md")$near"$'\n\n'"Reply with a comment that starts with \`/minion\` to continue."
fi

branch=feature/issue-$N-$RUN_NUMBER
cd repo
[[ ${IS_PR:-} == true ]] || git switch -q -c "$branch"
rc=0
sensitive=$("$here/apply-patch.sh" "$work/out/change.patch") || rc=$?
if ((rc == 3)); then
  stop_with "The change touched workflow files, which the agent may not change; nothing was published."
elif ((rc != 0)); then
  stop_with "The patch could not be applied (exit $rc); nothing was published."
fi

bot_id=$(gh api "users/${APP_SLUG}%5Bbot%5D" --jq .id)
commit() {
  git -c "user.name=$APP_SLUG[bot]" -c "user.email=$bot_id+$APP_SLUG[bot]@users.noreply.github.com" \
    commit -q -m "$1"
}

if [[ ${IS_PR:-} == true ]]; then
  commit "Follow up on #$N"
  if ! pushed=$(LC_ALL=C git push --porcelain origin "HEAD:refs/heads/$head_ref"); then
    grep -Eq $'^!\t[^\t]*\t\\[rejected\\]' <<< "$pushed" || exit 1
    stop_with "The branch changed while I was working. Send the comment again."
  fi
  on_branch=$head_ref
else
  commit "$TITLE (#$N)"
  git push -q origin "$branch"
  on_branch=$branch
fi
cd "$work"


review_comment() {
  if usable out/review.md && "$here/sanitize.sh" out/review.md "$tmp/review.md"; then
    {
      printf 'Review of the final version by %s. Comment `/minion review` for a second look by the bigger model.\n\n' "$(model reader)"
      cat "$tmp/review.md"
    } > "$tmp/c.md"
  else
    printf 'The final review produced no result. [Run](%s)\n' "$RUN_URL" > "$tmp/c.md"
  fi
}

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
  footer=$(printf '<sub>Model: %s. [Run](%s)</sub>' "$(jq -r .agent.worker.model "$config")" "$RUN_URL")
  if [[ ${IS_PR:-} == true ]]; then
    review_comment
    printf '%s%s\n\n%s\n\n%s\n' "$(cut_to 30000 < "$tmp/summary.md")" "$near" "$(cut_to 25000 < "$tmp/c.md")" "$footer"
  else
    printf 'Closes #%s\n\n%s\n\n%s%s\n' "$N" "$footer" "$(cut_to 60000 < "$tmp/summary.md")" "$near"
  fi
} > "$tmp/body.md"

if [[ ${IS_PR:-} == true ]]; then
  gh pr comment "$N" --body-file "$tmp/body.md" > /dev/null
  exit 0
fi

pr=$(cd repo && gh pr create --head "$branch" --title "$TITLE" --body-file "$tmp/body.md" --reviewer "$OWNER")

review_comment
gh pr comment "$pr" --body-file "$tmp/c.md" > /dev/null
unlabel
