# CLAUDE.md — mariadb-operator

Galera HA cluster (3 replicas) with inline MaxScale (2 replicas). Namespace: `mariadb`.
Operator namespace: `mariadb-operator`.

## ArgoCD Applications

| Application               | Wave | Chart                   | Purpose                                          |
| ------------------------- | ---- | ----------------------- | ------------------------------------------------ |
| `mariadb-operator-crds`   | -4   | `mariadb-operator-crds` | CRDs only — must land before the operator starts |
| `mariadb-operator`        | -3   | `mariadb-operator`      | Controller, webhook, cert-controller             |
| `mariadb-operator-config` | -2   | (git path)              | MariaDB CR, Backup CR, SopsSecrets               |

**Why the separate CRD chart?** Starting with v25.x, mariadb-operator ships CRDs in a standalone
`mariadb-operator-crds` chart. The operator chart itself contains no CRDs. If only the operator
chart is installed, the controller crashes on startup because `k8s.mariadb.com/v1alpha1` does not
exist in the API server yet. Wave -4 ensures CRDs are registered before the wave -3 operator pod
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

Each member is also pinned by its volumes: they are `piraeus-local`, one copy on the member's node,
and the pod runs only there (see "Volumes"). A member whose node fails stays down until its node is
back, as before: its pod stays bound to that node.
A member whose drive dies needs new volumes: "Replacing a member's volumes" below.

## Server settings (`myCnf`)

Any change inside `myCnf`, comments included, rolls the three Galera pods one at a time. That is
no reason to hold a change back: the other two members keep serving, which is what the cluster is
for.

- **`innodb_buffer_pool_size=1G`** (default 128 MiB). The members' memory request and limit are
  sized around it: raise them together ("Requests and limits").
- **`innodb_log_file_size=256M`** (default 96 MiB): a client's setup check warns below 128 MB.
  On 2026-12-20 each node wrote about 7.5 MB of redo an hour on a quiet afternoon, so the
  default was far from full; the raise is headroom for write bursts and costs about 0.5 GiB of
  disk in total (three members, one copy each). MariaDB can resize it live (`SET GLOBAL`), but
  the line in git rolls the pods anyway.

## Requests and limits

| Container                 | CPU request | Memory request | Memory limit |
| ------------------------- | ----------- | -------------- | ------------ |
| `mariadb` (each member)   | 250m        | 2Gi            | 4Gi          |
| `agent`, `init`           | 10m         | 32Mi           | 128Mi        |
| `maxscale` (each replica) | 25m         | 64Mi           | 256Mi        |

- **Why they exist:** until 2026-12-22 the pods had none and were `BestEffort`: the first to be
  killed when a node runs short of memory, the last in line for CPU, and invisible to the
  scheduler.
- **Where the numbers come from:** from 2026-12-20 10:00, when Grafana started keeping the
  series, to 2026-12-22, with the rebuild on local volumes in between, a member peaked at
  1.6 GiB (the 1 GiB buffer pool plus connections and Galera), MaxScale at 50 MiB, the agent at
  20 MiB. The request sits above the peak, so the kubelet does not pick a member first when it
  evicts. The limit leaves room for a state transfer and for large write sets, which every
  member applies at the same time: a limit that is too tight would kill all three together.
- **No CPU limit**, as everywhere (`kubernetes/CLAUDE.md`, "Resource requests and limits"), and no
  VPA on these pods.
- Check a week's peak against them with the right-sizing queries in `grafana-alloy/CLAUDE.md`.

## Startup probe

