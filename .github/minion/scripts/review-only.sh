#!/usr/bin/env bash
# Usage: review-only.sh   (env: IS_PR COMMENT; prints review_only=true|false)
set -euo pipefail
shopt -s extglob

c=${COMMENT-}
c=${c##+([[:space:]])}
c=${c%%+([[:space:]])}
if [[ ${IS_PR-} == true && $c == '/minion review' ]]; then
  echo "review_only=true"
else
  echo "review_only=false"
fi
