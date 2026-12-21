# CLAUDE.md — Piraeus / LINSTOR

## Overview

Piraeus Datastore provides replicated block storage via DRBD + LVM_THIN. It is deployed as a
Helm-based ArgoCD Application (`application-piraeus.yaml`) with config resources applied in the
same wave (no separate config Application — all files are in this directory).

One class, `piraeus-local`, gives unreplicated local volumes from the same pool, without DRBD
(see "StorageClass").

## Storage pool layout

All three nodes contribute a pool named `pool1` (the name all three Piraeus StorageClasses
reference). All three share one disk layout and one `LinstorSatelliteConfiguration`.

| Node           | OS disk    | Storage disk   | Pool config                      |
| -------------- | ---------- | -------------- | -------------------------------- |
| wieseschwarm-1 | `/dev/sda` | `/dev/nvme0n1` | `storage-nodes` (label selector) |
| wieseschwarm-2 | `/dev/sda` | `/dev/nvme0n1` | `storage-nodes` (label selector) |
| wieseschwarm-3 | `/dev/sda` | `/dev/nvme0n1` | `storage-nodes` (label selector) |

wieseschwarm-2 used to be inverted (OS on its NVMe, pool on its SATA SSD) and had its own
hostname-selected config. It was moved to SATA because its firmware could not boot Talos from that
NVMe, a 256 GB Samsung. On 2026-12-18 the Samsung was replaced by a 2 TB Lexar NM620, the model
in nodes 1 and 3, so all three pools now have about 1.86 TiB. The volumes that existed then now
have their copies on nodes 1 and 3; new volumes get theirs on any two nodes.

See `talos/CLAUDE.local.md` for exact disk models and sizes.

## LinstorSatelliteConfiguration

`linstorsatelliteconfiguration-piraeus.yaml` contains two documents:

**`talos-loader-override`** (all nodes) — removes the upstream DRBD init containers
(`drbd-shutdown-guard`, `drbd-module-loader`) that are incompatible with Talos, and remaps the
LVM config host paths to Talos's non-standard locations (`/var/etc/lvm/…`).

**`storage-nodes`** (nodes with `node-role.kubernetes.io/storage: "true"`, i.e. all three; the
label is set by the Talos device-specific patches) — creates `pool1` as an LVM thin pool on
`/dev/nvme0n1`. The `source.hostDevices` field tells Piraeus to prepare the raw device
(`pvcreate` + `vgcreate linstor_thinpool` + `lvcreate thinpool`) before registering the pool with
LINSTOR.

## StorageClass

Three classes (`storageclass-piraeus.yaml`). The first two are identical except for
`reclaimPolicy`:

- **`piraeus-replicated`**, the cluster default (`is-default-class: true`), `Retain`: a deleted
  claim leaves its volume and its disk space behind. Use it for anything that holds data an app
  can't rebuild.
- **`piraeus-replicated-no-retain`**, `Delete`: the volume goes with its claim. Use it for scratch
  volumes, restore drills, tests, and content an app or operator rebuilds (a cache, a queue, a
  copy synced from elsewhere).
- **`piraeus-local`**, `Retain`: one unreplicated thin volume on the node where its first pod
  runs. `layerList: storage` leaves DRBD out and `placementCount` is `"1"`, so a write waits for
  no second disk and no network. The pod then runs only on that node: linstor-csi allows access
  from another node only with DRBD. The volume has no tiebreaker and is lost with that node's
  drive. Only for workloads that keep their own copies on other nodes, never for an app with a
  single volume. `linstor resource list` shows such a volume with one row, layers `STORAGE`,
  state `Created` and an empty usage column: that is not a missing copy. Used by the Galera
  members' data and config volumes (`mariadb-operator/CLAUDE.md`, "Volumes").

The two replicated classes share these settings; `piraeus-local` shares all but `placementCount`:

- `storagePool: pool1` — references the pool name configured above
- `placementCount: "2"` — each volume gets two diskful DRBD replicas on distinct nodes, and
  LINSTOR adds a diskless tiebreaker on the third node so quorum survives a single node failure.
  This is a deliberate capacity/durability tradeoff. All three nodes contribute storage, so a
  second StorageClass with `placementCount: "3"` is possible for data that must keep two copies
  while a node is down or being rebuilt.
- `volumeBindingMode: WaitForFirstConsumer` — PVC binding is deferred until a pod is scheduled,
  so LINSTOR can co-locate the primary replica with the consumer pod
