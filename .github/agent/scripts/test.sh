#!/usr/bin/env bash
set -euo pipefail

# git hooks export GIT_DIR and GIT_INDEX_FILE; fixtures would write to the real repo
unset "${!GIT_@}"

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
apply="$here/apply-patch.sh"
sanitize="$here/sanitize.sh"
publish="$here/publish-issue.sh"
hooks="$here/run-hooks.sh"
restore="$here/restore-tree.sh"
reviews="$here/review.sh"
config="$here/../opencode.json"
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
  printf 'hi @someone, img:1@sha256:ab and actions/checkout@v7 and @@x a@b.example\n' > "$tmp/t5.in"
  "$sanitize" "$tmp/t5.in" "$tmp/t5.out"
  local s
  s=$(<"$tmp/t5.out")
  [[ $s != *'@someone'* && $s == *someone* ]] || fail "mention not broken: $s"
  [[ $s != *'@@x'* && $s == *'@@'* ]] || fail "double @: $s"
  [[ $s == *'img:1@sha256:ab'* ]] || fail "digest changed: $s"
  [[ $s == *'checkout@v7'* ]] || fail "action pin changed: $s"
  [[ $s == *'a@b.example'* ]] || fail "address changed: $s"
}

t5b_sanitize_mention_evasions() {
  local form s
  for form in '_@octocat_' '__@octocat__' '&#64;octocat' '&#64octocat' '&#x40;octocat' \
    '&commat;octocat' '@&#111;ctocat'; do
    printf 'x %s\n' "$form" > "$tmp/t5b.in"
    "$sanitize" "$tmp/t5b.in" "$tmp/t5b.out"
    s=$(<"$tmp/t5b.out")
    [[ $s =~ @[A-Za-z0-9\&] ]] && fail "still a mention: $form -> $s"
    [[ $s == *octocat* || $s == *ctocat* ]] || fail "text lost: $form -> $s"
    [[ $s == *$'\xe2\x80\x8b'* ]] || fail "not neutralised: $form -> $s"
  done
  return 0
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

t13_diff_failure_fails_closed() {
  new_repo t13
  mkdir -p .github/workflows
  echo x: 1 > .github/workflows/x.yaml
  make_patch "$tmp/t13.patch"
  mkdir "$tmp/shim"
  printf '#!/usr/bin/env bash\n[[ $1 == diff ]] && exit 128\nexec %s "$@"\n' "$(command -v git)" > "$tmp/shim/git"
  chmod +x "$tmp/shim/git"
  rc=0
  out=$(PATH="$tmp/shim:$PATH" "$apply" "$tmp/t13.patch" 2>/dev/null) || rc=$?
  [[ $rc -ne 0 && $rc -ne 3 && $rc -ne 4 ]] || fail "rc=$rc"
  [[ -z $out ]] || fail "stdout: $out"
}

mkdir "$tmp/bin"
cat > "$tmp/bin/gh" <<'STUB'
#!/usr/bin/env bash
{ printf 'ARGS:'; printf ' [%s]' "$@"; printf '\n'; } >> "$GH_DIR/args.log"
prev=''
for a in "$@"; do
  if [[ $prev == --body-file ]]; then
    { if [[ $a == - ]]; then cat; else cat "$a"; fi; } >> "$GH_DIR/$1-$2.body"
  fi
  prev=$a
done
[[ -n ${GH_FAIL:-} && "$1 $2" == "$GH_FAIL" ]] && exit 1
case $1 in
  api) echo 4242 ;;
  pr) [[ $2 == create ]] && echo https://example.invalid/pull/7 ;;
esac
exit 0
STUB
chmod +x "$tmp/bin/gh"

new_pub() {
  ws=$tmp/$1
  mkdir -p "$ws/out" "$ws/gh"
  git init -q --bare "$ws/remote.git"
  git clone -q "$ws/remote.git" "$ws/repo" 2>/dev/null
  cd "$ws/repo"
  git config user.email test@example.invalid
  git config user.name test
  mkdir .claude
  echo hi > README.md
  echo '{}' > .claude/settings.json
  git add -A
  git commit -qm init
  git push -q origin HEAD:refs/heads/main
  git switch -q --detach HEAD
  cd "$ws"
}

