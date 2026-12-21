# CLAUDE.md — mariadb-operator

Galera HA cluster (3 replicas) with inline MaxScale (2 replicas). Namespace: `mariadb`.
Operator namespace: `mariadb-operator`.

## ArgoCD Applications

| Application               | Wave | Chart                   | Purpose                                          |
| ------------------------- | ---- | ----------------------- | ------------------------------------------------ |
| `mariadb-operator-crds`   | 0    | `mariadb-operator-crds` | CRDs only — must land before the operator starts |
| `mariadb-operator`        | 1    | `mariadb-operator`      | Controller, webhook, cert-controller             |
| `mariadb-operator-config` | 2    | (git path)              | MariaDB CR, Backup CR, SopsSecrets               |

**Why the separate CRD chart?** Starting with v25.x, mariadb-operator ships CRDs in a standalone
`mariadb-operator-crds` chart. The operator chart itself contains no CRDs. If only the operator
chart is installed, the controller crashes on startup because `k8s.mariadb.com/v1alpha1` does not
exist in the API server yet. Wave 0 ensures CRDs are registered before the wave-1 operator pod
starts.

## Upgrades

**Images are pinned in git.** `spec.image` on the `MariaDB` and `MaxScale` CRs must stay set. Left
out, the operator's webhook writes its default once at creation and nothing ever bumps it: the
server sat on 11.8.5 and MaxScale on 23.08.5 from June to November 2026, invisible to Renovate.
Pinned, Renovate auto-merges their minor and patch updates, and each merge rolls the pods.

**The data plane follows the operator.** Both charts float on `26.x`, so ArgoCD installs every 26.x
release without a PR. `updateStrategy.autoUpdateDataPlane: true` keeps the Galera pods' `init` and
`agent` containers on the operator's version, so every operator release also rolls the Galera pods
(replicas first, primary last). Without the flag they stayed on 26.3.0 while the operator reached
26.10.2, although the 26.10.0 upgrade guide required the update. Upstream's guides
(`docs/releases/UPGRADE_<version>.md` in `mariadb-operator/mariadb-operator`) can demand other
steps that an unattended upgrade skips; read them first when the operator misbehaves after one.

**Major server versions are manual.** Renovate opens them on `renovate/mariadb-cluster-*` branches,
kept apart from the demo app's `mariadb` client image by a `packageRule`. Merge one after checking
the last nightly backup: a migrated system schema does not go back, only a restore does.

**Only LTS lines are proposed.** From 12.3 on, the `.3` release of each major is its LTS and its
last release, supported for three years; x.0 to x.2 are rolling releases, supported only until the
next one (13.0 was EOL after three months). A `packageRule` with `allowedVersions` therefore admits
only `11.8` and `<major>.3` versions, for the server and the demo client alike, and Renovate
autocloses an open PR for anything else. Never close a major PR by hand to skip a rolling release:
Renovate then ignores every later version of that major, its LTS included. If MariaDB changes the
numbering, the rule falls silent instead of proposing a wrong version, so check the release model
when May passes without an LTS PR.

**`updateStrategy.mariadbAutoUpgradeEnabled: true` stays set.** The image then runs
`mariadb-upgrade` on every pod start, which migrates the system schema after a major bump and does
nothing otherwise. Without it, queries on the migrated system tables fail after a major, logical
backups included.

## Placement

Every Galera member and every MaxScale pod runs on a node of its own (required pod
anti-affinity). Without it, a drain on 2026-11-27 left two Galera members, the primary among them,
on one node, where a hard crash would have cost Galera its quorum. MaxScale uses its own rule
rather than `antiAffinityEnabled`, which would also keep it off the MariaDB nodes and need five.

With three nodes for three members, a Galera member evicted by a drain has nowhere to go: it stays
`Pending` until its node is uncordoned, and Galera runs on two members meanwhile. The PDB
(`minAvailable: 50%`) then blocks the next eviction, so a second drain waits. Drain one node at a
time and let the member rejoin (`Synced`, cluster size 3) before the next.

## Server settings (`myCnf`)

Any change inside `myCnf`, comments included, rolls the three Galera pods one at a time. That is
no reason to hold a change back: the other two members keep serving, which is what the cluster is
for.

- **`innodb_buffer_pool_size=1G`** (default 128 MiB). The Galera pods have no requests or limits,
  so the pool comes out of node memory.
