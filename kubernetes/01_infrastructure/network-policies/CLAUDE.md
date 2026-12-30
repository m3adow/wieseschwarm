# CLAUDE.md

Ingress NetworkPolicies for infrastructure namespaces, plus the baseline components. Enforced by
the Talos-managed `kube-network-policies` (see `../kube-network-policies/CLAUDE.md` for engine
behaviour).

## Model

- Infra namespaces: ingress only, egress stays open. App namespaces (`demo`, the applications
  submodule) also deny egress via `components/egress-baseline`; that model is under "Egress (app
  namespaces only)" in `kubernetes/CLAUDE.md`.
- The receiving namespace owns its policies. Infra namespaces live here, one directory each;
  application namespaces keep theirs next to the app.
- Every covered namespace pulls in `components/baseline`: `default-deny-ingress`,
  `allow-same-namespace` and `allow-own-node`. Then one extra policy per cross-namespace or host
  source it needs.
- Not covered on purpose:
  - `kube-system`: hostNetwork control plane; CoreDNS serves every pod.
  - `default`: no workloads.
  - `argocd`: no baseline, and its upstream policies are left untouched. `argocd/` only adds
    `allow-own-node`, scoped to the pods those policies already isolate. Without it, the probe
    teardown on `argocd-notifications-controller:9001` (`tcpSocket`) was dropped: about hourly
    on wieseschwarm-1, but often enough on wieseschwarm-3 to fire `KubeNetworkPoliciesDropping`.

## Rules

- **Pod selectors inside a NetworkPolicy use `matchExpressions`, never `matchLabels`.**
  The kustomize `labels:` transformer with `includeSelectors: true` (used by every app)
  rewrites `podSelector.matchLabels` inside `from`/`to` peers to the app's own name, silently
  pointing the rule at the wrong pods. It does not touch `matchExpressions`.
- **Every kustomization that pulls in a component from `components/` sets `namespace:`.** The
  components' policies carry no namespace of their own. Without the field, ArgoCD still places
  them in the Application's destination namespace, but a `kubectl apply` of the rendered output
  puts them into `default`.
- **A pod's own node is always allowed** (`allow-own-node`: the three node IPs and the three cni0
  addresses `10.244.X.1`, all ports). That is the documented NetworkPolicy semantics: an isolated
  pod still accepts connections from its own node. kube-network-policies only exempts packets from
  uid-0 sockets, which misses kernel-generated packets. Kubelet probes that close a connection with
  unread data (a large `/metrics` response, `tcpSocket` probes) end with a RST that has no owning
  socket, and without this policy each one was dropped, firing `KubeNetworkPoliciesDropping`.
  Other nodes are not covered: their traffic arrives as their flannel.1 address `10.244.X.0`.
  The address set exists twice, in `components/baseline` and `argocd/`. A node change updates
  both: `git grep -l '10.244.0.1/32' kubernetes/`.
- **Rules match pod ports, not Service ports** (the engine evaluates after DNAT).
- **Exposed LoadBalancer ports get a rule without `from`.** Traefik's LB uses
  `externalTrafficPolicy: Local`, so its clients keep their own address (the `lan-clients-only`
  middleware relies on that). The other LB Services use `Cluster`, so their client IPs are partly
  masqueraded away.
- **Only cloudflared reaches Traefik's `tunnel` entrypoint** (container port 8444,
  `traefik/networkpolicy-allow-cloudflared-tunnel.yaml`). That entrypoint trusts
  `X-Forwarded-For`, so widening the policy lets any pod forge client IPs for apps that act on
  them, for example by banning them.
- **Apps that need a shared infra service opt in with a namespace label**, so this public
  directory never names private apps. Today: `netpol.wieseschwarm/mariadb-client: "true"`
  → MaxScale 3306 and 3307.
- **Same-namespace traffic is never restricted.** Galera replication, DRBD between LINSTOR
  satellites (pod network, not hostNetwork) and Alloy clustering depend on it.

## Host-source set (kube-apiserver → webhooks, aggregated APIs, hostNetwork clients)

kube-apiserver and hostNetwork pods are not pods to the engine. Allow them with exactly these
`ipBlock`s, and only on the port that needs them:

| CIDR               | What                                          |
| ------------------ | --------------------------------------------- |
| `192.168.10.11/32` | node IP (same-node apiserver, pre-masquerade) |
| `192.168.10.12/32` | node IP                                       |
| `192.168.10.13/32` | node IP                                       |
| `10.244.0.0/31`    | wieseschwarm-1 flannel.1 (.0) + cni0 (.1)     |
| `10.244.1.0/31`    | wieseschwarm-3 flannel.1 + cni0               |
| `10.244.2.0/31`    | wieseschwarm-2 flannel.1 + cni0               |

Manifests need the node IPs as literals, but which node has which IP stays out of the public
docs (`talos/CLAUDE.local.md`, gitignored).

Never widen to `10.244.0.0/16` (every pod) or `192.168.10.0/24` (the whole server VLAN).
**Adding a node or changing a podCIDR requires updating every file that contains this set:**
`git grep -l '10.244.0.0/31' kubernetes/`. A Talos upgrade that changes flannel's masquerade
behaviour can also change it. Re-check with `talosctl netstat -k -t` on a webhook pod's node.

## Adding a namespace

1. `mkdir <ns>`. Add a `kustomization.yaml` with `namespace: <ns>`,
   `components: [../components/baseline]`, and any `networkpolicy-allow-*.yaml`. Add `<ns>` to
   `egress_exempt` in `scripts/netpol-coverage.sh`, or the check flags it for missing egress.
   A namespace without pods (`tofu-state`) stays out of `egress_exempt`: the check lists only
   namespaces with pods, so it flags the first pod that appears there.
2. Add a `DENY` line per listener to `scripts/netpol-expectations.txt`. Run
   `scripts/netpol-probe.sh` and confirm the lines are red **before** applying.
3. `kubectl apply -k <ns>`. The first policy that lands isolates the pods, so traffic the others
   allow may drop for a few milliseconds until they follow; TCP retries it. Then run the
   functional checks and the probe again (green).

4. Add `- <ns>` to `kustomization.yaml`.
