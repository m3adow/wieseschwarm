#!/usr/bin/env bash
# Usage: apply-patch.sh <patch-file>   (run inside a clean checkout)
# Prints touched sensitive paths to stdout.
# Exit 3: touches .github/workflows/ (tree reset). Exit 4: patch missing or empty.
set -euo pipefail

patch=${1:?usage: apply-patch.sh <patch-file>}
if [[ ! -s $patch ]]; then
  echo "patch file missing or empty: $patch" >&2
  exit 4
fi

git apply --index "$patch" >&2

sensitive=()
workflows=0
while IFS= read -r -d '' path; do
  case $path in
    .github/workflows/*) workflows=1 ;;&
    .github/* | .claude/* | .pre-commit-config.yaml | .sops.yaml | .gitmodules | renovate.json)
      sensitive+=("$path")
      ;;
  esac
done < <(git diff --cached --name-only --no-renames -z)
wait "$!"

if ((${#sensitive[@]})); then
  printf '%s\n' "${sensitive[@]}"
fi

if ((workflows)); then
  echo "patch touches .github/workflows/, refusing" >&2
  git reset -q --hard HEAD
  exit 3
fi
