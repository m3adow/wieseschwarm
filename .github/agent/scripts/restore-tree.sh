#!/usr/bin/env bash
# Usage: restore-tree.sh <tree>   (run at the repository root)
set -euo pipefail

git read-tree "${1:?usage: restore-tree.sh <tree>}"
git restore --worktree .
git clean -ffdq
