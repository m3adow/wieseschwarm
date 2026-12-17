#!/usr/bin/env bash
set -euo pipefail

# pre-commit exports GIT_INDEX_FILE; without this the fixtures would clobber the real index
unset "${!GIT_@}"

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
apply="$here/apply-patch.sh"
sanitize="$here/sanitize.sh"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

fail() { echo "FAIL ${FUNCNAME[1]}: $*" >&2; exit 1; }

new_repo() {
  mkdir "$tmp/$1"
  cd "$tmp/$1"
  git init -q
  git config user.email test@example.invalid
  git config user.name test
  mkdir .claude
  echo hi > README.md
  echo '{}' > renovate.json
  echo '{}' > .claude/settings.json
  echo a: 1 > a.yaml
  git add -A
  git commit -qm init
}

make_patch() {
  git add -A
  git diff --cached --binary -M HEAD > "$1"
  git reset -q --hard HEAD
}

run_apply() {
  rc=0
  out=$("$apply" "$1" 2>/dev/null) || rc=$?
}

t1_plain_file() {
  new_repo t1
  echo more >> README.md
  make_patch "$tmp/t1.patch"
  run_apply "$tmp/t1.patch"
  [[ $rc -eq 0 ]] || fail "rc=$rc"
  [[ $(git diff --cached --name-only) == README.md ]] || fail "index"
  [[ -z $out ]] || fail "stdout: $out"
}

t2_new_workflow() {
  new_repo t2
  mkdir -p .github/workflows
  echo x: 1 > .github/workflows/x.yaml
  make_patch "$tmp/t2.patch"
  run_apply "$tmp/t2.patch"
  [[ $rc -eq 3 ]] || fail "rc=$rc"
  [[ -z $(git status --porcelain) ]] || fail "tree not clean"
}

t3_sensitive_paths() {
  new_repo t3
  echo '{"a":1}' > .claude/settings.json
  echo '{"a":1}' > renovate.json
  make_patch "$tmp/t3.patch"
  run_apply "$tmp/t3.patch"
  [[ $rc -eq 0 ]] || fail "rc=$rc"
  [[ $out == $'.claude/settings.json\nrenovate.json' ]] || fail "stdout: $out"
}

t4_empty_patch() {
  new_repo t4
  : > "$tmp/t4.patch"
  run_apply "$tmp/t4.patch"
  [[ $rc -eq 4 ]] || fail "rc=$rc"
  run_apply "$tmp/does-not-exist.patch"
  [[ $rc -eq 4 ]] || fail "missing: rc=$rc"
}

t5_sanitize_mentions() {
  printf 'hi @someone, img:1@sha256:ab and actions/checkout@v7 and @@x\n' > "$tmp/t5.in"
  "$sanitize" "$tmp/t5.in" "$tmp/t5.out"
  local s
  s=$(<"$tmp/t5.out")
  [[ $s != *'@someone'* && $s == *someone* ]] || fail "mention not broken: $s"
  [[ $s != *'@@x'* && $s == *x ]] || fail "double @: $s"
  [[ $s == *'img:1@sha256:ab'* ]] || fail "digest changed: $s"
  [[ $s == *'checkout@v7'* ]] || fail "action pin changed: $s"
}

t6_sanitize_truncates() {
  head -c 70000 /dev/zero | tr '\0' a > "$tmp/t6.in"
  "$sanitize" "$tmp/t6.in" "$tmp/t6.out"
  [[ $(wc -c < "$tmp/t6.out") -le 60000 ]] || fail "too long"
  # 3-byte characters: the cut at 60000 falls inside one and must drop it whole
  { printf a; for ((i = 0; i < 23333; i++)); do printf '\xe2\x82\xac'; done; } > "$tmp/t6b.in"
  "$sanitize" "$tmp/t6b.in" "$tmp/t6b.out"
  [[ $(wc -c < "$tmp/t6b.out") -eq 59998 ]] || fail "partial character kept"
}

t7_rename_into_workflows() {
  new_repo t7
  mkdir -p .github/workflows
  git mv a.yaml .github/workflows/a.yaml
  make_patch "$tmp/t7.patch"
  run_apply "$tmp/t7.patch"
  [[ $rc -eq 3 ]] || fail "rc=$rc"
  [[ -z $(git status --porcelain) && -f a.yaml ]] || fail "tree not restored"
}

t8_sanitize_missing_input() {
  local rc=0
  "$sanitize" "$tmp/nope" "$tmp/t8.out" 2>/dev/null || rc=$?
  [[ $rc -eq 1 && ! -e $tmp/t8.out ]] || fail "rc=$rc"
  : > "$tmp/t8.empty"
  rc=0
  "$sanitize" "$tmp/t8.empty" "$tmp/t8.out" 2>/dev/null || rc=$?
  [[ $rc -eq 1 && ! -e $tmp/t8.out ]] || fail "empty: rc=$rc"
}

t9_odd_path_names() {
  new_repo t9
  echo x > '.claude/näme é.md'
  make_patch "$tmp/t9.patch"
  run_apply "$tmp/t9.patch"
  [[ $rc -eq 0 ]] || fail "rc=$rc"
  [[ $out == '.claude/näme é.md' ]] || fail "stdout: $out"
}

t10_deleted_workflow() {
  new_repo t10
  mkdir -p .github/workflows
  echo x: 1 > .github/workflows/x.yaml
  git add -A
  git commit -qm workflow
  git rm -q .github/workflows/x.yaml
  make_patch "$tmp/t10.patch"
  run_apply "$tmp/t10.patch"
  [[ $rc -eq 3 ]] || fail "rc=$rc"
  [[ -f .github/workflows/x.yaml && -z $(git status --porcelain) ]] || fail "tree not restored"
}

t11_binary_mode_symlink() {
  new_repo t11
  head -c 256 /dev/urandom > blob.bin
  chmod +x README.md
  ln -s README.md link
  make_patch "$tmp/t11.patch"
  run_apply "$tmp/t11.patch"
  [[ $rc -eq 0 && -z $out ]] || fail "rc=$rc out=$out"
  [[ -L link && -f blob.bin && -x README.md ]] || fail "result not applied"
}

t12_write_through_symlink() {
  new_repo t12
  ln -s .github dot
  mkdir -p .github/workflows
  echo x: 1 > .github/workflows/x.yaml
  git add dot .github
  git diff --cached --binary HEAD > "$tmp/t12.patch"
  git reset -q --hard HEAD
  rm -rf .github dot
  sed -i 's#\.github/workflows/x\.yaml#dot/workflows/x.yaml#g' "$tmp/t12.patch"
  run_apply "$tmp/t12.patch"
  [[ $rc -ne 0 && $rc -ne 4 ]] || fail "rc=$rc"
  [[ ! -e .github/workflows/x.yaml ]] || fail "workflow written"
}

for t in t1_plain_file t2_new_workflow t3_sensitive_paths t4_empty_patch \
  t5_sanitize_mentions t6_sanitize_truncates t7_rename_into_workflows \
  t8_sanitize_missing_input t9_odd_path_names t10_deleted_workflow \
  t11_binary_mode_symlink t12_write_through_symlink; do
  ("$t")
  echo "ok $t"
done