`startupProbe.failureThreshold: 30` in the MariaDB CR: the first check after 20 s, then 30 checks
10 s apart, about 5 minutes. The probe asks the agent's `/liveness`, which needs local SQL, and a
member that joins by a full state transfer (SST) answers none until the transfer ends. The default
of 3 failures kills it within 50 s. On local volumes an SST is how a member that lost its volumes
comes back: 1.8 GiB took about 40 s on 2026-12-21. Changing the probe rolls the pods.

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

  | Spike when the statement ran   | The member waited for                                                                                                   |
  | ------------------------------ | ----------------------------------------------------------------------------------------------------------------------- |
  | I/O wait, about the query time | storage: the redo log's fsync on the member's own NVMe, in the thin pool it shares with every other volume of that node |
  | CPU wait                       | CPU: other pods kept the node's cores busy; a member's request of 250m is its share then                                |
  | neither                        | something else; Galera's replication between the members is what is left                                                |

  For scale, on DRBD before the move to local volumes: in a quiet minute of 2026-12-21 the primary
  gained 0.08 s of I/O wait (50 fsyncs at 1.5 ms) and 0.05 s of CPU wait. On `piraeus-local` right
  after the move: 1.0 ms per fsync (14 fsyncs in two quiet minutes). Two more causes show in `SHOW GLOBAL STATUS`, counted since the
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

- `MariaDBSlowQueries`: a member counted 3 or more slow queries in the last 30 minutes. The rule
  says `> 2.5` because `increase` extrapolates: 2 read as 2.07, 3 as 3.10. It fires 2 minutes
  after the first evaluation that sees them (`for`). One or two in half an hour raise nothing
  (user, 2026-12-27): so far those were single commits that waited for the member's NVMe
  ("Volumes"), one to three a day. They stay in the table, and the weekly reminder below leads to
  them. The price: a slow statement that runs only once or twice per half hour stays silent too.

  It stays quiet for 35 minutes after a `mariadb-nightly-*` Job started, and while one runs: the
  nightly dump's full-table `SELECT`s take over a second each and land in the table every night.
  Read them with the rest. A one-off dump (a `Backup` without schedule) fires it while three of
  its `SELECT`s take over a second, as they do now; whoever started it knows why. Only the nightly
  Job counts: the hourly `mariadb-slow-log-count` Job runs in the same namespace and would mute
  the alert for 35 minutes whenever a scrape caught it.

  **Why the start time, not only `kube_job_status_active`:** the dump runs about 23 s, and
  kube-state-metrics is scraped once a minute at a second fixed per pod. From 2026-12-24 on, that
  second was :27, after the dump had ended, so the Job never showed active and the alert fired at
  02:01 UTC. `kube_job_status_start_time` stays as long as the Job object does. It appears only
  with the first scrape after the Job starts, though, and the ruler can evaluate before that: hence
  the 2 minutes of `for`.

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

## Volumes

Since 2026-12-21 the data volumes (`storage-mariadb-cluster-*`, 20Gi) and the Galera config
volumes (`galera-mariadb-cluster-*`, 100Mi) are `piraeus-local`: one thin volume on the member's
node, no DRBD (`piraeus/CLAUDE.md`, "StorageClass"). Galera keeps three copies of the database
itself; DRBD added a second disk and the network to every commit. On node 2, 500 synced 4k
writes took 2.2 to 2.6 ms each on `piraeus-local` and 5.9 ms on `piraeus-replicated-no-retain`
(the same DRBD path as `piraeus-replicated`).

**The commit stalls did not stop with the move.** Those of 2026-12-21 were storage waits on the
DRBD path (slow-query log above). From 2026-12-25 to 2026-12-27 the primary still logged six
writes of 1.0 to 1.7 s outside the dump, each one row or a `COMMIT`. The three of the last day
came with an I/O wait of about the query time and no CPU wait. Checked on 2026-12-27:

- **All three NVMe drives pause.** `/sys/block/nvme0n1/stat`, read every 0.1 s for 20 minutes on
  each node, showed pauses on every one, in which reads, writes and flushes stood still together:
  the longest took 0.93 s on node 2 (its drive was new on 2026-12-18), about 0.5 s on node 3 and
  0.2 s on node 1. The drives are one model with one firmware, so no single drive is to blame.
- **Not power saving:** an I/O after 2 to 10 s without any took 15 ms at most.
- **Not the whole node:** etcd on the primary's node, on its SATA disk, had no WAL fsync over
  0.5 s in the minutes of those three stalls.