- **`innodb_log_file_size=256M`** (default 96 MiB): a client's setup check warns below 128 MB.
  On 2026-12-20 each node wrote about 7.5 MB of redo an hour on a quiet afternoon, so the
  default was far from full; the raise is headroom for write bursts and costs about 1 GiB of disk
  in total (three nodes, two Piraeus copies each). MariaDB can resize it live (`SET GLOBAL`), but
  the line in git rolls the pods anyway.

## Backup retention

`mariadb-nightly` (a mariadb-operator `Backup`) dumps every database at 02:00 UTC into a B2
bucket, one gzip-compressed `backup.<time>.sql.gz` per night (`compression: gzip`, since late
December 2026). Before that the dumps were uncompressed `backup.<time>.sql`, about 550 MiB each;
they age out within 30 days. Restores read the algorithm from the file name, so both kinds
restore. `maxRetention: 720h` makes the operator delete dumps older than 30 days after each run, **but
through B2's S3 API, which only hides a file**: the old version stays in the bucket and stays
billed. On 2026-12-20 the bucket held 30 current dumps (1.69 GiB) and 156 hidden ones back to June
(2.53 GiB).

**The CronJob `mariadb-backup-cleanup`** (Sundays 05:00 Berlin time) deletes them explicitly:
`files/mariadb-backup-cleanup.sh` runs `rclone cleanup` over B2's native API, which removes every
non-current version for good.

- **It checks its own result:** it logs counts and bytes before and after, and fails if a current
  dump disappeared, if any non-current version is left, or if it finds no current dump at all.
  A failing rclone call is logged with its command line and exit code. A failure raises `KubeJobFailed`.
- **Logs are JSON, one object per line** (`time`, `level`, `msg`, numbers as fields), rclone's
  own lines too (`--use-json-log`). The bucket name shows as `<bucket>` everywhere. In Loki, the
  freed space per run: `{namespace="mariadb", container="cleanup"} | json | msg="after" | unwrap freed_bytes`.
- **It never touches a current file:** every dump has a unique name, so a current file has no older
  version.
- **Inputs:** the bucket and prefix come from the Secret `mariadb-backup-cleanup` (key `B2_PATH`,
  `bucket/prefix`); bucket names are treated as secret (user, 2026-12-20). The B2 key is
  `mariadb-backup-b2`'s; a B2 key works for both APIs. The `Backup` CR's `bucket` field takes no
  Secret reference, so that file still names the bucket.
- **Image:** the script is POSIX `sh` and runs in the rclone image's busybox shell; the tests
  run there as well, and where `jq` exists they also check that every output line is JSON.
- **Test it** with `sh files/mariadb-backup-cleanup.test.sh` (a stub rclone, no network). Against
  the real bucket, counting only (`DRY_RUN=1`), then delete the Job:

  ```bash
  kubectl -n mariadb create job cleanup-dry --from=cronjob/mariadb-backup-cleanup --dry-run=client -o json \
    | jq '.spec.template.spec.containers[0].env += [{"name":"DRY_RUN","value":"1"}]' | kubectl apply -f -
  ```

- **Why not a bucket lifecycle rule** ("Keep only the last version"): it would do the same
  implicitly and outside git; the explicit job is the choice (user, 2026-12-20). The namespace has no
  egress policies, so the job reaches B2 as it is.

## Slow query log

Since 2026-12-20 every member records statements that take more than 1 s (`long_query_time=1`)
in the CSV table `mysql.slow_log` (`log_output=TABLE`), not in a file:

- **Why not a file:** it would grow on the 20Gi data volume with nothing to rotate it.
- **Why not stderr:** Loki would carry the query text, which can name files and people, to
  Grafana Cloud. The table keeps it in the cluster.
- **Per member:** Galera replicates InnoDB tables only, so each member holds its own slow log.
  Clients on MaxScale port 3307 send everything to the primary, so look there first.

```bash
for p in 0 1 2; do kubectl -n mariadb exec mariadb-cluster-$p -c mariadb -- sh -c 'mariadb -uroot -p"$MARIADB_ROOT_PASSWORD" -t -e "SELECT start_time, user_host, query_time, lock_time, rows_examined, rows_affected, db, LEFT(sql_text, 120) AS query FROM mysql.slow_log ORDER BY start_time DESC LIMIT 10"'; done
```

`TRUNCATE mysql.slow_log` empties it once a look is done.

**Reading a row.** The table cannot say why a statement was slow: MariaDB does not support
`log_slow_verbosity` (plan, `EXPLAIN`, engine statistics) with `log_output=TABLE`.

