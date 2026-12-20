#!/bin/sh
# Deletes the non-current versions of the MariaDB dumps on B2 for good and checks the result.
# mariadb-nightly's maxRetention deletes through B2's S3 API, which only hides a file; the hidden
# version stays and stays billed. rclone's native B2 backend removes every non-current version.
#
# Environment: B2_PATH (bucket/prefix), RCLONE_CONFIG_B2_ACCOUNT, RCLONE_CONFIG_B2_KEY,
# RCLONE (path to the rclone binary, default "rclone"), DRY_RUN=1 (count only, delete nothing).
# Output: one JSON object per line (time, level, msg, numbers as fields), rclone's lines too.
# The bucket name is secret: it is replaced by <bucket> in everything this script prints.
set -eu

json_escape() { printf '%s' "$1" | tr '\t\n' '  ' | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g'; }
# log LEVEL MESSAGE [FIELD...]; a field is a ready "key":number pair, see num.
log() {
  level=$1 msg=$2
  shift 2
  fields=""
  for f in "$@"; do fields="${fields},${f}"; done
  printf '{"time":"%s","level":"%s","msg":"%s"%s}\n' \
    "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$level" "$(json_escape "$msg")" "$fields"
}
num() { printf '"%s":%s' "$1" "$2"; }
fail() {
  log error "$1" >&2
  exit 1
}

[ -n "${B2_PATH:-}" ] || fail "B2_PATH (bucket/prefix) is not set"
[ -n "${RCLONE_CONFIG_B2_ACCOUNT:-}" ] || fail "RCLONE_CONFIG_B2_ACCOUNT is not set"
[ -n "${RCLONE_CONFIG_B2_KEY:-}" ] || fail "RCLONE_CONFIG_B2_KEY is not set"
export RCLONE_CONFIG_B2_TYPE=b2
# The remote comes from the environment; /dev/null keeps rclone's config in memory, so it stops
# logging that it found no config file.
export RCLONE_CONFIG=/dev/null
rclone=${RCLONE:-rclone}
remote="b2:${B2_PATH}"
bucket=${B2_PATH%%/*}
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

mask() { sed "s|${bucket}|<bucket>|g"; }
# run rclone ARGS...: passes rclone's JSON log through with the bucket masked, and names a
# failing call with its exit code.
run() {
  rc=0
  sub=$1
  shift
  "$rclone" "$sub" --use-json-log "$@" 2>"$tmp/stderr" || rc=$?
  mask <"$tmp/stderr" >&2
  [ "$rc" = 0 ] || fail "$(printf '"rclone %s %s" exited with %s' "$sub" "$*" "$rc" | mask)"
}

count() {
  run lsf --log-level ERROR "$@" "$remote" >"$tmp/list"
  grep -c . "$tmp/list" || true
}
bytes() {
  run size --json --log-level ERROR "$@" "$remote" >"$tmp/size"
  b=$(sed -n 's/.*"bytes":\([0-9][0-9]*\).*/\1/p' "$tmp/size")
  [ -n "$b" ] || fail "unexpected rclone size output: $(mask <"$tmp/size")"
  echo "$b"
}

current_before=$(count)
all_before=$(count --b2-versions)
bytes_before=$(bytes --b2-versions)
log info before "$(num current "$current_before")" \
  "$(num noncurrent $((all_before - current_before)))" "$(num bytes "$bytes_before")"
[ "$current_before" -gt 0 ] || fail "no current dumps found under the path; refusing to clean up"
if [ "${DRY_RUN:-0}" = 1 ]; then
  log info "dry run, nothing deleted" "$(num noncurrent $((all_before - current_before)))"
  exit 0
fi

run cleanup --log-level INFO "$remote"

current_after=$(count)
all_after=$(count --b2-versions)
bytes_after=$(bytes --b2-versions)
log info after "$(num current "$current_after")" "$(num noncurrent $((all_after - current_after)))" \
  "$(num bytes "$bytes_after")" "$(num freed_bytes $((bytes_before - bytes_after)))"

[ "$current_after" = "$current_before" ] || fail "current dumps changed from ${current_before} to ${current_after}"
[ "$all_after" = "$current_after" ] || fail "$((all_after - current_after)) non-current version(s) left"