- **Another member's pause reaches the primary too:** in the second node 2's drive paused for
  0.93 s, Galera's flow control held the primary for 0.77 s, while the primary's own container
  waited for neither I/O nor CPU. Such a stall is the "neither" row of the table under "Slow
  query log".

Two ways out are left: `innodb_flush_log_at_trx_commit=2`, at the cost of up to about 1 s of
commits if all three members crash at once, or drives with power-loss protection (untested here).
Neither is taken (user, 2026-12-27); `MariaDBSlowQueries` needs three slow queries in half an hour
instead.

MaxScale's volumes (`storage-mariadb-cluster-maxscale-*`) name no class and stay replicated: its
pods may move between nodes. Today they carry `Delete` (created before the default turned
`Retain`), so a volume goes with its claim. **Known regression:** one the operator creates anew
gets the default class, `Retain`, and its old volume then stays `Released` until cleaned up
(`piraeus/CLAUDE.md`).

**Both classes in the CR are immutable.** The operator's webhook refuses changes to
`spec.storage.storageClassName` and `spec.galera.config.volumeClaimTemplate`, so changing either
means "Rebuilding the cluster" below. Moving the volumes there cost a stop of 9 minutes.

### Checking for a split brain

After any Galera recovery (a full outage, a power cut, the rebuild's fallback) the members can come
up as two primary components. On 2026-12-21 a recovery left one member `Primary` alone and two
`Primary` together; the operator reported "Galera cluster is healthy" (`minClusterSize` is 1) and
MaxScale listed the lone member as `Synced`. Read every member:

```bash
for p in 0 1 2; do kubectl -n mariadb exec mariadb-cluster-$p -c mariadb -- sh -c 'mariadb -uroot -p"$MARIADB_ROOT_PASSWORD" -N -e "SELECT @@hostname, VARIABLE_NAME, VARIABLE_VALUE FROM information_schema.GLOBAL_STATUS WHERE VARIABLE_NAME IN (\"wsrep_cluster_conf_id\",\"wsrep_cluster_size\",\"wsrep_cluster_state_uuid\",\"wsrep_cluster_status\",\"wsrep_local_state_comment\") ORDER BY VARIABLE_NAME"'; done
```

Healthy: the same `wsrep_cluster_conf_id` and state UUID on all three, size 3, `Primary`,
`Synced`. A split shows different configuration IDs and sizes that add up to 3. Repair: make sure
the lone member no longer carries the operator's bootstrap setting (`ls /etc/mysql/mariadb.conf.d/`
in its `mariadb` container lists only `0-galera.cnf`; a member restarted with it still in place
aborts with "It may not be safe to bootstrap", and the operator removes it after its
`clusterBootstrapTimeout` of 10 minutes at the latest), then delete the pod of the smaller
component. It joins the larger one (rehearsal: by incremental transfer within seconds). Compare
the per-table checksums of the members afterwards (step 2 of "Rebuilding the cluster").

### Replacing a member's volumes

