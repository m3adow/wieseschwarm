#!/bin/sh
# Tests mariadb-slow-log-count.sh against a stub client. Run: sh mariadb-slow-log-count.test.sh
set -u
here=$(cd "$(dirname "$0")" && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
fail=0

# Stub: answers with the count from ROWS_<index>, or fails for the member named in DOWN.
cat >"$work/mariadb" <<'STUB'
#!/bin/sh
for a in "$@"; do case $a in mariadb-cluster-*) host=$a ;; esac; done
i=${host#mariadb-cluster-}; i=${i%%.*}
if [ "${DOWN:-}" = "$i" ]; then
  echo "ERROR 2002 (HY000): Can't connect to server on \"$host\"" >&2
  exit 1
fi
eval "echo \${ROWS_$i:-0}"
STUB
chmod +x "$work/mariadb"

check() { # name expected-exit expected-output
  out=$(MARIADB="$work/mariadb" sh "$here/mariadb-slow-log-count.sh"); rc=$?
  if [ "$rc" != "$2" ] || [ "$out" != "$3" ]; then
    printf 'FAIL %s: exit %s, output:\n%s\n' "$1" "$rc" "$out"
    fail=1
  else
    echo "ok   $1"
  fi
  if command -v jq >/dev/null && ! printf '%s\n' "$out" | jq -e . >/dev/null; then
    echo "FAIL $1: output is not JSON"
    fail=1
  fi
}

export ROWS_0=0 ROWS_1=7 ROWS_2=0
check "counts every member" 0 '{"member":"mariadb-cluster-0","slow_log_rows":0}
{"member":"mariadb-cluster-1","slow_log_rows":7}
{"member":"mariadb-cluster-2","slow_log_rows":0}'

export DOWN=1
check "reports a member that is down, counts the others" 1 '{"member":"mariadb-cluster-0","slow_log_rows":0}
{"member":"mariadb-cluster-1","error":"ERROR 2002 (HY000): Can'"'"'t connect to server on  mariadb-cluster-1.mariadb-cluster-internal.mariadb.svc.cluster.local "}
{"member":"mariadb-cluster-2","slow_log_rows":0}'
unset DOWN

export ROWS_2="not a number"
check "rejects output that is not a count" 1 '{"member":"mariadb-cluster-0","slow_log_rows":0}
{"member":"mariadb-cluster-1","slow_log_rows":7}
{"member":"mariadb-cluster-2","error":"not a number"}'

exit "$fail"