- **Who sent it:** `user_host` names the database user, and every application has its own. The
  host is a MaxScale pod for all of them. The application's own log around `start_time` shows the
  request.
- **A plan problem:** `rows_examined` is far above the rows the statement returned or changed.
  `EXPLAIN` it.
- **A stall:** it examined a handful of rows, such as an update of one row by its primary key.
  Then the member waited, and two counters of its `mariadb` container say for what. Each counts
  the seconds in which a task of the container waited:

  ```promql
  increase(container_pressure_io_waiting_seconds_total{namespace="mariadb", container="mariadb"}[2m])
  increase(container_pressure_cpu_waiting_seconds_total{namespace="mariadb", container="mariadb"}[2m])
  ```

  | Spike when the statement ran   | The member waited for                                                           |
  | ------------------------------ | ------------------------------------------------------------------------------- |
  | I/O wait, about the query time | storage: the redo log's fsync on the DRBD volume (local NVMe or peer, not told) |
  | CPU wait                       | CPU: the Galera pods have no requests, so they are `BestEffort`                 |
  | neither                        | something else; Galera's replication between the members is what is left        |

  For scale: in a quiet minute of 2026-12-21 the primary gained 0.08 s of I/O wait (50 fsyncs at
  1.5 ms) and 0.05 s of CPU wait. Two more causes show in `SHOW GLOBAL STATUS`, counted since the
  member's start: `wsrep_flow_control_paused_ns` (Galera throttled the member) and
  `Innodb_row_lock_time_max` (the longest wait for a row lock, in ms).

The counters exist because of 2026-12-21: an update of one row took 1.1 s, flow control and row
locks were ruled out, and no metric kept then could tell storage from CPU. Only these containers
keep them (`grafana-alloy/CLAUDE.md`, "Keep-lists").

**Alerting.** The operator runs a mysqld-exporter (`metrics` in the MariaDB CR) that reads the
`Slow_queries` counter of each member. Its own ServiceMonitor is off because it can't drop series
(several hundred per member); `config/servicemonitor-mariadb-cluster.yaml` scrapes the three
members instead and keeps only `mysql_up` and `mysql_global_status_slow_queries`. Two rules in
`grafana-alloy/cluster-rules/prometheusrule-mariadb.yaml`:

- `MariaDBSlowQueries`: a member counted slow queries in the last 30 minutes. It stays quiet
  while a `mariadb-nightly-*` Job ran in the last 35 minutes: the nightly dump's full-table
  `SELECT`s take several seconds and land in the table every night. Read them with the rest; a dump
  shorter than one scrape interval can still slip through and fire it. A one-off dump (a `Backup`
  without schedule) fires it too; whoever started it knows why. Only the nightly Job counts: the
  hourly `mariadb-slow-log-count` Job runs in the same namespace and would mute the alert for 35
  minutes whenever a scrape caught it.
- `MariaDBMetricsAbsent`: no member reported for 15 minutes, so the first rule is blind.

**Reminder to empty it.** The exporter can't count the table's rows: for a CSV table
`information_schema` reports `TABLE_ROWS` 2 and `DATA_LENGTH` 0 whatever it holds (tested with
11.8.10, empty, after 1 and 5 slow queries, after `TRUNCATE`). So the CronJob
`mariadb-slow-log-count` runs `SELECT COUNT(*)` on each member hourly at :47 and logs one JSON line
per member, counts only, as the exporter's user (`mariadb-cluster-metrics`, Secret
`mariadb-cluster-metrics-password`, both named in the CR for it). Two LogQL rules in
`grafana-alloy/cluster-rules/prometheusrule-mariadb-logs.yaml`:

- `MariaDBSlowLogNotEmptied`: every count of the last 7 days found rows on a member. Emptying the
  table clears it with the next count. The nightly dump's rows alone would trigger it a week after
  the last `TRUNCATE`: that is the reminder working.
- `MariaDBSlowLogCountMissing`: no count line for 3 hours (plus 1 h `for`), so the first is blind.

`files/mariadb-slow-log-count.test.sh` tests the script against a stub client.

The exporter logs in as `mariadb-cluster-metrics`, a `User` and `Grant` the operator creates with
a generated password, and reaches the members through the baseline's same-namespace rule. Alloy
reaches it through `network-policies/mariadb/networkpolicy-allow-alloy-metrics.yaml`.

## Volumes and the default StorageClass