To start one member afresh, or after its drive was replaced (`piraeus/CLAUDE.md`, "Replacing a
storage drive"). Prefer a member that is not MaxScale's primary. Gate first: the other two members
`Synced` with cluster size 2 or 3 and the same `wsrep_cluster_conf_id` ("Checking for a split
brain"), and `GaleraConfigured=True` on the CR. Without that condition, member 0 on an empty volume
would bootstrap a cluster of its own.

```bash
kubectl -n mariadb delete pvc storage-mariadb-cluster-<N> galera-mariadb-cluster-<N> --wait=false
kubectl -n mariadb delete pod mariadb-cluster-<N>
```

The StatefulSet creates both claims again on `piraeus-local` and the pod with them; anti-affinity
leaves it the member's own node. It refills by SST: 1.8 GiB in about 40 s, `Ready` after about a
minute (rehearsed on 2026-12-21 on a throwaway cluster, one member started afresh with its drive
intact; a drive swap has not been rehearsed). Check that both claims are `Bound` to new volumes
without a deletion timestamp; if the pod came back on a claim that is still being deleted, delete
the pod again. Close with the split-brain check: size 3 and one configuration ID on all three. The
old volumes are `Retain` and turn `Released`: clean them up with the recipe in
`piraeus/CLAUDE.md`.

### Rebuilding the cluster

For a change of an immutable field. Done on 2026-12-21 to move to `piraeus-local`: 9 minutes
without clients; the database (about 1.7 GiB on each member's disk, an 85 MB gzipped dump)
restored in 2 minutes. Clients reach the database only through MaxScale. They lose it for the
window and reconnect by themselves (one restarted 5 times meanwhile), so check each application
afterwards.

**Not covered: restoring after losing all volumes.** The only dump then is the nightly one, which
carries the `mysql` schema and, without `--skip-no-autocommit`, restores each table as one
transaction (step 3). Restoring it into Galera is untested.

In order:

1. **Pause ArgoCD** for `mariadb-operator-config`
   (`argocd.argoproj.io/skip-reconcile=true`), then merge the manifest change. With the old CR
   present its sync would fail on the webhook.
2. **Cordon and freeze.** `spec.maintenance: {enabled: true, cordon: true}` on the `MaxScale` CR
   empties its Service's endpoints; `spec.maintenance: {enabled: true, readOnly: true}` on the
   `MariaDB` CR sets `read_only` on every member. Take per-table checksums on each member as the
   reference (`CHECKSUM TABLE … EXTENDED` over every table outside the system schemas: 235
   tables, 4 s per member). Check: the MaxScale Service has no endpoints, `SELECT
@@global.read_only` prints 1 on each member, and the three reference files are identical (they
   differ while a client still writes).
3. **Dump.** A one-off `Backup` with `databases` set to the application schemas and
   `args: [--skip-no-autocommit, --order-by-primary, --skip-dump-date]`, stored on a claim
   (`storage.persistentVolumeClaim`; the claim gets the `Backup`'s name). Without the first flag
   mariadb-dump 11.8 wraps each table in one transaction, which Galera replicates as one write
   set: in the rehearsal a 0.8 GB table became a 1.4 GB write set whose gcache page did not fit
   the drill's 4Gi volume, and two members crashed (production has 20Gi volumes and its largest
   table held about 150 MiB, but the risk grows with the data). The other two keep row order and
   header stable, so step 8 can compare the dumps byte for byte. Not the `mysql` schema: Galera
   replicates only InnoDB tables, and upstream documents that restored rows of
   `mysql.global_priv` reach one member only (assumed for the other non-InnoDB system tables).
   So, before the dump, check that the application schemas hold InnoDB tables only (a query on
   `information_schema.tables` with `engine <> 'InnoDB'` must return nothing), and save the
   account list (`SELECT CONCAT(User, '@', Host) FROM mysql.global_priv`): every account must
   come back from the image or a `User` object, and one made by hand would be lost. Routines and
   events are dumped (the operator passes `--events --routines`). The dump goes to a claim, not
   to B2: a database-only file next to the nightly dumps would be taken as the latest by a later
   restore. Check the file: the last line `-- Dump completed`, one `CREATE TABLE` per table, no
   `AUTOCOMMIT` or `COMMIT` lines. Also save the six data and config claims as JSON for the
   fallback, and run the nightly CronJob once by hand, for a full dump in B2.
4. **Delete the CR.** `kubectl -n mariadb delete mariadb mariadb-cluster --cascade=foreground --wait=false`,
   wait until no pod, StatefulSet or operator-owned `User` (`mariadb-cluster-mariadb-sys`,
   `mariadb-cluster-metrics`; MaxScale's four stay) is left, then delete the
   ClusterRoleBinding `mariadb-cluster-mariadb-<first 8 characters of the CR's UID>:auth-delegator`.
   The operator makes the namespaced CR the owner of that cluster-scoped binding; the garbage
   collector cannot resolve such an owner (`OwnerRefInvalidNamespace`), never deletes it, and a
   foreground deletion waits for it forever. Then delete the six claims. Data and config volumes
   are `Retain` (the config volumes only since this rebuild; before it they were `Delete` and went
   with their claims) and stay as the fallback.
5. **Create the CR** from git with `kubectl create`, never with `bootstrapFrom` in the manifest:
   the operator restores it whenever the `BackupRestored` condition is missing, so a later
   recreate of the CR would load the old dump over live data. Wait for three ready members and
   six `piraeus-local` claims, each member's two on one node (2 minutes on 2026-12-21).
6. **Bring the accounts back.** The `User`, `Grant` and `Database` objects keep their old `Ready`
   and are not applied to the new server by themselves (MaxScale shows `Auth Error`). Any
   annotation change makes the operator apply them within seconds:
   `kubectl annotate users.k8s.mariadb.com,grants.k8s.mariadb.com,databases.k8s.mariadb.com -A --all rebuild/touched=<time> --overwrite`.
   If MaxScale still shows `Auth Error` a minute later, restart the operator. Then diff the account
   list against the one saved in step 3: no line may differ.
7. **Restore** with a `Restore` whose `backupRef` names the `Backup` and whose own name differs
   from it: both create a Job named after themselves, and a `Restore` named like its `Backup`
   finds the finished dump Job and reports `Complete` without restoring anything. Check that the
   Job is owned by the `Restore`, and watch the members' restart counts: a restart means a write
   set too large (step 3), and is a stop.
8. **Prove it.** The checksums on all three new members equal the reference, and a second dump of
   the new cluster with the same options is byte-identical to the first once `AUTO_INCREMENT=`
   values are stripped.
9. **Lift the cordon** (`spec.maintenance: null` on the `MaxScale` CR; the new `MariaDB` CR comes
   from git without one), then resume ArgoCD with `argocd.argoproj.io/refresh=hard`.

Afterwards: delete the `Backup`, `Restore` and the dump's claims (a `Backup` does not own its
claim), and the old volumes once the new cluster has run a day. The hourly slow-log count Job
fails during the window; delete the failed Job. The new slow log fills at once: on 2026-12-21 with
four restore `INSERT`s of about 1 MB at 1.1 s and three full-table `SELECT`s of the second dump.
A rebuild also replaces the CA and certificates (MaxScale uses none) and drops
`mysql.maxscale_config`, MaxScale's table for syncing its configuration; in the rehearsal MaxScale
did not recreate it and logged nothing about it.

**Fallback**, until the cordon is lifted; afterwards clients write to the new cluster and going
back loses those writes. Rehearsed on 2026-12-21 with all six claims:

1. Delete the new CR as in step 4, with its own binding, and its six claims.
2. Remove `spec.claimRef.uid` and `spec.claimRef.resourceVersion` from the six old volumes; they
   turn `Available`.
3. Create the six claims again from the JSON saved in step 3, with name, namespace, the labels
   (`app.kubernetes.io/name: mariadb`, `app.kubernetes.io/instance: mariadb-cluster`,
   `pvc.k8s.mariadb.com/role`), access modes, size, class and `spec.volumeName`. The operator
   finds its data claims by those labels, and runs a recovery only when it finds them bound at
   creation; otherwise it initialises a new, empty cluster.
4. Create the old CR (the manifest before the change). Allow 15 minutes: in the rehearsal the
   first bootstrap failed and the operator retried after its 10-minute `clusterBootstrapTimeout`.
5. Check for a split brain (it happened in the rehearsal), compare the per-table checksums with
   the reference of step 2, lift the cordon, revert the manifest change with a PR, and resume
   ArgoCD only once the revert is merged.

If only the data volumes are left (config volumes that were `Delete`, as on 2026-12-21), create
only the three data claims: the init container rewrites the Galera config on every start.
Untested.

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

Better, use the per-member loop in "Checking for a split brain": one member's view cannot show a
split. If every member reports `Synced`, cluster size 3 and `Primary`, delete the
`mariadb-operator` pod.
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
