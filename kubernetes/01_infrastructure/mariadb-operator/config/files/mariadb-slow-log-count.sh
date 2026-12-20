#!/bin/sh
# Prints one JSON line per Galera member with the row count of its mysql.slow_log, for the LogQL
# rule MariaDBSlowLogNotEmptied. Counts only: the query text stays in the cluster.
# Environment: MYSQL_PWD (the exporter user's password), MARIADB (client binary, default mariadb).
# Exits 1 if any member could not be counted; the other members are still reported.
set -u
mariadb=${MARIADB:-mariadb}
failed=0
for i in 0 1 2; do
  member=mariadb-cluster-$i
  if out=$("$mariadb" --connect-timeout=10 -u mariadb-cluster-metrics -N -B \
    -h "$member.mariadb-cluster-internal.mariadb.svc.cluster.local" \
    -e 'SELECT COUNT(*) FROM mysql.slow_log' 2>&1) && [ -n "$out" ] && [ -z "$(printf '%s' "$out" | tr -d 0-9)" ]; then
    printf '{"member":"%s","slow_log_rows":%s}\n' "$member" "$out"
  else
    # Anything that could break the JSON line (quotes, backslashes, newlines) becomes a space.
    printf '{"member":"%s","error":"%s"}\n' "$member" "$(printf '%s' "$out" | tr -c "[:alnum:] ._:()'-" ' ')"
    failed=1
  fi
done
exit "$failed"
