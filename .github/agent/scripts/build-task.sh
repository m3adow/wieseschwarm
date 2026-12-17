#!/usr/bin/env bash
# Usage: build-task.sh <dir>   (env: OWNER BOT COMMENT; prints task.md)
# <dir>: item, comments; a PR adds reviews, review-comments, origin (all .json)
set -euo pipefail

dir=${1:?usage: build-task.sh <dir>}
: "${OWNER:?}" "${BOT:?}"
export COMMENT=${COMMENT-}

is_pr=false
[[ ! -f $dir/reviews.json ]] || is_pr=true

opt() { if [[ -f $dir/$1 ]]; then cat "$dir/$1"; else echo "$2"; fi; }

jq -nr --arg owner "$OWNER" --arg bot "$BOT" --argjson pr "$is_pr" \
  --slurpfile item "$dir/item.json" --slurpfile origin <(opt origin.json null) \
  --slurpfile comments "$dir/comments.json" --slurpfile reviews <(opt reviews.json '[]') \
  --slurpfile inline <(opt review-comments.json '[]') \
  --slurpfile ocomments <(opt origin-comments.json '[]') '
  def clean: (. // "") | gsub("\r"; "");
  def quoted: clean | split("\n") | map("> " + .) | join("\n");
  def who: if .user.login == $owner then "owner" elif .user.login == $bot then "bot" else empty end;
  def place($p): if $pr then ", on the \($p)" else "" end;
  def ok: .user.login == $owner or .user.login == $bot;
  def entries:
    [ ($ocomments[0][] | {t: .created_at, h: "\(who)\(place("issue"))", b: .body}),
      ($comments[0][] | {t: .created_at, h: "\(who)\(place("pull request"))", b: .body}),
      ($reviews[0][] | {t: .submitted_at, h: "\(who)\(place("pull request"))", b: .body}),
      ($inline[0][] | {t: .created_at, h: "\(who) on \(.path) line \(.line // .original_line // "?")", b: .body})
    ]
    | map(select(.b | clean | test("\\S")))
    | sort_by(.t // "")
    | map("### \(.h)\n\(.b | quoted)\n");
  ($origin[0] // null) as $o
  | if ($item[0] | ok | not) or ($o != null and ($o | ok | not))
    then error("the item or its origin was not written by the owner or the bot") else . end
  | [ (if $pr and $o == null
       then (if ($item[0].head.ref // "" | test("^feature/issue-[0-9]+-[0-9]+$"))
             then error("origin.json is missing for a numbered branch") else . end
             | "# \($item[0].title)\n\nThe original issue is not known: the branch name does not name one.\n")
       else ($o // $item[0]) as $i | "# \($i.title)\n\n\($i.body | clean)\n" end),
      (if $pr then "## Pull request\n\n\($item[0].title)\n\n\($item[0].body | clean)\n" else empty end),
      "## Thread\n",
      entries[],
      (if $ENV.COMMENT != "" then
         "## Current instruction\n\n\($ENV.COMMENT | clean | sub("^/minion(\\s+|$)"; "") | sub("\\s+$"; ""))"
       else empty end)
    ] | join("\n")
'
