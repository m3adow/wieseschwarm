# CLAUDE.md

kube-network-policies is the cluster's NetworkPolicy engine. Flannel itself enforces nothing.
The engine is **Talos-managed**: `kubeNetworkPoliciesEnabled: true` (see `talos/`) adds a
`kube-network-policies` container to the `kube-system/kube-flannel` DaemonSet. This directory
only adds what Talos does not: a metrics Service + ServiceMonitor. Alerts live in
`grafana-alloy/cluster-rules/prometheusrule-kube-network-policies.yaml`.

## Lifecycle

- **Talos only applies the container (and version bumps) on `talosctl upgrade-k8s`.** That
  includes every Kubernetes upgrade. A Talos OS upgrade or config apply alone changes nothing
  live.
- **The image version is pinned by the Talos release** (`KubeNetworkPoliciesVersion` in Talos's
  `constants.go`). Check it before a Talos upgrade:
  `talosctl get manifests 05-flannel -o yaml | grep kube-network-policies:`.
- **The flags are fixed at `--v=2`, with no memory limit.** Talos 1.15 can override them with
  `kubeNetworkPoliciesArgs` in the `KubeFlannelCNIConfig` document, which the v1.13 config
  contract cannot express (see `talos/CLAUDE.md`). Up to v1.1.2, `--v=2` logged every evaluated
  packet: ≈ 90 % of the cluster's pod-log bytes in Loki (1.42 of 1.58 GB/day, 2026-10-25). Since
  v1.1.3 that trace needs `--v=4`, and `--v=2` logs state changes plus one line per denied packet
  (`--log-verdicts=deny`). Alloy still drops everything except denials, errors and panics. See
  "Debugging a suspected drop".
- **The container declares no ports.** That is why metrics go through a selector-only headless
  Service: a PodMonitor needs a declared container port and would find nothing.

## Behaviour you need to know

- **Fail-open.** If the agent is down, traffic is unfiltered, never blackholed.
- **Evaluated after DNAT.** Policies match pod IPs and container ports, not Service ports.
- **Strict mode.** Tightening a policy cuts established connections within about 30 s.
- **uid-0 host traffic is exempt, kernel-generated packets are not.** Kubelet probe connections
  pass, but the RST that closes a probe with unread data has no owning socket and is evaluated
  like any host packet. The baseline's `allow-own-node` policy covers that; see
  `kubernetes/01_infrastructure/network-policies/CLAUDE.md`.
- **kube-apiserver is not exempt.** Webhooks and aggregated APIs need the host-source `ipBlock`
  set documented in `kubernetes/01_infrastructure/network-policies/CLAUDE.md`.
- **hostNetwork pods are external.** Only `ipBlock` matches them as sources, and policies do not
  protect them as destinations.
- **Local pod IPs come from the container runtime via NRI**, since v1.1.3 and Talos 1.15, which
  mounts `/var/run/nri`. Up to v1.1.2 the agent trusted the apiserver, where a finished pod keeps
  its IP: a new pod that reused it was judged as the finished one (upstream #414). That denied
  the nightly MariaDB dump's egress on 16 and 29 December 2026, because a finished backup pod
  from a default-deny-egress namespace still listed the IP. Pods on other nodes are still
  resolved through the apiserver.
- **There is no audit mode.** Roll out policies per namespace with `scripts/netpol-probe.sh`.

## Debugging a suspected drop

```bash
scripts/netpol-denials.sh [SINCE_TIME]   # denials per node, source and destination pod
```

Metric `kube_network_policies_packet_count{verdict}` counts verdicts per node.

Each denied packet logs one line with the flow and both pods:

```text
"Packet verdict" id=15 verdict="deny" family="IPv4" protocol="TCP" src="10.244.0.167:42543" dst="10.244.0.164:3306" srcPod="netpol-probe/probe" dstPod="mariadb/mariadb-cluster-1" direction="ingress" evaluator="StandardNetworkPolicy"
```

In Loki: `{namespace="kube-system", container="kube-network-policies"} |= "verdict=\"deny\""`.

**Loki only has part of the log.** The `extraLogProcessingStages` filter in
`grafana-alloy/files/values.yaml` keeps only lines matching `denied` or `verdict="deny"`, klog
warnings/errors/fatals and the first line of a `panic`. Stack traces are filtered out; after a
crash, read them with `kubectl logs --previous` before the container restarts again.

## Emergency: a policy is breaking production

ArgoCD self-heals both the policies and the child Application specs, so pause the automation
first:

1. `kubectl -n argocd patch application apps-of-apps --type json -p '[{"op":"remove","path":"/spec/syncPolicy/automated"}]'`
2. `kubectl -n argocd patch application network-policies --type json -p '[{"op":"remove","path":"/spec/syncPolicy/automated"}]'`
   (or the affected app's Application, for app-namespace policies; for a submodule app, pause
   `applications` first, which self-heals the app's Application)
3. `kubectl -n <ns> delete networkpolicy <name>` (or `--all`)
4. Fix it in git via PR, then restore the automation with `make argocd-apps-bootstrap`.
   The root re-syncs every child Application spec, which restores their `automated` blocks.

To stop the engine itself, remove the container from the DaemonSet. This restarts the flannel
pods one at a time, the engine fails open, and Talos re-adds it on the next `upgrade-k8s`
unless the flag is turned off first:

```bash
i=$(kubectl -n kube-system get ds kube-flannel -o json | jq '[.spec.template.spec.containers[].name] | index("kube-network-policies")')
kubectl -n kube-system patch ds kube-flannel --type json -p "[{\"op\":\"remove\",\"path\":\"/spec/template/spec/containers/$i\"}]"
```