pub_patch() {
  (cd "$ws/repo" && git add -A && git diff --cached --binary HEAD > "$ws/out/change.patch" \
    && git reset -q --hard HEAD && git clean -fdq)
}

run_pub() {
  rc=0
  (cd "$ws" && env PATH="$tmp/bin:$PATH" GH_DIR="$ws/gh" GH_TOKEN=x GH_REPO=o/r APP_SLUG=minion N=12 \
    TITLE='Fix the thing' OWNER=m3adow RUN_URL=https://example.invalid/run/1 RUN_NUMBER=34 \
    HAS_CHANGES=true WORK_RESULT=success "$@" "$publish") > "$ws/stdout" 2> "$ws/stderr" || rc=$?
  args=$(cat "$ws/gh/args.log" 2>/dev/null || true)
  branch=feature/issue-12-34
}

has_branch() { git -C "$ws/remote.git" rev-parse -q --verify "refs/heads/$branch" > /dev/null; }

body() { cat "$ws/gh/$1.body" 2> /dev/null || true; }

p1_good_run() {
  new_pub p1
  echo more >> repo/README.md
  echo new > repo/new.txt
  pub_patch
  echo 'Changed README and added new.txt.' > out/summary.md
  printf 'Looks fine.\n' > out/review.md
  run_pub
  [[ $rc -eq 0 ]] || fail "rc=$rc: $(<"$ws/stderr")"
  has_branch || fail "no branch"
  [[ $(git -C "$ws/remote.git" diff --name-only main "$branch") == $'README.md\nnew.txt' ]] || fail "files"
  [[ $(git -C "$ws/remote.git" log -1 --format='%an <%ae>' "$branch") == \
    'minion[bot] <4242+minion[bot]@users.noreply.github.com>' ]] || fail "author"
  [[ $args == *'[pr] [create] '* && $args == *'[--title] [Fix the thing]'* ]] || fail "title: $args"
  [[ $args == *'[--reviewer] [m3adow]'* && $args == *'[--head] [feature/issue-12-34]'* ]] || fail "args"
  [[ $args == *'[api] [users/minion%5Bbot%5D]'* ]] || fail "id lookup"
  [[ $(git -C "$ws/remote.git" log -1 --format=%s "$branch") == 'Fix the thing (#12)' ]] || fail "subject"
  local b
  b=$(body pr-create)
  [[ $b == *'Closes #12'*'Model: '*'Changed README and added new.txt.'* ]] || fail "body order: $b"
  [[ $b == *"$(jq -r .agent.worker.model "$config")"* && $b == *https://example.invalid/run/1* ]] || fail "footer"
  [[ $b != *WARNING* ]] || fail "unexpected warning"
  b=$(body pr-comment)
  [[ $b == "Review of the final version by $(jq -r .agent.reader.model "$config")."* && $b == *'Looks fine.'* ]] \
    || fail "review: $b"
  [[ $args == *'[issue] [edit] [12] [--remove-label] [minion]'* ]] || fail "label"
}

p2_work_failed_hides_draft() {
  new_pub p2
  echo more >> repo/README.md
  pub_patch
  echo 'DRAFT-SECRET-TEXT' > out/summary.md
  run_pub WORK_RESULT=failure
  [[ $rc -eq 0 ]] || fail "rc=$rc"
  [[ $(body issue-comment) == *'The run failed before it finished; nothing was published.'* ]] || fail "comment"
  [[ $(body issue-comment) == *https://example.invalid/run/1* ]] || fail "run link"
  [[ $args != *DRAFT-SECRET-TEXT* && $(body issue-comment) != *DRAFT-SECRET-TEXT* ]] || fail "draft leaked"
  has_branch && fail "pushed"
  [[ $args != *'[pr] [create]'* && $args == *'[--remove-label] [minion]'* ]] || fail "args"
}

p3_no_changes() {
  new_pub p3
  echo 'Nothing to do, because it exists.' > out/summary.md
  run_pub HAS_CHANGES=false
  [[ $rc -eq 0 ]] || fail "rc=$rc"
  [[ $(body issue-comment) == *'Nothing to do, because it exists.'* ]] || fail "summary comment"
  has_branch && fail "pushed"
  [[ $args != *'[pr] [create]'* && $args == *'[--remove-label] [minion]'* ]] || fail "args"
}

p4_workflow_refused() {
  new_pub p4
  mkdir -p repo/.github/workflows
  echo x: 1 > repo/.github/workflows/x.yaml
  pub_patch
  echo ok > out/summary.md
  run_pub
  [[ $rc -eq 0 ]] || fail "rc=$rc"
  [[ $(body issue-comment) == *'workflow files, which the agent may not change'* ]] \
    || fail "comment: $(body issue-comment)"
  has_branch && fail "pushed"
  [[ $args == *'[--remove-label] [minion]'* && $args != *'[pr] [create]'* ]] || fail "args"
}

p5_missing_review() {
  new_pub p5
  echo more >> repo/README.md
  pub_patch
  echo ok > out/summary.md
  run_pub
  [[ $rc -eq 0 ]] || fail "rc=$rc"
  [[ $(body pr-comment) == *'The final review produced no result.'* \
    && $(body pr-comment) == *https://example.invalid/run/1* ]] || fail "comment: $(body pr-comment)"
  [[ $(body pr-comment) != *'Review of the final version'* ]] || fail "claimed a review"
}

p6_sensitive_warning() {
  new_pub p6
  echo '{"a":1}' > repo/.claude/settings.json
  echo x > repo/.claude/@octocat.md
  pub_patch
  echo ok > out/summary.md
  echo r > out/review.md
  run_pub
  [[ $rc -eq 0 ]] || fail "rc=$rc"
  local b
  b=$(body pr-create)
  [[ $b == '> [!WARNING]'* && $b == *'files that run code or steer automation'* ]] || fail "no warning: $b"
  [[ $b == *'> - `.claude/settings.json`'* ]] || fail "path missing: $b"
  [[ $b != *'@octocat'* && $b == *octocat* ]] || fail "mention not neutralised: $b"
  [[ $b == *'> [!WARNING]'*'Closes #12'*ok* ]] || fail "order"
}

p6b_sensitive_warning_capped() {
  new_pub p6b
  mkdir repo/.claude/d
  local i pad
  pad=$(head -c 150 /dev/zero | tr '\0' a)
  for i in $(seq 120); do echo x > "repo/.claude/d/$(printf 'n%03d' "$i")$pad"; done
  pub_patch
  head -c 70000 /dev/zero | tr '\0' s > out/summary.md
  echo r > out/review.md
  run_pub
  [[ $rc -eq 0 ]] || fail "rc=$rc: $(<"$ws/stderr")"
  local b
  b=$(body pr-create)
  [[ $b == *'and 70 more'* && $b != *n051* && $b == *n050* ]] || fail "cap"
  ((${#b} < 65536)) || fail "body is ${#b} characters"
}

p7_title_is_data() {
  new_pub p7
  echo more >> repo/README.md
  pub_patch
  echo ok > out/summary.md
  echo r > out/review.md
  local t='$(touch pwned) `touch pwned2` "q" '"'s \\"
  run_pub TITLE="$t"
  [[ $rc -eq 0 ]] || fail "rc=$rc"
  [[ ! -e $ws/pwned && ! -e $ws/repo/pwned && ! -e $ws/pwned2 && ! -e $ws/repo/pwned2 ]] || fail "executed"
  [[ $args == *"[--title] [$t]"* ]] || fail "title not literal: $args"
  [[ $(git -C "$ws/remote.git" log -1 --format=%s "$branch") == "$t (#12)" ]] || fail "subject"
}

p8_push_failure() {
  new_pub p8
  echo more >> repo/README.md
  pub_patch
  echo ok > out/summary.md
  git -C repo remote set-url origin "$ws/nonexistent.git"
  run_pub
  [[ $rc -ne 0 ]] || fail "rc=0"
  [[ $(body issue-comment) == *'Publishing failed.'* && $(body issue-comment) == *https://example.invalid/run/1* ]] \
    || fail "comment: $(body issue-comment)"
  [[ $args == *'[--remove-label] [minion]'* && $args != *'[pr] [create]'* ]] || fail "args"
}

new_hook_repo() {
  ws=$tmp/$1
  mkdir -p "$ws/out" "$ws/stub"
  cd "$ws"
  git init -q repo
  cd repo
  git config user.email test@example.invalid
  git config user.name test
  echo broken > fix.txt
  echo x > gone.txt
  git add -A
  git commit -qm init
  git tag agent-base
  echo hi > "a b.txt"
  git rm -q gone.txt
  echo broken2 > fix.txt
  cat > "$ws/stub/pre-commit" <<'STUB'
#!/usr/bin/env bash
n=$(cat "$STUB_DIR/n" 2>/dev/null || echo 0)
echo $((n + 1)) > "$STUB_DIR/n"
printf '%s\0' "$@" > "$STUB_DIR/args.$((n + 1))"
echo "stub output $((n + 1))"
if [[ $(cat fix.txt) != fixed ]]; then echo fixed > fix.txt; exit 1; fi
exit "$STUB_RC"
STUB
  chmod +x "$ws/stub/pre-commit"
}

run_hooks() {
  rc=0
  (cd "$ws/repo" && env PATH="$ws/stub:$PATH" STUB_DIR="$ws/stub" STUB_RC="$1" "$hooks" "$ws/out") \
    > "$ws/stdout" 2>&1 || rc=$?
}

h1_second_pass_decides() {
  new_hook_repo h1
  run_hooks 0
  [[ $rc -eq 0 && $(cat "$ws/out/precommit.rc") == 0 ]] || fail "rc=$rc rcfile=$(cat "$ws/out/precommit.rc")"
  [[ $(git -C "$ws/repo" show :fix.txt) == fixed ]] || fail "fix not staged"
  [[ -z $(git -C "$ws/repo" status --porcelain | grep -v '^[MARD] ') ]] \
    || fail "unstaged leftovers: $(git -C "$ws/repo" status --porcelain)"
  [[ $(cat "$ws/out/precommit.txt") == stub* ]] || fail "precommit.txt"
  grep -qx 'nonempty=true' "$ws/stdout" || fail "nonempty: $(<"$ws/stdout")"
  new_hook_repo h1b
  run_hooks 1
  [[ $rc -eq 0 && $(cat "$ws/out/precommit.rc") == 1 ]] || fail "failing second pass: $(cat "$ws/out/precommit.rc")"
}

h2_files_passed() {
  new_hook_repo h2
  run_hooks 0
  local files f seen=0
  mapfile -d '' files < "$ws/stub/args.1"
  for f in "${files[@]}"; do [[ $f == 'a b.txt' ]] && seen=1; done
  ((seen)) || fail "name with spaces was split: ${files[*]}"
  [[ " ${files[*]} " == *' fix.txt '* ]] || fail "files: ${files[*]}"
  [[ " ${files[*]} " != *gone.txt* ]] || fail "deleted file passed"
}

h3_empty_change() {
  new_hook_repo h3
  git -C "$ws/repo" reset -q --hard agent-base
  git -C "$ws/repo" clean -fdq
  run_hooks 1
  [[ $rc -eq 0 && $(cat "$ws/out/precommit.rc") == 0 ]] || fail "rc file"
  [[ ! -e $ws/stub/n ]] || fail "pre-commit was called"
  grep -qx 'nonempty=false' "$ws/stdout" || fail "nonempty: $(<"$ws/stdout")"
}

p9_unusable_files_are_not_results() {
  local kind
  for kind in dir link blank; do
    new_pub "p9$kind"
    echo more >> repo/README.md
    pub_patch
    echo ok > out/summary.md
    case $kind in
      dir) mkdir out/review.md ;;
      link) echo 'No findings.' > "$ws/target"; ln -s "$ws/target" out/review.md ;;
      blank) printf ' \n\t\n' > out/review.md ;;
    esac
    run_pub
    [[ $rc -eq 0 ]] || fail "$kind: rc=$rc: $(<"$ws/stderr")"
    [[ $(body pr-comment) == *'The final review produced no result.'* ]] || fail "$kind: $(body pr-comment)"
    [[ $(body pr-comment) != *'No findings.'* ]] || fail "$kind: followed the link"
    new_pub "p9s$kind"
    echo more >> repo/README.md
    pub_patch
    echo r > out/review.md
    case $kind in
      dir) mkdir out/summary.md ;;
      link) echo SECRET-TARGET > "$ws/target"; ln -s "$ws/target" out/summary.md ;;
      blank) printf ' \n' > out/summary.md ;;
    esac
    run_pub
    [[ $rc -eq 0 ]] || fail "summary $kind: rc=$rc: $(<"$ws/stderr")"
    [[ $(body pr-create) == *'The agent wrote no summary.'* && $(body pr-create) != *SECRET-TARGET* ]] \
      || fail "summary $kind: $(body pr-create)"
  done
}

p10_trap_before_input_checks() {
  new_pub p10
  echo ok > out/summary.md
  run_pub APP_SLUG=
  [[ $rc -ne 0 ]] || fail "rc=0"
  [[ $(body issue-comment) == *'Publishing failed.'* && $args == *'[--remove-label] [minion]'* ]] \
    || fail "no trace on the issue: $args"
}

p11_failure_after_pr_links_it() {
  new_pub p11
  echo more >> repo/README.md
  pub_patch
  echo ok > out/summary.md
  echo r > out/review.md
  run_pub GH_FAIL='pr comment'
  [[ $rc -ne 0 ]] || fail "rc=0"
  [[ $(body issue-comment) == *'Publishing failed.'* && $(body issue-comment) == *https://example.invalid/pull/7* ]] \
    || fail "comment: $(body issue-comment)"
  [[ $args == *'[--remove-label] [minion]'* ]] || fail "label"
}

p12_many_sensitive_paths() {
  new_pub p12
  mkdir repo/.claude/d
  local i pad
  pad=$(head -c 60 /dev/zero | tr '\0' b)
  for i in $(seq 1200); do echo x > "repo/.claude/d/f$i$pad"; done
  pub_patch
  echo ok > out/summary.md
  echo r > out/review.md
  run_pub
  [[ $rc -eq 0 ]] || fail "rc=$rc: $(<"$ws/stderr")"
  [[ $(body pr-create) == *'and 1150 more'* ]] || fail "cap"
  [[ $(body pr-comment) == *'Review of the final version'* && $args == *'[--remove-label] [minion]'* ]] \
    || fail "script stopped early: $args"
}

review_dir() {
  ws=$tmp/$1
  mkdir -p "$ws/out"
}

r1_missing_first_review_second_works() {
  review_dir r1
  echo old > "$ws/out/review.md"
  echo old1 > "$ws/out/review-1.md"
  "$reviews" clear "$ws/out"
  [[ ! -e $ws/out/review.md && ! -e $ws/out/review-1.md ]] || fail "not cleared"
  "$reviews" rotate "$ws/out" || fail "rotate of a missing review failed"
  [[ ! -e $ws/out/review-1.md ]] || fail "invented review-1"
  echo second > "$ws/out/review.md"
  [[ $("$reviews" decide "$ws/out") == fix=* ]] || fail "decide output"
  "$reviews" rotate "$ws/out"
  [[ $(cat "$ws/out/review-1.md") == second && ! -e $ws/out/review.md ]] || fail "rotate"
  mkdir "$ws/out/review.md"
  "$reviews" drop "$ws/out"
  [[ ! -e $ws/out/review.md && -f $ws/out/review-1.md ]] || fail "drop"
  mkdir "$ws/out/review.md"
  "$reviews" clear "$ws/out"
  [[ ! -e $ws/out/review.md ]] || fail "clear of a directory"
}

r2_decide() {
  review_dir r2
  local d=$ws/out
  check() { [[ $("$reviews" decide "$d") == "fix=$1" ]] || fail "$2"; }
  check true "missing review and missing rc"
  echo 0 > "$d/precommit.rc"
  check true "missing review"
  printf ' \nNo findings.\n\n' > "$d/review.md"
  check false "padded No findings."
  echo 1 > "$d/precommit.rc"
  check true "hooks failed"
  echo 0 > "$d/precommit.rc"
  echo 'No findings. Really.' > "$d/review.md"
  check true "other text"
  : > "$d/review.md"
  check true "empty review"
  echo 'No findings.' > "$d/target"
  rm "$d/review.md"
  ln -s target "$d/review.md"
  check true "symlink"
  rm "$d/review.md"
  mkdir "$d/review.md"
  check true "directory"
}

h4_reviewer_cannot_change_the_patch() {
  new_hook_repo h4
  run_hooks 0
  local tree base
  tree=$(sed -n 's/^tree=//p' "$ws/stdout")
  base=$(git -C "$ws/repo" rev-parse agent-base)
  [[ -n $tree && $tree == "$(git -C "$ws/repo" write-tree)" ]] || fail "tree: $tree"
  git -C "$ws/repo" diff --binary "$base" "$tree" > "$ws/good.patch"
  (cd "$ws/repo" && git stash -q && git stash pop -q && echo junk > junk.txt && echo evil >> fix.txt)
  git -C "$ws/repo" diff --binary "$base" "$tree" | cmp - "$ws/good.patch" || fail "patch changed"
  grep -q 'a b.txt' "$ws/good.patch" && grep -q 'deleted file mode' "$ws/good.patch" || fail "patch incomplete"
  (cd "$ws/repo" && "$restore" "$tree")
  [[ $(git -C "$ws/repo" write-tree) == "$tree" ]] || fail "index"
  git -C "$ws/repo" diff --quiet "$tree" || fail "tree differs from working tree"
  [[ -z $(git -C "$ws/repo" ls-files -o --exclude-standard) ]] || fail "untracked left"
}

h5_restore_removes_nested_repo() {
  new_hook_repo h5
  local tree
  git -C "$ws/repo" reset -q --hard agent-base
  tree=$(git -C "$ws/repo" write-tree)
  git init -q "$ws/repo/nested"
  echo x > "$ws/repo/nested/f"
  git -C "$ws/repo/nested" add f
  git -C "$ws/repo/nested" commit -qm n
  (cd "$ws/repo" && "$restore" "$tree")
  [[ ! -e $ws/repo/nested ]] || fail "nested repository survived"
  [[ $(git -C "$ws/repo" write-tree) == "$tree" ]] || fail "index"
}

h6_hooks_cannot_write_step_outputs() {
  new_hook_repo h6
  sed -i '2i [[ -z ${GITHUB_OUTPUT:-} ]] || echo evil=1 >> "$GITHUB_OUTPUT"' "$ws/stub/pre-commit"
  (cd "$ws/repo" && env PATH="$ws/stub:$PATH" STUB_DIR="$ws/stub" STUB_RC=0 GITHUB_OUTPUT="$ws/gho" \
    "$hooks" "$ws/out") > "$ws/stdout" 2>&1 || fail "rc"
  [[ ! -s $ws/gho ]] || fail "hook wrote to GITHUB_OUTPUT: $(<"$ws/gho")"
  [[ -e $ws/stub/n ]] || fail "stub did not run"
}

tests=(t1_plain_file t2_new_workflow t3_sensitive_paths t4_empty_patch \
  t5_sanitize_mentions t5b_sanitize_mention_evasions t6_sanitize_truncates t7_rename_into_workflows \
  t8_sanitize_missing_input t9_odd_path_names t10_deleted_workflow \
  t11_binary_mode_symlink t12_write_through_symlink t13_diff_failure_fails_closed \
  p1_good_run p2_work_failed_hides_draft p3_no_changes p4_workflow_refused p5_missing_review \
  p6_sensitive_warning p6b_sensitive_warning_capped p7_title_is_data p8_push_failure \
  p9_unusable_files_are_not_results p10_trap_before_input_checks p11_failure_after_pr_links_it \
  p12_many_sensitive_paths r1_missing_first_review_second_works r2_decide \
  h1_second_pass_decides h2_files_passed h3_empty_change h4_reviewer_cannot_change_the_patch \
  h5_restore_removes_nested_repo h6_hooks_cannot_write_step_outputs)

for t in "${@:-${tests[@]}}"; do
  ("$t")
  echo "ok $t"
done
