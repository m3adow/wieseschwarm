#!/usr/bin/env bash
# Usage: review-only.sh   (env: IS_PR COMMENT; prints review_only=, near_miss=)
set -euo pipefail
shopt -s extglob

c=${COMMENT-}
c=${c##+([[:space:]])}
c=${c%%+([[:space:]])}
review_only=false
near_miss=false
if [[ ${IS_PR-} == true && $c == '/minion review' ]]; then
  review_only=true
elif [[ ${c,,} == '/minion review'* && $c != '/minion review' ]]; then
  near_miss=true
fi
echo "review_only=$review_only"
echo "near_miss=$near_miss"
