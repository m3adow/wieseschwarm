# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## What lives here

This directory contains only **patches** applied to a generic Talos control plane manifest. Full machine configs contain sensitive data and are gitignored — they live in `talos/secret/` which is also gitignored (except for its non-sensitive markdown and patch files).

## Patch placement rules

| Patch type                                                     | Location                 |
| -------------------------------------------------------------- | ------------------------ |
| Shared non-sensitive (e.g. kernel modules, storage extensions) | `talos/`                 |
| Device-specific non-sensitive (install disk selector per node) | `talos/device-specific/` |
| Sensitive (secrets, IPs, cluster-specific config)              | `talos/secret/`          |
| Dev cluster overrides                                          | `talos/dev/`             |

## Environment variables

Always source the environment variables in `talos/secret/.env` before running commands as they may be required implicitly.

## Generating control plane configs

See `talos/CLAUDE.local.md` for the environment variable values.

**Always use `talosctl gen config`, never `talosctl machineconfig patch`.**

`machineconfig patch` appends list fields on every run, causing duplicate kernel modules and extensions.

Pin both versions. `gen config` takes its defaults from the `talosctl` binary, not from the cluster:
without `--talos-version` a newer client switches to its own config contract and its new defaults,
and without `--kubernetes-version` it writes its own default Kubernetes release into every
control-plane image. See "Key constraints" for when to bump the contract.

```bash
K8S_VERSION=$(kubectl version -o json | jq -r .serverVersion.gitVersion | sed 's/^v//')
cd talos/secret/
talosctl gen config \
  --output-types controlplane \
  --with-secrets secrets.yaml \
  $CLUSTER_NAME https://$CLUSTER_ENDPOINT:6443 \
  --force \
  --talos-version v1.15 --kubernetes-version "$K8S_VERSION" \
  --config-patch @../wieseschwarm-all-patch.yaml \
  --config-patch @wieseschwarm-all-patch.yaml \
  --config-patch @../piraeus-patch.yaml
```

Then apply per node — see `talos/CLAUDE.local.md` for the apply commands.

## Regenerating talosconfig

The `talosconfig` client config only needs re-generation when cluster secrets or the API endpoint change. Patches are not needed.

```bash
K8S_VERSION=$(kubectl version -o json | jq -r .serverVersion.gitVersion | sed 's/^v//')
cd talos/secret/
talosctl gen config \
  --output-types controlplane \
  --with-secrets secrets.yaml \
  $CLUSTER_NAME https://$CLUSTER_ENDPOINT:6443 \
  --force -o controlplane.yaml \
  --talos-version v1.15 --kubernetes-version "$K8S_VERSION" \
  --config-patch @../wieseschwarm-all-patch.yaml \
  --config-patch @wieseschwarm-all-patch.yaml \
  --config-patch @../piraeus-patch.yaml \
  --with-docs=false --with-examples=false
```

## Dev cluster

```bash
make dev-cluster-create   # Docker-based Talos dev cluster (uses talos/dev/*-patch.yaml + piraeus-patch.yaml)
make dev-cluster-destroy
make dev-cluster-new      # destroy + create in one step
```

Set env vars printed after creation: `export TALOSCONFIG=/tmp/talosconfig.dev KUBECONFIG=/tmp/kubeconfig.dev`

Talos v1.15 in Docker needs a host kernel of 6.13 or newer: its runtime passes the `/etc` overlay layer by file descriptor, which older kernels reject before the node reads its config. On 6.8 (Ubuntu 22.04 HWE) both nodes die at startup, so `dev-cluster-create` checks the kernel first.

## Architecture decisions

- **3 mixed-role control plane nodes** — all nodes are schedulable, no dedicated workers.
- **Talos built-in L2 VIP** for the Kubernetes API endpoint. Do **not** use Talos VIP for the Talos API — manage Talos directly via node IPs on port 50000.
- **kube-vip service mode only** for app-facing `LoadBalancer` services (e.g. Traefik VIP).
- **Piraeus Datastore** (DRBD + LVM_THIN) for replicated storage. `piraeus-patch.yaml` sets the Talos Image Factory installer with the `siderolabs/drbd` extension and loads `drbd`, `drbd_transport_tcp`, and `dm-thin-pool` kernel modules.
- **Traefik + Gateway API** for ingress, not `ingress-nginx`.
- **NetworkPolicy engine is Talos-managed.** `kubeNetworkPoliciesEnabled: true` in the `KubeFlannelCNIConfig` document makes Talos render a `kube-network-policies` container into the `kube-flannel` DaemonSet. Talos only applies that (and its version bumps) on `talosctl upgrade-k8s`, never on an OS upgrade or config apply. Metrics, alerts and behaviour: `kubernetes/01_infrastructure/kube-network-policies/CLAUDE.md`.

