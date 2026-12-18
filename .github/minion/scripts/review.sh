#!/usr/bin/env bash
# Usage: review.sh clear|rotate|drop|decide <out-dir>; decide prints fix=true|false
set -euo pipefail

cmd=${1:?usage: review.sh clear|rotate|drop|decide <out-dir>}
dir=${2:?usage: review.sh clear|rotate|drop|decide <out-dir>}

case $cmd in
  clear) rm -rf "$dir/review.md" "$dir/review-1.md" ;;
  drop) rm -rf "$dir/review.md" ;;
  rotate)
    if [[ -e $dir/review.md || -L $dir/review.md ]]; then
      rm -rf "$dir/review-1.md"
      mv "$dir/review.md" "$dir/review-1.md"
    fi
    ;;
  decide)
    shopt -s extglob
    fix=true
    if [[ -f $dir/review.md && ! -L $dir/review.md && -f $dir/precommit.rc && ! -L $dir/precommit.rc ]]; then
      review=$(<"$dir/review.md")
      review=${review##+([[:space:]])}
      review=${review%%+([[:space:]])}
      if [[ $review == "No findings." && $(<"$dir/precommit.rc") == 0 ]]; then
        fix=false
      fi
    fi
    echo "fix=$fix"
    ;;
  *)
    echo "unknown command: $cmd" >&2
    exit 2
    ;;
esac
