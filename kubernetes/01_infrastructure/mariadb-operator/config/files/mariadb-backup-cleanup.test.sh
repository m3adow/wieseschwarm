#!/bin/sh
# Tests mariadb-backup-cleanup.sh against a stub rclone. Run: sh mariadb-backup-cleanup.test.sh
# Runs in the rclone image (busybox sh) as well as locally; where jq exists, every output line
# must also parse as JSON.
set -u
here=$(cd "$(dirname "$0")" && pwd)
script="$here/mariadb-backup-cleanup.sh"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

# Stub: STATE/current and STATE/old hold one name per line; MODE picks what cleanup does.
cat >"$work/rclone" <<'STUB'
#!/bin/sh
versions=0
json=0
for a in "$@"; do
  [ "$a" = --b2-versions ] && versions=1
  [ "$a" = --use-json-log ] && json=1
done
# Like rclone, complain when there is no config file to read.
if [ "${RCLONE_CONFIG:-}" != /dev/null ]; then
  echo '{"level":"notice","msg":"Config file \"/tmp/.rclone.conf\" not found - using defaults","source":"stub","time":"2026-12-20T00:00:00Z"}' >&2
fi
list() {
  cat "$STATE/current"
  if [ "$versions" = 1 ]; then cat "$STATE/old"; fi
}
case $1 in
  lsf) list ;;
  size)
    n=$(list | grep -c .)
    echo "{\"count\":$n,\"bytes\":$((n * 1000)),\"sizeless\":0}"
    ;;
  cleanup)
    case $MODE in
      ok)
        : >"$STATE/old"
        if [ "$json" = 1 ]; then
          echo '{"level":"info","msg":"B2 bucket testbucket path prefix: cleaned up","source":"stub","time":"2026-12-20T00:00:00Z"}' >&2
        fi
        ;;
      partial) head -1 "$STATE/old" >"$STATE/old.new" && mv "$STATE/old.new" "$STATE/old" ;;
      eats) : >"$STATE/old" && head -1 "$STATE/current" >"$STATE/c" && mv "$STATE/c" "$STATE/current" ;;
      fails)
        if [ "$json" = 1 ]; then
          echo '{"level":"error","msg":"B2 bucket testbucket path prefix: 401 \"unauthorized\"","source":"stub","time":"2026-12-20T00:00:00Z"}' >&2
        else
          echo 'B2 bucket testbucket path prefix: 401 "unauthorized"' >&2
        fi
        exit 7
        ;;
    esac
    ;;
esac
STUB
chmod +x "$work/rclone"

pass=0
failed=0
if command -v jq >/dev/null 2>&1; then has_jq=1; else has_jq=0 && echo "jq not found: JSON validity not checked"; fi
# name, mode, expected exit (0 or 1 for "nonzero"), expected text; the bucket name and rclone's
# config-file notice must never show
run() {
  name=$1 mode=$2 want=$3 text=$4
  mkdir -p "$work/$name"
  printf 'a\nb\n' >"$work/$name/current"
  printf 'x\ny\nz\n' >"$work/$name/old"
  out=$(STATE="$work/$name" MODE=$mode RCLONE="$work/rclone" B2_PATH=${B2_PATH-testbucket/prefix} \
    RCLONE_CONFIG_B2_ACCOUNT=id RCLONE_CONFIG_B2_KEY=key sh "$script" 2>&1)
  rc=$?
  exit_ok=0
  if [ "$want" = 0 ]; then [ "$rc" = 0 ] && exit_ok=1; else [ "$rc" != 0 ] && exit_ok=1; fi
  case $out in *"$text"*) text_ok=1 ;; *) text_ok=0 ;; esac
  case $out in *testbucket* | *"Config file"*) text_ok=0 ;; esac
  json_ok=1
  if [ "$has_jq" = 1 ] && ! printf '%s\n' "$out" | jq -e . >/dev/null 2>&1; then json_ok=0; fi
  if [ "$exit_ok" = 1 ] && [ "$text_ok" = 1 ] && [ "$json_ok" = 1 ]; then
    pass=$((pass + 1))
    echo "ok   $name"
  else
    failed=$((failed + 1))
    echo "FAIL $name (exit $rc, wanted exit $want, text '$text', json_ok $json_ok)"
    printf '%s\n' "$out" | sed 's/^/     /'
  fi
}
run removes-hidden ok 0 '"msg":"after","current":2,"noncurrent":0,"bytes":2000,"freed_bytes":3000}'
run hidden-left partial 1 '"level":"error","msg":"1 non-current version(s) left"'
run current-lost eats 1 '"level":"error","msg":"current dumps changed from 2 to 1"'
run rclone-fails fails 1 'exited with 7"'
B2_PATH='' run no-path ok 1 '"level":"error","msg":"B2_PATH (bucket/prefix) is not set"'
DRY_RUN=1 run dry-run ok 0 '"msg":"dry run, nothing deleted","noncurrent":3}'
if [ "$(grep -c . "$work/dry-run/old")" = 3 ]; then
  pass=$((pass + 1))
  echo "ok   dry-run left the old versions"
else
  failed=$((failed + 1))
  echo "FAIL dry-run deleted something"
fi
echo "$pass passed, $failed failed"
[ "$failed" = 0 ]