## Security defaults inherited from Talos

Talos ships CIS-Kubernetes-Benchmark-aligned defaults, so several hardening settings this cluster
relies on are **not** set by any patch in this directory. They are Talos defaults, which means they
survive `talosctl gen config` regeneration but are also invisible to `grep` over the git tree.

| Default                               | Effect                                                                                   |
| ------------------------------------- | ---------------------------------------------------------------------------------------- |
| `defaultRuntimeSeccompProfileEnabled` | kubelet applies `RuntimeDefault` seccomp to every pod that does not set `seccompProfile` |
| Pod Security Admission                | `baseline` enforced, `restricted` audited and warned                                     |
| Secrets encrypted at rest             | via `secretboxEncryptionSecret` generated at cluster creation                            |
| Audit logging                         | enabled at `Metadata` level                                                              |
| Anonymous API access                  | only `/livez`, `/readyz` and `/healthz` (`KubeAuthenticationConfig`, since 2026-12-30)   |

The anonymous health paths replace `--anonymous-auth=false`, which the cluster ran until the
v1.15 contract. KubePrism's `readinessCheck` probes `/readyz` without credentials, so it needs them.

Observable as `defaultRuntimeSeccompProfileEnabled: true` in the `KubeletConfig` document of the
generated `secret/controlplane.yaml`, but `secret/` is gitignored, so that file is not a shareable
reference. See
[Talos default hardening and CIS compliance](https://docs.siderolabs.com/talos/v1.15/security/talos-default-hardening-and-cis-compliance)
for the authoritative list, and check it again on a Talos major upgrade in case a default changes.

What this means for manifests is documented in `kubernetes/CLAUDE.md` under "Non-root workloads".

## Kubernetes feature gates

Feature gates are configured in `talos/wieseschwarm-all-patch.yaml` under
`extraArgs.feature-gates` of the `KubeletConfig` document (kubelet feature gates) and of the
`KubeAPIServerConfig` / `KubeSchedulerConfig` documents (control-plane feature gates). All values
must be comma-separated on a single line.

| Gate                        | Component                     | Status (K8s 1.33) | Purpose                                                                                              |
| --------------------------- | ----------------------------- | ----------------- | ---------------------------------------------------------------------------------------------------- |
| `InPlacePodVerticalScaling` | kubelet, apiServer, scheduler | Beta              | Required for VPA `InPlaceOrRecreate` mode to resize containers without eviction                      |
| `RecursiveReadOnlyMounts`   | kubelet                       | Beta              | Enables `recursiveReadOnly: Enabled/IfPossible` on volume mounts; see `kubernetes/CLAUDE.md`         |
| `UserNamespacesSupport`     | kubelet                       | Beta              | Allows pods to run in a Linux user namespace via `spec.hostUsers: false`; see `kubernetes/CLAUDE.md` |

When a gate graduates to GA it becomes always-on and can be removed from this list. Verify
current status before upgrading Kubernetes.

**`UserNamespacesSupport` requires a matching sysctl, or the feature gate is silently non-functional.** Talos defaults `user.max_user_namespaces` to `0`; with the gate enabled but this unset, any pod setting `spec.hostUsers: false` fails pod sandbox creation with `failed to start noop process for unshare: fork/exec /proc/self/exe: no space left on device` — a Linux kernel `ENOSPC` quirk for hitting a `max_*_namespaces` ceiling, not an actual disk-space problem. `wieseschwarm-all-patch.yaml` sets `user.max_user_namespaces: "11255"` in its `SysctlConfig` document (Talos's own recommended value) alongside the gate. This bug can stay latent indefinitely — it only surfaces the first time a pod actually sets `hostUsers: false`.

## etcd metrics

`wieseschwarm-all-patch.yaml` sets `listen-metrics-urls: http://0.0.0.0:2381` in the `extraArgs` of its `EtcdMemberConfig` document, the method Talos documents for exposing etcd's metrics. Alloy scrapes it through node discovery (see "etcd scrape" in `kubernetes/01_infrastructure/grafana-alloy/CLAUDE.md`), and `EtcdHighFsyncDurations` (`grafana-alloy/cluster-rules/prometheusrule-etcd.yaml`) warns when a member's WAL `fsync` stays slow. Added 2026-11-27, after drains pushed `fsync` on the slow system SSDs of nodes 1 and 3 to 9 s (see "Upgrading Talos on this hardware").

**Port 2381 is open to the LAN on purpose.** It serves only `/metrics` and `/health`, over plain HTTP without authentication, on every node interface. Anyone on `192.168.10.0/24`, or on a network routed to it, can read etcd's metrics (request rates, database size, leader state), but no keys or values: etcd's data stays behind client certificates on port 2379. Closing 2381 would need the Talos ingress firewall, which this cluster does not use. Accepted on 2026-11-27.

**Since Talos 1.15, a change to the etcd config (`EtcdMemberConfig`) restarts etcd by itself.** Talos restarts etcd when its image, extra arguments or listen subnets change, but does not coordinate the restarts across nodes. Apply such a change to one node at a time, and wait until `talosctl -n <ip> etcd status` shows the member healthy before the next. Up to 1.14, etcd kept its old flags until a reboot; on 2026-11-27 that meant drain, reboot and uncordon, node by node. Check each node with `curl http://<ip>:2381/metrics`.

## Rotating the etcd CA

If the etcd CA key leaks, replace the CA from the repo in three phases. In each phase, regenerate `controlplane.yaml` as in "Generating control plane configs", apply it with `--mode=no-reboot` one node at a time, and start a phase only when the previous one is complete on all three nodes.

1. **Accept the new CA.** From the repo root, create a new bundle with `talosctl gen secrets -o talos/secret/secrets-new.yaml`; without `-o` it writes `secrets.yaml` into the current directory. Its `certs.etcd.crt` is the new CA certificate, base64-encoded: decode it to PEM, and never touch `key`. Add this document to `talos/secret/wieseschwarm-all-patch.yaml`; `gen config` never writes `acceptedCAs` itself:

   ```yaml
   ---
   apiVersion: v1alpha1
   kind: EtcdCAConfig
   acceptedCAs:
     - |
       <the new CA certificate, PEM>
   ```

   A change of the accepted set restarts etcd and the kube-apiserver on the node within about a minute of the apply, and Talos does not coordinate that across nodes. Take the etcd leader last. Before the next node, wait until `talosctl -n <ip> etcd status` shows the member healthy and the node's kube-apiserver pod is Ready.

2. **Issue with the new CA.** Decode the old `certs.etcd.crt` to PEM first, then replace `certs.etcd` in `talos/secret/secrets.yaml` with the one from `secrets-new.yaml`, and let the patch accept the old certificate instead of the new one. Nothing restarts: etcd serves certificates signed by the new CA within seconds of the apply. Delete `secrets-new.yaml` afterwards; it is another copy of the new key.
3. **Drop the old CA.** First check on every node that the certificates etcd serves on ports 2379 and 2380 pass `openssl verify -CAfile <new CA certificate>`: a member that still presents an old-signed certificate would be cut off. Talos gives every etcd CA the subject `O=etcd`, so compare by signature, not by issuer name. Then remove the `EtcdCAConfig` document again and apply, the leader last, with the same wait as in phase 1: etcd and the kube-apiserver restart once more on each node.

Do not use `talosctl rotate-ca`: it prints CA keys, even in its default dry-run mode, and `talos/secret/secrets.yaml` would not learn the new CA. After a rotation, every older copy of `secrets.yaml`, backups included, still generates a config with the old CA, and applying such a config cuts that member off from the others: replace those copies.

## Upgrading Talos on this hardware

Use the `talos-upgrader` agent, one node at a time. The rollouts to v1.14.4 (October 2026), v1.14.7 (November 2026) and v1.15.0 (December 2026) established these rules:

- **Cold-boot every node after an upgrade or a fresh install.** Both end in a kexec, which never goes through the firmware, so a node can run fine while being unable to boot. That hid wieseschwarm-2's NVMe boot hang for months. Shut down, power on, then compare the boot source:

  ```bash
  G=4a67b082-0a4c-41cf-b6c7-440b29bb8c4f
  talosctl -n <ip> read /sys/firmware/efi/efivars/LoaderDevicePartUUID-$G | tail -c +5 | tr -d '\0'
  talosctl -n <ip> get discoveredvolumes <esp-partition> -o yaml | grep partition_uuid
  ```

  Matching UUIDs mean the firmware booted that disk. The variable survives a kexec, so the check only proves something right after a power cycle. Remove any USB stick before testing: the firmware may boot it first.

- **`--image` with the factory `metal-installer` URL is mandatory.** The default installer has no drbd extension.
- **Upgrade the node with the fewest diskful replicas first, then the others one at a time.** Before touching any node again, the cold boot included, wait until every LINSTOR resource is `UpToDate` on every node. Read the row of each node: a `SyncTarget(x%)` that does not move between two checks is a hung resync, see "After a node reboot" in `kubernetes/01_infrastructure/piraeus/CLAUDE.md`.
- **Gate Galera on its members, not on the `MariaDB` CR.** While a node is cordoned, the member it hosted stays `Pending` (required anti-affinity), so the CR reports `Ready=False` until the node is back. Go on when the other two members are 2/2 and the primary has moved off the drained node. See "Placement" in `kubernetes/01_infrastructure/mariadb-operator/CLAUDE.md`.
- **Expect a short API blip when a node leaves or rejoins etcd.** etcd shares the system SSD with container images and logs, and the SSDs of nodes 1 and 3 are slow. On 2026-11-27 the extra I/O of drains and pod restarts pushed `fdatasync` to 9 s, etcd lost its leader for about 20 s, and a dozen controllers (LINSTOR, Piraeus operator, k8up, kube-controller-manager) restarted after losing their leader lease. Each blip healed within about 2 minutes, without data loss.
- **Talos only uncordons a node it cordoned itself**, marked by its `talos.dev/cordoned` annotation (`ApplyCordoned` in `node_apply.go`, v1.14.7). A cordon set by `kubectl drain` survives `talosctl reboot` and `talosctl shutdown`, as seen on 2026-12-18: run `kubectl uncordon` yourself. After `talosctl upgrade` the nodes came back schedulable in November 2026, also after a `kubectl drain`.
- **Drained pods do not move back.** After the canary, the other two nodes carry its workloads on top of their own, which adds I/O on their system SSDs. Taking the busiest node next moves the load onto the freshly upgraded canary.
- **Cordon wieseschwarm-3 before draining another node.** Its 28 GB system SSD cannot hold the images of a second node's pods. On 2026-12-29 the drain of node 2 sent pods to node 3, their image pulls filled its disk to 88 %, and DiskPressure kept five apps down for about 10 minutes until node 2 was uncordoned. Uncordon node 3 together with the drained node. The remaining node then carries everything: node 2 took 29 pods at 42 % memory.
- **`gen config` takes its defaults from the client, not the cluster.** Any client whose default Kubernetes release differs from the running one changes the control-plane images: the v1.14.2 client writes 1.37.1. Applying such a config upgrades Kubernetes node by node, outside `upgrade-k8s`. Always pass `--talos-version` and the running `--kubernetes-version`, as the examples above do.
- **After the rollout, apply the regenerated config with `--mode=no-reboot`.** Upgrades change what runs, not the declared installer image (`installer.image` in `UnattendedInstallConfig`).

## Key constraints

- **`--talos-version` is the config contract, pinned at `v1.15`.** Since 2026-12-30 (#263) the config consists of typed documents (`KubeletConfig`, `KubeNodeConfig`, `EtcdMemberConfig`, `UnattendedInstallConfig` and more); the v1alpha1 document keeps only what has no typed replacement. After a Talos minor upgrade, bump the contract deliberately:
  1. Generate with the new contract.
  2. Compare the result semantically with the live config.
  3. Review the newly enabled defaults: `pkg/machinery/config/contract.go` in the Talos source lists each one with the contract that enables it.
  4. Apply with `--dry-run` first.

  Never derive it from the running Talos version: the first regeneration after an upgrade would then silently switch contracts.

- **Patches must use the typed documents.** The 1.15 contract rejects a legacy v1alpha1 field when its typed document exists (`talosctl validate` reports `... is already set in v1alpha1 config`). Two patch quirks: a path delete cannot address a key with dots in it (`taints.node-role.kubernetes.io/control-plane` fails), so delete the whole map; and `$patch: replace` is not supported, Talos merges it as a literal key.
- **New defaults reviewed on 2026-12-30.** Accepted: anonymous health paths with KubePrism's `readinessCheck`, weekly filesystem trim (in 1 GiB chunks, because etcd shares the slow system SSDs), SMART monitoring. The other two, `VolumeConfig EPHEMERAL` `mount.secure: true` and `SecurityProfileConfig` `workloadIsolation: true`, stayed pinned to `false` until a canary on wieseschwarm-3 tested them (#550): `mount.secure` alone from 2026-12-30 22:10 CET, workload isolation added at 22:39, then both for 13 hours into 2026-12-31. Both run on every node since 2026-12-31, as the contract generates them, because the canary found nothing that broke:
  - `mount.secure` mounts `/var` with `nosuid,nodev` on the host. In a pod without a user namespace, setuid binaries and new device nodes kept working on the container's root, an emptyDir and a hostPath under `/var`; the two volumes are bind mounts without these flags. In a user-namespaced pod (`hostUsers: false`) the emptyDir is mounted `nosuid,nodev`, the container's root is not. The node exporter reported the same filesystems as before.
  - `workloadIsolation` runs containerd, the kubelet, etcd and all pods in a PID and mount namespace under `sandboxd`. A `hostPID` pod sees `sandboxd` as PID 1 and no longer sees `machined`, `apid`, `trustd` or Talos' system containerd. The sensitive paths stay visible: a pod that mounts the host's `/` still sees `/system/secrets` with the etcd and Kubernetes keys, and `/var/lib/etcd`, and can read them as root. The setuid and device-node probes and the node exporter read the same as with `mount.secure` alone.
  - Across three reboots of wieseschwarm-3, a LINSTOR volume kept its data and an rclone FUSE volume stayed writable. On the last reboot both volumes were attached inside the sandbox, and the new kernel started 12 s after the reboot call, so the shutdown did not hang. DRBD, the LINSTOR and rclone CSI drivers, kube-proxy and `scripts/netpol-probe.sh` (28 of 28) work unchanged.
  - Isolation breaks the in-tree iSCSI volume plugin, which this cluster does not use.
  - The Docker dev cluster cannot test either setting (Talos v1.15.0 source): container mode forces workload isolation off and never starts `sandboxd` (`internal/app/machined/pkg/sandboxd/enabled.go:27`). `/var` is a plain directory there, so `mount.secure` changes no mount (`internal/app/machined/pkg/controllers/block/internal/volumes/volumeconfig/system_volumes.go:104-113`), while the mount request still carries `secure: true` (`internal/app/machined/pkg/runtime/v1alpha1/v1alpha1_sequencer_tasks.go:1417-1418`).
- **KubePrism's `readinessCheck` and the anonymous health paths switch in a fixed order.** A node with `readinessCheck: true` counts an apiserver that answers `/readyz` with 401 as down (`readiness.go`, Talos v1.15.0). Turning the health paths on: every apiserver first, the check last. Turning them off: the check first. The rollout of 2026-12-30 held the check off with a temporary `KubePrismConfig` patch during its first pass.

  The patch that holds the check off, as a document in `talos/wieseschwarm-all-patch.yaml`:

  ```yaml
  ---
  # Keeps KubePrism on its TCP health check. Needed while any apiserver answers an
  # anonymous /readyz with 401.
  apiVersion: v1alpha1
  kind: KubePrismConfig
  readinessCheck: false
  ```

- **A config apply creates missing bootstrap manifests but never updates existing ones.** Only `talosctl upgrade-k8s` syncs them: a server-side apply with an inventory (`kube-system/talos-bootstrap-manifests-inventory`) that also prunes what the manifests no longer declare. The v1.15 contract moved kube-proxy's flags into a `KubeProxyConfiguration` in the ConfigMap `kube-proxy-config-<hash>`. The apply of 2026-12-30 created the ConfigMap, and an `upgrade-k8s` run the same day switched the DaemonSet to `--config`. To sync manifests without a version change, run `talosctl -n <one control plane IP> upgrade-k8s --to <running version> --upgrade-kubelet=false --pre-pull-images=false --with-docs=false --with-examples=false`, with `--dry-run` first; it takes exactly one node. At an unchanged version it skips the control plane pods (the log still says `machine configuration patched`), re-applies every control plane's machine config with an image-only patch and rolls only the manifests that differ. On 2026-12-30 it restarted neither etcd nor a control plane pod. Without the two `--with-*=false` flags it writes documentation comments into the live machine configs.
- `wieseschwarm-all-patch.yaml` intentionally sets an install disk selector that matches nothing (`disk.model == "I DO NOT EXIST"`), so a node without its device-specific patch never picks an install disk on its own. Installed nodes ignore the selector: Talos reports them installed before it evaluates the selector.
- All nodes install the OS to a SATA SSD and keep their NVMe for Kubernetes storage: nodes 1 and 3 to Kingston SSDs, node 2 to its Crucial SSD. All three NVMes are 2 TB Lexar NM620 since 2026-12-18. Node 2 used to install to its former Samsung NVMe, but its firmware could not boot Talos from it: the boot hangs at the Talos splash. A kexec reboot hides this, because it never goes through the firmware.
- All nodes are on the same L2 VLAN (`192.168.10.0/24`), which is required for both the Talos built-in VIP and Piraeus DRBD replication.
- Piraeus schematic: `e048aaf4...`. The installer tag in `piraeus-patch.yaml` is tracked by a Renovate custom manager against `siderolabs/talos` releases, so version bumps arrive as PRs — but merging one only changes the declared tag. The rolling node upgrade is still manual, via the `talos-upgrader` agent. Change the schematic itself by hand when adding or removing system extensions.