- **Smallest volume: 2Mi.** Measured 2026-12-19 on `piraeus-replicated` (ext4, the default):
  requests of 1Mi and 2Mi both bind a 2Mi PV with a 2,742 KiB filesystem; 4Mi gives 6,550 KiB,
  and 8Mi and 10Mi both give 10,261 KiB. A 1 MB write worked on every size. The filesystem follows
  LINSTOR's allocation steps rather than the request, so it can be larger than requested. For a
  small state volume, request what the data needs, at least 2Mi.
- A pod pinned with `nodeName` never gets its volume: the scheduler skips the pod, so
  `WaitForFirstConsumer` never picks a node. Use a `kubernetes.io/hostname` `nodeSelector`.

**`reclaimPolicy` is immutable.** The API refuses to change it on an existing StorageClass, so an
ArgoCD sync that tries fails. Changing it: pause the `piraeus` Application
(`argocd.argoproj.io/skip-reconcile=true`), merge, wait until ArgoCD has seen the merge commit
(any Application on `main` shows it as its sync revision), delete the class, then resume with a
hard refresh in the same call, and check the recreated class's `reclaimPolicy`:

```bash
kubectl -n argocd annotate application piraeus argocd.argoproj.io/skip-reconcile- argocd.argoproj.io/refresh=hard --overwrite
kubectl get sc piraeus-replicated -o jsonpath='{.reclaimPolicy}'
```

Deleting a class touches no claim or volume. On 2026-12-19, when `piraeus-replicated` switched
from `Delete` to `Retain`, the first resume had no hard refresh: ArgoCD synced from its cached old
commit and recreated the class with `Delete`, so for about nine minutes the default deleted
volumes again, and every retry then failed on the immutable field. Deleting the class once more
and syncing at the merge commit fixed it.

**A volume keeps the policy it was created with.** The switch changed no existing volume; data
volumes were patched to `Retain` one by one, and the applications' rebuildable claims were
recreated on `piraeus-replicated-no-retain` right after it. A claim's class can't
change either, so claims made before the switch keep naming `piraeus-replicated` in git.

**Known regression:** MaxScale's volumes name no class; today they carry `Delete`, but one the
operator creates anew gets `Retain` and leaves its old volume `Released`
(`mariadb-operator/CLAUDE.md`). Any other claim
for rebuildable content that still names `piraeus-replicated` behaves the same: switch its manifest
to `piraeus-replicated-no-retain` when it is next recreated.

**Cleaning up a `Released` volume.** `KubePersistentVolumeReleased` (warning) fires once a volume
has stayed `Released` for a day. If its data is no longer needed, set its policy to `Delete`; the
CSI driver then deletes the volume and its LINSTOR resource definition (named like the PV):

```bash
kubectl patch pv <pv> --type=merge -p '{"spec":{"persistentVolumeReclaimPolicy":"Delete"}}'
```

Never `kubectl delete pv` a Piraeus volume: that removes only the Kubernetes object and leaves
the LINSTOR resource and its space behind. `rclone` volumes are the opposite: delete their PV,
never patch them to `Delete` (`csi-rclone/CLAUDE.md`, "Reclaim policy").

**Getting a `Released` volume back.** A `Released` PV keeps the UID of its deleted claim, so a
recreated claim of the same name binds a fresh, empty volume instead (tested 2026-12-19). For an
app under ArgoCD, which recreates a deleted claim at once:

1. Pause the app (`argocd.argoproj.io/skip-reconcile=true`) and scale its workload to 0.
2. If the claim was already recreated, delete it and clean up its new, empty volume with the
   recipe above.
3. Clear the old volume's claim UID. The PV turns `Available`, reserved for the claim's namespace
   and name:

   ```bash
   kubectl patch pv <old pv> --type=json -p '[{"op":"remove","path":"/spec/claimRef/uid"},{"op":"remove","path":"/spec/claimRef/resourceVersion"}]'
   ```

4. Resume the app. ArgoCD recreates the claim, it binds the old volume, and the workload starts on
   the old data.

## Adding storage capacity

Do **not** add new nodes to `storage-nodes` if their OS disk is `/dev/nvme0n1`. Create a
separate `LinstorSatelliteConfiguration` with a hostname (or custom label) selector and a
`source.hostDevices` entry pointing to the correct storage disk for that node, to avoid
clobbering the OS disk.

## Replacing a storage drive

Done on node 2 on 2026-12-18, with every volume keeping two good copies throughout. While the
node is off, no volume has a tiebreaker left, so touch no other node until it is back.

