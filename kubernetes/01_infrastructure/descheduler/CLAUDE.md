# CLAUDE.md

Helm chart Application at wave -2. Namespace: `kube-system`, the chart's default; no
NetworkPolicy files are needed there.

The scheduler places a pod once, when it is created. The descheduler evicts pods from full nodes
afterwards, so that the scheduler places them again. Here it runs as a CronJob at 00:05
(Europe/Berlin) with one plugin, `LowNodeUtilization`.

## What it does here

| Setting              | Value                                        | Why                                                                               |
| -------------------- | -------------------------------------------- | --------------------------------------------------------------------------------- |
| Measure              | memory **requests** per node, of allocatable | The scheduler's own numbers. Real use (`kubectl top`) is not looked at.           |
| Target node          | below 40 %                                   | Pods are meant to land here.                                                      |
| Source node          | above 60 %                                   | Pods are evicted here. Without a node on each side the run does nothing.          |
| Evictions per run    | at most 2                                    | A balanced state is reached over a few nights.                                    |
| Pod age              | at least 1 h                                 | Short Jobs and pods that just started are left alone.                             |
| `nodeFit`            | on                                           | A pod is evicted only if another node could take it (affinity, taints, requests). |
| Pods with a PVC      | never evicted                                | See "Pods with volumes".                                                          |
| Pods with `emptyDir` | evictable                                    | Nearly every pod has one; the content is lost, as on any restart.                 |
| Namespaces           | every infra namespace excluded               | Moving them gains little, and a restart of the ingress or of ArgoCD is noticed.   |
| Missed start         | skipped after an hour                        | `startingDeadlineSeconds`: evictions stay at night.                               |

Never evicted, whatever the policy says: DaemonSet pods, static pods, pods without a controller,
pods with a `system-*-critical` priority class, and pods whose PodDisruptionBudget an eviction
would violate.

**A new infra namespace goes into `evictableNamespaces.exclude`** in `files/values.yaml`. The
plugin accepts only an exclude list. A new app namespace is therefore covered without a change,
and a forgotten infra namespace is balanced like an app.

## Pods with volumes

A volume of class `piraeus-replicated` has two disk copies, but its PersistentVolume carries no
node affinity: the scheduler may put the pod on any node. On a node without a copy the pod reads
and writes over the network (DRBD diskless), which is what lets it start when the node with its
copy is gone. It also means an evicted pod can come back on a node without a copy for no reason,
so pods with a PVC are protected (`PodsWithPVC`). On 2026-12-22 two pods already ran that way.

Lifting the protection balances more. It costs a nightly restart for apps with one replica, and
data paths that cross the network.

What stays movable are the pods without a volume in the app namespaces. On 2026-12-22 a dry run
picked two of them on the node that had 75 % of its memory requested. The descheduler matters
most after node maintenance: the pods of a drained node pile up on the others and never move back
by themselves. Pods with volumes then stay where they landed.

## Version

Descheduler v0.N is built against Kubernetes 1.N and tested with the three latest minors (its
README, "Compatibility Matrix"). Renovate keeps the chart's `0.N.x` range on the latest minor;
keep Kubernetes within three minors of it.

## Look, try, pause

The last run, and what it evicted:

```bash
kubectl -n kube-system get cronjob descheduler
kubectl -n kube-system logs "$(kubectl -n kube-system get pods -o name | grep descheduler | tail -1)" \
  | grep -E 'classified|Evicted pod|Number of evictions'
```

What a run would do now, without evicting anything. A dry run works on a copy of the cluster's
state that is still empty in its first cycle, so it needs a second one:

```bash
kubectl -n kube-system create job descheduler-dry --from=cronjob/descheduler --dry-run=client -o json \
  | jq '.spec.template.spec.containers[0].args += ["--dry-run", "--descheduling-interval=20s"]' \
  | kubectl apply -f -
sleep 45
kubectl -n kube-system logs job/descheduler-dry | grep -E 'classified|Evicted pod in dry run'
kubectl -n kube-system delete job descheduler-dry
```

Delete the Job: with an interval it never ends.

Pause: `suspend: true` in `files/values.yaml`. ArgoCD's self-heal reverts a `kubectl patch`.