The data volumes (`storage-mariadb-cluster-*`) name `piraeus-replicated` in the MariaDB CR and
were patched to `Retain` on 2026-12-19. The Galera config volumes (`galera-mariadb-cluster-*`,
`galera.config.volumeClaimTemplate`) and MaxScale's (`storage-mariadb-cluster-maxscale-*`,
`config.volumeClaimTemplate` in the MaxScale CR) name no class, keep `Delete`, and hold only what
the operator writes. **Known regression:** if the operator ever recreates one of them, it gets the
default class, now `Retain`, and its old volume stays `Released` until cleaned up
(`piraeus/CLAUDE.md`). Naming `piraeus-replicated-no-retain` in those templates would change a
StatefulSet's immutable volume templates, so they stay as they are.

## Stale status after node drains

When a node drain evicts a Galera member, the `MariaDB` CR can stay at `Ready=False`
(`StatefulSetNotReady`) after the member has rejoined. The `MaxScale` CR may also keep listing that
server as `Down`. This was observed twice with operator 26.10.1 during the Talos rollout of
2026-10-18, and it persisted for hours. The database itself was healthy every time.

Before acting on that status, check Galera directly:

```bash
kubectl exec -n mariadb mariadb-cluster-0 -c mariadb -- sh -c \
  'mariadb -uroot -p"$MARIADB_ROOT_PASSWORD" -e "SHOW STATUS LIKE \"wsrep_%\"" | grep -E "cluster_size|local_state_comment|cluster_status"'
```

If every member reports `Synced`, cluster size 3 and `Primary`, delete the `mariadb-operator` pod.
The new pod recomputes both statuses within seconds. Do this before draining another node, so
the operator never handles Galera recovery from a stale view.

## Database provisioning (native MariaDB CRDs)

Applications request MariaDB databases by deploying three CRs in their own namespace.
All three reference `mariadb-cluster` in the `mariadb` namespace via `spec.mariaDbRef.namespace`.

**1. Create the schema (`Database` CR):**

```yaml
---
apiVersion: k8s.mariadb.com/v1alpha1
kind: Database
metadata:
  name: my-app
  namespace: my-app-namespace
spec:
  mariaDbRef:
    name: mariadb-cluster
    namespace: mariadb
  characterSet: utf8mb4
  collate: utf8mb4_unicode_ci
```

**2. Create the user (`User` CR):**

The password Secret must already exist before applying this CR — the operator does not generate it (unlike `MariaDB.spec.rootPasswordSecretKeyRef`). Provide it via a `SopsSecret` labeled `k8s.mariadb.com/watch: ""` so the operator detects password rotations.

```yaml
---
apiVersion: k8s.mariadb.com/v1alpha1
kind: User
metadata:
  name: my-app
  namespace: my-app-namespace
spec:
  mariaDbRef:
    name: mariadb-cluster
    namespace: mariadb
  passwordSecretKeyRef:
    name: my-app-mariadb-user
    key: password
```

**3. Grant privileges (`Grant` CR):**

```yaml
---
apiVersion: k8s.mariadb.com/v1alpha1
kind: Grant
metadata:
  name: my-app
  namespace: my-app-namespace
spec:
  mariaDbRef:
    name: mariadb-cluster
    namespace: mariadb
  privileges:
    - SELECT
    - INSERT
    - UPDATE
    - DELETE
    - CREATE
    - DROP
    - INDEX
    - ALTER
  database: my-app
  table: "*"
  username: my-app
```

The application connects to MaxScale at `mariadb-cluster-maxscale.mariadb.svc.cluster.local.:3306`
using the credentials from the `my-app-mariadb-user` Secret.

### Master-only route (port 3307)

MaxScale has two listeners:

| Port | Service               | Router                                       | Queries go to                                  |
| ---- | --------------------- | -------------------------------------------- | ---------------------------------------------- |
| 3306 | `rw-router`           | `readwritesplit`                             | writes to the master, most reads to the others |
| 3307 | `rconn-master-router` | `readconnroute` with `router_options=master` | the master only                                |

Use 3307 for an app that reads its own writes at once. On 3306 such a read can reach a node that
has not applied the write yet (`wsrep_sync_wait=0`), and the app sees the old row. `causal_reads`,
MaxScale's usual answer, does not support Galera in 23.08.

The price: when the master changes, sessions on 3307 end instead of moving. Apps that connect per
request, such as PHP ones, do not notice. All their reads also land on one node.

A client needs the namespace label `netpol.wieseschwarm/mariadb-client: "true"` as for 3306, and its
egress policy must name port 3307. A `User` gets 10 connections unless `maxUserConnections` says
otherwise; an app with many workers needs more.