1. `linstor controller set-property BalanceResourcesEnabled false`. The hourly balance task
   deletes copies beyond the place count, and each volume briefly has one too many.
2. `kubectl drain` the node, so its pods move away before step 3 and no disk is detached under a
   running app. (`toggle-disk --migrate-from` would do step 3 in one command, but it refuses
   volumes in use and deletes the old copy instead of leaving a diskless one.)
3. First the `piraeus-local` volumes (one row, layers `STORAGE`): they have no other copy,
   `toggle-disk` cannot move them, and step 5 fails while any resource still uses the pool
   (LINSTOR refuses to delete a storage pool in use). With the node drained and the old drive still
   in, delete their claims and set the `Released` volumes to `Delete` (recipe under
   "StorageClass"); for a Galera member these are `storage-mariadb-cluster-<N>` and
   `galera-mariadb-cluster-<N>`. Check that `linstor resource list` shows nothing left on the
   node. The member's new claims are created when its pod can start again after step 6
   ("Replacing a member's volumes" in `mariadb-operator/CLAUDE.md`). Not rehearsed, and neither is
   a drive that dies unplanned, which leaves resources on a vanished volume group. Then, per
   replicated volume with a disk on the node, add a copy on the node that has none:
   `linstor resource toggle-disk <other> <res> --storage-pool pool1`. Wait until that copy is
   `UpToDate`, then remove the disk from the old node:
   `linstor resource toggle-disk <node> <res> --diskless`.
4. `talosctl shutdown`, swap the drive, power on. Check that the new drive is blank
   (`talosctl get discoveredvolumes`); LINSTOR rejects drives with partitions or signatures.
5. Only now `linstor storage-pool delete <node> pool1`. The operator then prepares the new
   `/dev/nvme0n1` and registers `pool1` again within about a minute. Delete it earlier and the
   operator re-registers it on the old drive's volume group; a pool that is still registered is
   never prepared again.
6. `kubectl uncordon <node>`: Talos does not undo a cordon set by `kubectl drain`, see
   `talos/CLAUDE.md`.
7. `linstor controller set-property BalanceResourcesEnabled`, without a value, removes the
   override.

## After a node reboot

Observed during the Talos v1.14.7 rollout on 2026-11-27. Neither needs action unless it lasts
longer than stated.

- **The node shows `OFFLINE` in LINSTOR for up to about 2 minutes.** The satellite pod comes back
  with a new pod IP, and the controller keeps dialling the old one
  (`Establishing connection to node '<node>' via /<old-ip>:3366`) until the operator writes the
  new address into the LINSTOR node. The `linstor-wait-node-online` init containers of the CSI
  node plugin and the NFS server on that node wait for the same thing.
- **Volume attaches to that node fail for 1 to 2 minutes**, first with
  `CSINode <node> does not contain driver linstor.csi.linbit.com`, then with
  `ControllerPublishVolume … NotFound`, until the CSI node plugin has registered and LINSTOR has
  loaded the node. Kubernetes retries the attach, and it succeeds by itself.

### Hung resync

A resync can stop halfway, with the target waiting for a bitmap the source never sends. This
happened once, on a 1 GiB volume: the source ran DRBD 9.3.4, the target 9.3.5, and the diskless
Primary started a new data generation during the resync. The target logged
`Peer was unstable during resync` and then `[resync-again]`.

Symptom: the target's own row in `linstor resource list` stays at the same `SyncTarget(x%)`
across checks a minute apart, while the source's row shows `UpToDate`.

```bash
kubectl -n piraeus-datastore exec deploy/linstor-controller -- linstor resource list --faulty
```

Confirm on both ends:

```bash
kubectl -n piraeus-datastore exec <satellite-pod> -c linstor-satellite -- \
  drbdsetup status <resource> --verbose --statistics
```

A hung resync shows `disk:Inconsistent`, `blocked:upper` and `replication:WFBitMapT` toward the
source on the target, and `replication:Established` with `out-of-sync:0` toward the target on the
source.

The volume stays usable, but it has a single good copy until the hang is cleared, so leave the
source node alone. Rebooting the target node cleared it. A lighter fix, not yet tried here, is a
new handshake from the target's satellite:

```bash
kubectl -n piraeus-datastore exec <target-satellite-pod> -c linstor-satellite -- \
  drbdadm disconnect <resource>:<source-node>
kubectl -n piraeus-datastore exec <target-satellite-pod> -c linstor-satellite -- \
  drbdadm adjust <resource>
```
