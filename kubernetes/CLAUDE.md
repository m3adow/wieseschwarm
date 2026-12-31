# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## Structure overview

```
kubernetes/
  00_bootstrap/argocd/        # ArgoCD self-management (upstream manifest + ns patch)
  01_infrastructure/          # All infrastructure operators and their configs
    <component>/
      application.yaml        # Helm chart Application (ArgoCD)
      config/
        application.yaml      # Config Application (ArgoCD), higher wave
        kustomization.yaml
        <resources>.yaml
  application-apps-of-apps.yaml # Root Application — self-managed, syncs kubernetes/
  kustomization.yaml            # Root: lists every Application, the root included
```

## App-of-Apps pattern

`application-apps-of-apps.yaml` is the single entry point. It tells ArgoCD to sync `kubernetes/` from this repo, which picks up every Application via `kustomization.yaml`. ArgoCD then reconciles each child Application independently.

**The root app is self-managed:** it lists itself in `kubernetes/kustomization.yaml`, so that file is the single source of truth for its own spec and `selfHeal` reverts out-of-band edits. Before that was so, nothing rendered the root app and nothing reconciled it, and its live object drifted from git for months undetected. New components still go into `kustomization.yaml` as resources pointing to their Application manifests.

Two properties of the root app are load-bearing. Change either only deliberately:

- **`argocd.argoproj.io/sync-options: Prune=false`.** A commit dropping the root from its own `resources:` list would otherwise make ArgoCD prune the Application, and `resources-finalizer.argocd.argoproj.io` would cascade that deletion through every child Application to its workloads. gitops-engine reads this annotation off the **live** object in `pruneObject()` — the only object a prune task has — so it protects the root even once it is absent from git.
- **Wave 0, meaning no `sync-wave` annotation.** The `argoproj.io_Application` health check in `argocd-cm` reports Healthy-but-OutOfSync as `Progressing`, and waves gate on health, so the root in an earlier wave would wait on a sync status only the finished sync can produce. Wave 0 is the last wave, and ArgoCD does not gate on health after it.

Because `selfHeal` is on, a `kubectl edit` of the root is reverted within ~3 minutes. To recover from a bad commit to its own spec, remove `spec.syncPolicy.automated` first — nothing re-adds it — then fix the object and restore the block. `make argocd-apps-bootstrap` remains the way to apply the file by hand on a fresh cluster.

### Hook finalizers on child Applications

The root's `spec.ignoreDifferences` hides two families of finalizers on the child Applications it manages: `pre-delete-finalizer.argocd.argoproj.io` and `post-delete-finalizer.argocd.argoproj.io`, each with a `/cleanup` variant. Without the rule the root stays `OutOfSync`/`Progressing` forever and self-heal re-syncs it every ~5 minutes.

**Where they come from.** Argo CD treats a Helm `pre-delete` or `post-delete` hook as its own `PreDelete`/`PostDelete` hook. On every reconcile, the application controller adds the matching finalizer pair to any Application whose rendered manifests contain such a hook, so that deleting the Application waits for the hook to run (and removes the pair again once the hook is gone). Two charts currently ship one:

| Application     | Chart template                                                              | What the delete hook does                                                                                                                                                                                                                    |
| --------------- | --------------------------------------------------------------------------- | -------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `k8up`          | `templates/cleanup-hook.yaml` (`post-delete`)                               | Deletes the `pod-executor` Role and RoleBinding k8up creates in every namespace. The chart has no value to disable it.                                                                                                                       |
| `grafana-alloy` | `templates/hooks/pre-delete_remove-alloy-and-finalizer.yaml` (`pre-delete`) | Deletes the `Alloy` instances, then removes the finalizer that a post-install hook puts on the alloy-operator Deployment. Keeps uninstalls from leaving stuck `Alloy` objects; on by default (`alloy-operator.waitForAlloyRemoval.enabled`). |

**Why they fight with the root.** Git declares only `resources-finalizer.argocd.argoproj.io`. The root syncs with client-side apply, and because `Application` is a CRD the apply is a JSON merge patch, which replaces the whole `finalizers` list. Each root sync therefore strips the hook finalizers (`application.argoproj.io/<name> configured`), the controller re-adds them on that Application's next full comparison, and the root flips back to `OutOfSync`. A full comparison runs every 2-4 minutes (`timeout.reconciliation` plus jitter); a sync of the root does not trigger one. This is unrelated to the `ServerSideApply`/`ServerSideDiff` settings on `k8up` or to it being multi-source: an Application's own sync options govern how _it_ applies its resources, not how the root applies the Application object.

**What the rule does and does not do.** The jq expression drops only the hook finalizers from both sides of the diff, so drift on `resources-finalizer` (the one that cascades deletion) is still detected and self-healed. It does not change what a sync writes: every root sync, 3-4 a day when Renovate merges, still strips the hook finalizers until the child's next full comparison, 2-4 minutes later (2 min 45 s measured for `k8up` on 2026-10-15). Deleting `k8up` or `grafana-alloy` in that window would skip its delete hook. That is accepted; the root does not prune, so such deletions are manual anyway.

**Alternatives rejected** (evaluated against Argo CD v3.5.5):

- Ignoring all of `/metadata/finalizers` plus `RespectIgnoreDifferences=true` would stop the stripping, but it hides and never corrects `resources-finalizer` drift on every child Application, and it routes all root syncs through `normalizeTargetResources`. Pairing `RespectIgnoreDifferences` with the jq rule above does not help: `restoreNonIgnoredFields` sees the list as non-ignored and puts the git value back.
- `ServerSideApply=true` and `ServerSideDiff=true` on the root would make each finalizer entry separately owned, but the live Applications carry leftover field owners (`argocd-controller` client-side, `kubectl-patch`, `argocd-server`). Fields still co-owned by them would silently stay live after being removed from git. See also "ArgoCD syncOptions" below.
- Disabling the hooks in the charts is not possible for k8up and would cost grafana-alloy its clean uninstall.

**When adding an app.** Any new infrastructure chart with a delete hook is covered automatically. The `applications` Application (the submodule) does not have this rule; if a submodule app ever ships a delete hook, add the same `ignoreDifferences` entry there. Check which Applications carry hook finalizers with:

```bash
kubectl -n argocd get applications -o custom-columns=NAME:.metadata.name,FINALIZERS:.metadata.finalizers
```

## ArgoCD bootstrap procedure

Run once on a fresh cluster, in order:

```bash
make argocd-bootstrap       # Deploy ArgoCD, wait for pods
make argocd-repo-configure  # Create SSH deploy key secret
make argocd-apps-bootstrap  # Apply root App of Apps
make argocd-password        # Print initial admin password
```

`argocd-bootstrap` applies `kubernetes/00_bootstrap/argocd/` with `kubectl kustomize`, then waits for `argocd-server` to become Available before calling `argocd-repo-configure`. The SSH deploy key must exist at `kubernetes/secret/argocd-deploy-key` (gitignored) before running.

## Sync-wave ordering

Wave annotations control ArgoCD rollout order within a sync operation. **Infrastructure Applications use negative waves so that user Applications with no sync-wave annotation deploy last** — ArgoCD defaults to wave 0, which is after all infrastructure.

| Wave | Current occupants                                                                                                                                                                                                                                      | Purpose                                                  |
| ---- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------ | -------------------------------------------------------- |
| -4   | `argocd`, `mariadb-operator-crds`, `prometheus-operator-crds`                                                                                                                                                                                          | ArgoCD self-upgrade + CRD-only installs; processed first |
| -3   | `cert-manager`, `metallb`, `mariadb-operator`, `piraeus`, `sops-secrets-operator`, `vpa`                                                                                                                                                               | CRD-providing operators; wave -2 config depends on them  |
| -2   | `cert-manager-config`, `metallb-config`, `traefik`, `reloader`, `reflector`, `k8up`, `kube-network-policies`, `csi-rclone`, `descheduler`, `mariadb-operator-config`, `metrics-server`, `grafana-alloy`, `grafana-alloy-rules`, `grafana-alloy-config` | Operators/config that only need core K8s resources       |
| -1   | `traefik-config`, `cloudflared`, `external-dns`                                                                                                                                                                                                        | Finalize + config needing wave -2 resources              |
| 0    | all user-facing applications (default; no annotation needed)                                                                                                                                                                                           | Applications deploy after all infrastructure             |

**Rule of thumb:** Helm chart installs at wave N, their Kustomize config at wave N+1. New applications need no sync-wave annotation — the ArgoCD default of wave 0 guarantees they land after all infrastructure waves.

**Wave -3 is reserved for operators whose CRDs are consumed by wave -2/-1 resources.** cert-manager installs the `Certificate` CRD used by `traefik-config`; metallb installs `IPAddressPool`/`L2Advertisement` used by `metallb-config`. Simple operators that install no CRDs (or whose CRDs nothing else depends on) belong at wave -2, not wave -3. Exception: operators may be pre-registered at wave -3 when their CRDs are _anticipated_ to be consumed by future wave -2/-1 config apps — document the rationale in the Application's sync-wave annotation comment.

Set waves via annotation on the Application:

```yaml
annotations:
  argocd.argoproj.io/sync-wave: "-2"
```

## Adding a new infrastructure component

There is no single mandatory pattern — use what fits:

- **Helm operator + config app (most common):** Two Applications, separate waves. Use when the component installs CRDs or operators that config resources depend on.
- **Config-only (no Helm):** A single Application pointing to a `kustomization.yaml`. Use for plain manifests with no chart.
- **Single Helm app:** A single Application, values in `files/values.yaml`. Use for simple components with no custom CRs.
- **Multi-source Helm app:** A single Application whose `spec.sources` lists the chart plus a git path of hand-written manifests. Use when a Helm component needs an extra manifest that does _not_ depend on that chart's own CRDs, so a separate config app at a later wave would buy nothing. `01_infrastructure/k8up` does this for its `ServiceMonitor`.

Run `/add-infra-app` for a guided walkthrough.

## ArgoCD syncOptions

Avoid adding `- ServerSideApply=true` to an Application's `syncOptions` unless there is a concrete reason (e.g., the controller or Helm chart requires it to handle large CRDs that exceed the annotation size limit, or the upstream chart explicitly documents it). SSA changes ownership semantics — fields managed by other controllers can be taken over by ArgoCD, causing unexpected conflicts or drift on the next sync. Client-side apply (the default) is sufficient for the vast majority of applications.

**Current exceptions:**

| Application                                  | SSA | SSD | Reason                                                                                                                                                                                                     |
| -------------------------------------------- | --- | --- | ---------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `00_bootstrap/argocd`                        | ✓   | ✓   | ArgoCD v3 ships CRDs that exceed the 256 KB annotation limit. `ServerSideDiff=true` delegates comparison to the cluster's own schema, preventing false-positive diffs from new fields in Kubernetes 1.33+. |
| `01_infrastructure/k8up`                     | ✓   | ✓   | k8up CRDs also exceed the annotation limit. See `kubernetes/01_infrastructure/k8up/CLAUDE.md` for details.                                                                                                 |
| `01_infrastructure/prometheus-operator-crds` | ✓   | ✓   | The `prometheuses` CRD alone is 1.2 MB (`alertmanagers` 906 KB, `thanosrulers` 869 KB), far past the annotation limit. `ServerSideDiff=true` avoids false-positive diffs against the cluster's own schema. |

When adding a new exception, document the reason here and in the component's own `CLAUDE.md`.

## Helm values

Every Helm Application reads its values from `files/values.yaml` next to its `application-*.yaml`, through a second source with `ref: values` (see "Non-manifest files"), short values too. The file is plain text and ArgoCD cannot decrypt it: a value that needs encryption goes into a SopsSecret, never into the values file.

## Namespace mapping

| Component                                                     | Namespace               |
| ------------------------------------------------------------- | ----------------------- |
| ArgoCD                                                        | `argocd`                |
| cert-manager                                                  | `cert-manager`          |
| cloudflared                                                   | `cloudflared`           |
| external-dns                                                  | `external-dns`          |
| Grafana Alloy                                                 | `monitoring`            |
| MetalLB                                                       | `metallb-system`        |
| Metrics Server                                                | `metrics-server`        |
| Traefik                                                       | `traefik`               |
| VPA                                                           | `vpa`                   |
| Piraeus                                                       | `piraeus-datastore`     |
| SOPS Secrets Operator                                         | `sops-secrets-operator` |
| Reloader                                                      | `reloader`              |
| Reflector                                                     | `reflector`             |
| k8up                                                          | `k8up`                  |
| MariaDB Operator                                              | `mariadb-operator`      |
| MariaDB Galera Cluster                                        | `mariadb`               |
| kube-network-policies (metrics only; engine is Talos-managed) | `kube-system`           |
| Descheduler                                                   | `kube-system`           |
| rclone CSI driver                                             | `csi-rclone`            |

All Applications use `CreateNamespace=true`; ArgoCD creates namespaces on-demand.

## Storage

Four StorageClasses exist. `piraeus-replicated` (the default) keeps application data on the
nodes' own disks and keeps a volume when its claim is deleted; `piraeus-replicated-no-retain` is
the same for scratch volumes and rebuildable content, and deletes the volume with its claim
(`kubernetes/01_infrastructure/piraeus/CLAUDE.md`).
`piraeus-local` keeps a single unreplicated copy on the node of its first pod, which then runs
only there: for workloads that keep their own copies on other nodes, never for an app with a
single volume.
`rclone` mounts a folder of a remote storage, here a folder on a WebDAV server, for files that
must also be reachable outside the cluster; that data never lives in the cluster. A volume of
class `rclone` comes with rules of its own: one remote name per PVC, `fsGroup` equal to
`runAsUser`, `ReadWriteOncePod`, credentials rotated new-first, a liveness probe on the mount,
and excluded from k8up, which an admission policy enforces. All of them, with their reasons,
are in `kubernetes/01_infrastructure/csi-rclone/CLAUDE.md`.

**A PVC whose size the driver ignores requests `1Mi`.** The API demands a value, and a token one
does not pretend to be a capacity or a quota. Today that is every PVC of class `rclone`;
`piraeus-replicated` volumes keep their real size.

## Backups (k8up)

k8up backs up PVCs using restic to Backblaze B2. Schedules are namespace-scoped and live in the `wieseschwarm-applications` submodule alongside their applications.

Each backed-up namespace uses its own dedicated B2 Application Key (scoped to that namespace's bucket) and its own unique restic repo password. Credentials are never shared across namespaces — there is no centralized backup secret in the `k8up` namespace.

Each namespace that contains PVCs to back up needs two files:

- `sopssecret-<app>-k8up-b2.yaml` — SopsSecret (encrypted) with the dedicated B2 Application Key ID, Application Key, and restic repo password; decrypts to a Secret named `k8up-b2`
- `schedule-<app>-k8up.yaml` — k8up Schedule using the native `b2` backend referencing `k8up-b2` (do not use the `s3` backend against B2)

The Schedule's `backup.podSecurityContext` must run the backup pod as the application's own uid and gid. With k8up's default uid 65532, restic silently skips every file that is not world-readable while the Job still reports success. Details and the reasoning are in `kubernetes/01_infrastructure/k8up/CLAUDE.md`.

Every job block (`backup`, `prune`, `check`) also sets `activeDeadlineSeconds: 1500`. restic's native B2 backend can hang without end, and a hung job holds back every check and prune on its repository; the deadline turns it into a failed Job after 25 minutes. Why 25 minutes and not more is in the same file.

Every job block also sets `successfulJobsHistoryLimit: 1`. k8up keeps three successful Jobs per type by default, and each one keeps metric series alive in Grafana Cloud.

Every backed-up app also lists the component `restic-read-data-check` from the applications submodule: a monthly CronJob that reads the whole repository back. k8up's `check` never reads a data pack. Why and how: "Monthly read-data check" in `kubernetes/01_infrastructure/k8up/CLAUDE.md`.

Full YAML templates are in `kubernetes/01_infrastructure/k8up/CLAUDE.md`.

By default, k8up backs up every bound PVC in the namespace whose access mode is `ReadWriteOnce` or `ReadWriteMany`. To exclude one, put the annotation `k8up.io/backup: "false"` on the **PVC**. k8up does not read it from pods: on a pod it has no effect.

## Cluster utilities

### Reloader

Reloader (Stakater) triggers a rolling restart of Deployments, StatefulSets, and DaemonSets when a referenced ConfigMap or Secret changes. Workloads opt in via annotation on the pod template.

| Annotation                                            | Effect                                            |
| ----------------------------------------------------- | ------------------------------------------------- |
| `reloader.stakater.com/auto: "true"`                  | Restart on any referenced ConfigMap/Secret change |
| `secret.reloader.stakater.com/reload: "my-secret"`    | Restart only when `my-secret` changes             |
| `configmap.reloader.stakater.com/reload: "my-config"` | Restart only when `my-config` changes             |

Annotations go on the Deployment/StatefulSet/DaemonSet under `spec.template.metadata.annotations`, not on the ConfigMap/Secret itself.

### Reflector

Reflector (Emberstack) automatically mirrors Secrets and ConfigMaps from a source namespace to target namespaces. The source resource must be annotated; Reflector creates and keeps the copies in sync.

Required annotations on the source Secret/ConfigMap:

```yaml
reflector.v1.k8s.emberstack.com/reflection-allowed: "true"
reflector.v1.k8s.emberstack.com/reflection-allowed-namespaces: "ns-a,ns-b"
# Leave reflection-allowed-namespaces empty ("") to allow all namespaces.
```

To have Reflector **auto-create** the mirror without a pre-existing target Secret, also add:

```yaml
reflector.v1.k8s.emberstack.com/reflection-auto-enabled: "true"
reflector.v1.k8s.emberstack.com/reflection-auto-namespaces: "ns-a,ns-b"
```

When used inside a `SopsSecret` template, these annotations are stored as plaintext in git (only `stringData`/`data` values are encrypted) and are visible to Reflector after the SOPS operator creates the underlying Secret.

A common use: annotate the wildcard TLS Secret produced by cert-manager so application namespaces can mount the same certificate without duplicating the `Certificate` resource.

### Application metrics scraping

Grafana Alloy's `prometheusOperatorObjects` feature (`kubernetes/01_infrastructure/grafana-alloy/files/values.yaml`) discovers `ServiceMonitor`/`PodMonitor` CRDs cluster-wide — no namespace or label filter, every app in this homelab is trusted to declare its own monitor.

To onboard an app that exposes a Prometheus-format `/metrics` endpoint, add a `ServiceMonitor` (preferred, when the app has a stable Service) or `PodMonitor` (when scraping pods directly) next to the app's other manifests — `servicemonitor-<app>.yaml` / `podmonitor-<app>.yaml` per the file naming convention below — and wire it into that app's `kustomization.yaml` in alphabetical order.

**Trap:** a `ServiceMonitor`'s `spec.selector.matchLabels` matches the Service's own `metadata.labels` — **not** `spec.selector` (which only selects the backing Pods, a different field entirely). A Service with no `metadata.labels` block will match nothing, and the failure is silent: `kustomize build` and `yamllint` both pass regardless, it only surfaces as missing scrape targets at runtime. Make sure the target Service carries `metadata.labels` matching the ServiceMonitor's selector **in the rendered output** — compare `demo/servicemonitor-demo.yaml` against `demo/service-demo.yaml`, where `metadata.labels.app.kubernetes.io/name: demo` on the Service is what the ServiceMonitor's selector matches, distinct from the Service's own `spec.selector` (also `app.kubernetes.io/name: demo`) used to find the backing Pods.

Reading those two raw files, note that `service-demo.yaml` has **no** `metadata.labels` block at all — the app's `kustomization.yaml` `labels:` transformer supplies it at build time (see "Recommended labels" below). So "the Service must carry `metadata.labels`" is a statement about built output, not about the file on disk. Check with `kubectl kustomize --enable-helm kubernetes/02_applications/demo`, not by eye.

Also note `endpoints[].port` refers to the Service's/Pod's **named port** (e.g. `metrics`), not a raw port number.

**A target that no pod backs cannot go through a ServiceMonitor here.** A selector-less Service needs hand-written `Endpoints` or `EndpointSlice` objects, and Argo CD skips both kinds cluster-wide (`resource.exclusions` in `argocd-cm`). The app still shows Synced and Healthy while the object never reaches the cluster, so the scrape silently has no targets. Scrape such targets from Alloy's own config instead, as "etcd scrape" in `01_infrastructure/grafana-alloy/CLAUDE.md` does.

An app's `PrometheusRule` can also read cluster-standard series from kube-state-metrics, kubelet, cadvisor or node-exporter, but Alloy ships only the metrics on its keep-lists. A rule that reads one not yet listed adds it to that source's `includeMetrics` in `01_infrastructure/grafana-alloy/files/values.yaml`, or the rule never fires. See "Keep-lists" in `01_infrastructure/grafana-alloy/CLAUDE.md`.

## Public exposure (Cloudflare Tunnel + external-dns)

Public internet exposure runs through a Cloudflare Tunnel (`cloudflared`, 2 replicas) to Traefik. Tunnel routing is **git-managed** in the cloudflared ConfigMap (`01_infrastructure/cloudflared/files/config.yaml`): one wildcard ingress rule per public zone (`*.wieseclan.eu.org`, `*.wieseclan.de` → `https://traefik-internal.traefik.svc.cluster.local.:8444`, `noTLSVerify: true`) routes everything to Traefik's `tunnel` entrypoint, so per-app exposure never touches the tunnel config.

**Caution:** the tunnel runs with a token, but its remote configuration is empty ("Published application routes" in the Zero Trust dashboard shows none), which is why the local config file applies. Never add routes in the dashboard — a non-empty remote configuration takes precedence and the git-managed ConfigMap would be silently ignored (cloudflare/cloudflared#633).

**Single source of truth for the tunnel:**

| Item             | Value                                                      |
| ---------------- | ---------------------------------------------------------- |
| Tunnel ID        | `0c7f5b3b-6179-4d8a-beff-954e8e87e37c`                     |
| CNAME target     | `0c7f5b3b-6179-4d8a-beff-954e8e87e37c.cfargotunnel.com`    |
| Public DNS zones | `wieseclan.eu.org`, `wieseclan.de` (Cloudflare, Free plan) |

**To expose an application publicly**, add an IngressRoute with the external-dns target annotation, listed on `websecure` and `tunnel`. The only other step is the router-side DNS entry that keeps home traffic local (split horizon, see the constraints):

```yaml
---
apiVersion: traefik.io/v1alpha1
kind: IngressRoute
metadata:
  name: <app>-public
  namespace: <namespace>
  annotations:
    external-dns.kubernetes.io/target: "0c7f5b3b-6179-4d8a-beff-954e8e87e37c.cfargotunnel.com"
spec:
  entryPoints:
    - websecure
    - tunnel
  routes:
    - match: Host(`<app>.wieseclan.de`)
      kind: Rule
      services:
        - name: <service>
          port: <port>
  tls:
    secretName: <app>-public-tls # cert-manager Certificate, letsencrypt-production issuer
```

external-dns (wave -1, `sources: [traefik-proxy]`) sees the IngressRoute and creates a proxied CNAME for the host pointing at the tunnel. Removing the IngressRoute removes the DNS record (`policy: sync`).

**Constraints:**

- Only first-level subdomains of either zone (`<app>.wieseclan.eu.org`): Cloudflare Universal SSL (Free plan) does not cover deeper levels (`a.b.wieseclan.eu.org`).
- Any DNS record pointing at the tunnel reaches Traefik; the IngressRoute set is the real exposure gate (no matching route → 404).
- **The `tunnel` entrypoint trusts `X-Forwarded-For`**, because only the cloudflared pods can reach it (`network-policies/traefik/networkpolicy-allow-cloudflared-tunnel.yaml`). Cloudflare appends the client address to whatever the client sent, and Traefik appends the cloudflared pod's, so the right-most entry before the proxies is the real client: apps behind it may act on it, for example by banning it. A trusted entrypoint passes client-sent forwarding headers through, so its middleware `strip-client-forwarding` deletes `X-Forwarded-Host`, `-Method`, `-Prefix`, `-Uri`, the two TLS client-cert headers and `X-Real-Ip` (which is therefore absent), and pins `X-Forwarded-Port` to 443; `aliasHeadersStrategy: delete` drops aliases such as `X_Real_Ip`. A header Traefik doesn't manage passes unchanged on every entrypoint, so `websecure` deletes `CF-Connecting-IP` and, with the same `aliasHeadersStrategy`, aliases such as `Cf_Connecting_Ip`: only the tunnel path carries Cloudflare's value. It is served by the ClusterIP Service `traefik-internal`, not the LoadBalancer. Besides cloudflared, processes and hostNetwork pods on a node that runs a Traefik pod reach it too (`allow-own-node`).
- **`wieseclan.de` also holds records the cluster does not manage**, mail among them. external-dns touches only records it owns (TXT registry, prefix `_external-dns.`). If a name already has a record that it does not own, it leaves that record alone and the new hostname never reaches the tunnel; delete the old record by hand first.
- The Cloudflare API token of cert-manager and external-dns needs `Zone: DNS: Edit` on both zones.
- **A public route lists `websecure` and `tunnel`** (split horizon). For main-LAN clients the router's DNS answers the Traefik LB address for every public `*.wieseclan.de` name, so home traffic stays local and one router serves both paths. Never add a second `websecure` route for a public name: Traefik orders routers by rule length and breaks ties arbitrarily, so a copy is either shadowed or wins at random after a reload. The procedure, including the router side, is in the applications submodule's `CLAUDE.md`, "Public apps: split horizon". `demo` follows the same template; only its name is `.eu.org`, which the router does not split.
- **`web` redirects every request to `websecure`** (permanent), standing in for Cloudflare's "Always Use HTTPS" on the home path. No route listens on `web`.
- **`tunnel` redirects visitors who came over plain HTTP** (301, or 308 for a POST) with its entrypoint middleware `redirect-to-https`. Cloudflare passes the visitor's scheme in `X-Forwarded-Proto`, which the entrypoint trusts from the cloudflared pods; a visitor on HTTPS or on a secure WebSocket is not redirected (tested 2026-12-22). It stands in for "Always Use HTTPS" in a zone that has it off: `wieseclan.eu.org` had it off, with SSL mode `flexible` and minimum TLS 1.0 (read 2026-12-22), and its names answered 200 over `http://`. The first request still crosses the internet unencrypted before the redirect; the zone setting stops it at Cloudflare's edge and can be turned on as well.
- **Traefik runs two replicas on different nodes** (required anti-affinity; a PodDisruptionBudget keeps one up during a drain). The tunnel path uses both: cloudflared dials the ClusterIP Service `traefik-internal`. The LAN path uses one: MetalLB announces `192.168.10.40` from a single node, and with `externalTrafficPolicy: Local` only the pod on that node gets the traffic, so the other pod is its standby. When the announcing pod or its node goes, MetalLB moves the address to the other pod's node. Measured on 2026-12-24 by deleting the announcing pod, with a request every 0.2 s from a LAN client: the LAN path failed twice, for 1.2 s and 1.4 s. The second gap came 6 s after the first: MetalLB picks the announcing node from all nodes that have a ready pod, so it moved the address once more when the replacement pod became ready on the third node. The tunnel path lost one request. A node that dies was not tested; MetalLB first has to notice it, which takes longer. `kubectl get servicel2statuses.metallb.io -A` names the announcing node. A rollout puts its surge pod on the third node: with one node down it waits there, while the old pods keep serving.
- **Zone settings of `wieseclan.de`** (dashboard, not in git; read 2026-12-19): Bot Fight Mode **off**: on the Free plan it can't exempt a hostname, and it challenges clients that are no browsers, such as sync clients. JavaScript detections, Browser Integrity Check and Email Obfuscation are **on**; sync, WebDAV and CalDAV clients passed with them (2026-12-19). If a client ever gets a challenge page, turn these off first: JavaScript detections once broke an app's login. Always Use HTTPS is on, SSL mode `strict`, no Cache Rules, and a custom rule blocks verified bots. That rule is the exception to "dashboard, not in git": since 2026-12-30, OpenTofu code in the applications submodule (`cloudflare/`, its `CLAUDE.md` is the runbook) owns the zone's custom WAF rules, and its next apply reverts a dashboard edit to them. Change custom rules there. The other settings in this bullet stay dashboard-managed.
- external-dns reads only the `external-dns.kubernetes.io/` annotation prefix (default since v0.22). The old `external-dns.alpha.kubernetes.io/` prefix is silently ignored, and a Traefik IngressRoute without an explicit `target` annotation yields no DNS record. With `policy: sync`, external-dns then deletes the records it owns, so a dropped annotation takes the hostname offline without any error.
- If the tunnel is ever recreated: update the tunnel token SopsSecret, the table above, and every `external-dns.kubernetes.io/target` annotation (grep for `cfargotunnel.com`). Leave the new tunnel's dashboard routes empty so the git-managed ConfigMap stays authoritative.
- Reloader restarts the cloudflared pods when the ConfigMap changes; routing edits in git go live on the next ArgoCD sync without manual action.

## Network policies

NetworkPolicies are enforced by the Talos-managed `kube-network-policies` container in `kube-system/kube-flannel` (see `01_infrastructure/kube-network-policies/CLAUDE.md`); Flannel alone enforces nothing. Ingress is receiver-owned: every namespace except `kube-system`, `default` and `argocd` carries the baseline (`default-deny-ingress`, `allow-same-namespace`, `allow-own-node`), plus one policy per cross-namespace or host source it needs. `argocd` keeps its upstream policies plus a scoped `allow-own-node`. Infra namespaces live in `01_infrastructure/network-policies/<ns>/`; apps keep theirs next to their manifests (`02_applications/demo/networkpolicy-*.yaml` is the reference).

Rules that are easy to get wrong, all detailed in `01_infrastructure/network-policies/CLAUDE.md`:

- Pod selectors inside a NetworkPolicy use `matchExpressions`. The `labels:` transformer rewrites `matchLabels` peers to the app's own name.
- Select on the labels the pods really carry. An app without the recommended labels (no `labels:` transformer) only has its own, such as `app: <name>`; a selector on `app.kubernetes.io/name` then matches nothing and default-deny cuts the app off.
- Rules match **pod** ports, not Service ports.
- kube-apiserver (webhooks, aggregated APIs) and hostNetwork pods are only matchable by the host-source `ipBlock` set.
- A policy applied by hand before its PR merges gets no ArgoCD tracking annotation if the live object already matches git, because ArgoCD then never syncs it. Check with `kubectl get networkpolicy -A -o json | jq '[.items[] | select(.metadata.annotations["argocd.argoproj.io/tracking-id"] == null)] | length'` (expect 0) and trigger a sync of the app if not.

Verify with `scripts/netpol-probe.sh scripts/netpol-expectations.txt` (expected allow/deny matrix) and `scripts/netpol-coverage.sh` (namespaces missing `default-deny-ingress`, and app namespaces missing `default-deny-egress`). `scripts/netpol-denials.sh [SINCE_TIME]` shows which flows the engine drops, from the live pod logs; Loki has the same denial lines.

**New app that needs MariaDB:** add `netpol.wieseschwarm/mariadb-client: "true"` to its `namespace.yaml`, and an egress policy to MaxScale like `demo/networkpolicy-allow-egress-mariadb.yaml`.

### Egress (app namespaces only)

`demo` and every app namespace of the applications submodule also deny egress; an app deployed into an infra namespace stays egress-open with it. Infra namespaces stay egress-open: `scripts/netpol-coverage.sh` lists them in `egress_exempt`, so a new infra namespace goes there, and a new app namespace fails the check until it has `default-deny-egress`.

- **Baseline:** `01_infrastructure/network-policies/components/egress-baseline/` (submodule copy: `components/networkpolicy-egress-baseline`) holds `default-deny-egress` plus what every app needs: DNS to CoreDNS, the own namespace, and k8up job pods (`k8upjob: "true"`) to the API server on the node IPs (TCP 6443) and to any public address on TCP 443 (for B2).
- **One policy per further destination**, `networkpolicy-allow-egress-<destination>.yaml` next to the app's manifests, such as `demo/networkpolicy-allow-egress-mariadb.yaml`.
- **Internet** comes from the submodule-only component `components/networkpolicy-egress-internet`: TCP 80/443 to `0.0.0.0/0` minus `10.0.0.0/8`, `100.64.0.0/10`, `127.0.0.0/8`, `169.254.0.0/16`, `172.16.0.0/12` and `192.168.0.0/16`, for pods whose template carries `netpol.wieseschwarm/internet: "true"`. Further ports go in a JSON6902 patch in the app's kustomization that appends to `/spec/egress/0/ports`. Pods opt in by label, not by a `podSelector` patch, because a patch whose target matches nothing still builds: the policy would keep `podSelector: {}` and put the whole namespace online, while a missing label only cuts the pod off. No public namespace uses it, hence no public copy.
- **Every egress policy carries `netpol.wieseschwarm/direction: egress`.** Rollback for one namespace: `kubectl -n <ns> delete networkpolicy -l netpol.wieseschwarm/direction=egress`. ArgoCD re-creates them on its next sync. For a lasting rollback, first remove `spec.syncPolicy.automated` top-down, because each parent self-heals its children: `apps-of-apps`, then `applications` (submodule apps only), then the app's own Application. The emergency procedure in `01_infrastructure/kube-network-policies/CLAUDE.md` has the commands.
- **Applying ahead of a merge:** apply only objects ArgoCD does not own yet. Re-applying one it owns strips its tracking annotation. For a namespace's first egress rollout that is every egress policy: `kubectl kustomize <dir> | yq 'select(.metadata.labels["netpol.wieseschwarm/direction"] == "egress")' | kubectl apply -f -`.

**Tooling:** `scripts/netpol-egress-inventory.sh <ns-regex> <minutes> <outfile>` (needs `TALOSCONFIG`) samples conntrack on the nodes and lists what a namespace's pods dial. It reads conntrack because the engine only logs packets of pods some policy selects. Run it before the egress policies exist, while the app works normally, so every feature's connections show up. `scripts/netpol-egress-probe.sh <ns> <pod-selector> <file>` checks `ALLOW|DENY <host> <port>` lines from an ephemeral container inside the app's pod, so it tests that pod's own policies. Each app keeps its lines in `policies/netpol-egress-expectations.txt`.

### LAN-only routes

A LAN-only IngressRoute (`*.wieseschwarm.lan`) references the `lan-clients-only` Middleware from `01_infrastructure/traefik/config/`:

```yaml
middlewares:
  - name: lan-clients-only
    namespace: traefik
```

It admits only `192.168.10.0/24` and `192.168.67.0/24` and answers everyone else with 403. That includes pod-network pods via both the LB IP and the ClusterIP (tested from all nodes). hostNetwork pods and node processes get 403 as well (tested 2026-12-17 from all three nodes), so whatever dials from a node needs the app's Service address instead. LAN access relies on Traefik's LoadBalancer Service keeping `externalTrafficPolicy: Local`: with `Cluster`, LAN clients arrive masqueraded to a node address and get locked out. `IPAllowList` keys on the peer address, not on `X-Forwarded-For`, so a spoofed header changes nothing. LAN-only routes stay on `websecure` and never list `tunnel`. Public routes don't use the middleware. To check a route, `curl` it from a short-lived pod (403) and from a LAN client (works); the plan-application skill, Step 4.4, has the commands.

## Database provisioning (native MariaDB CRDs)

See `kubernetes/01_infrastructure/mariadb-operator/CLAUDE.md` for the full `Database`, `User`,
and `Grant` CR patterns used to provision per-application MariaDB databases.

## Resource requests and limits

**Set CPU requests. Do not set CPU limits.** A request becomes a CFS _share_, which only matters
under contention and still protects neighbouring pods. A limit becomes a CFS _quota_, which throttles
the container even when the node has idle CPU going spare. Omitting the limit lets a pod burst into
unused capacity at nobody's expense — the right trade on a 3-node homelab whose load is bursty and
whose nodes are mostly idle.

**Memory is the opposite: always set both.** Memory is incompressible, so a pod cannot be squeezed
back down to its request; without a limit a leak takes the whole node with it. CPU throttling is a
performance problem, unbounded memory is an availability one.

| Resource | `requests` | `limits`                     |
| -------- | ---------- | ---------------------------- |
| `cpu`    | required   | omit unless a reason applies |
| `memory` | required   | required                     |

Reasons that do justify an explicit CPU limit — state the reason inline where you set it:

- The workload needs QoS class `Guaranteed`, which requires `requests == limits` for **both** cpu and
  memory on **every** container in the pod. Nothing in this cluster qualifies today: all pods are
  `Burstable` or `BestEffort`. Note `Guaranteed` is evicted last under node pressure, so this is the
  one case where dropping the CPU limit has a real cost.
- A known-runaway process that must be capped rather than allowed to saturate a node.

**kube-linter does not stand in the way.** Its `unset-cpu-requirements` check is enabled by default
but inspects only the _request_ — verified against v0.8.3, whose failure text reads
`has cpu request 0`. A container with a CPU request and no CPU limit lints clean, so no
`ignore-check.kube-linter.io/...` annotation is needed. Dropping the _request_ does fail the hook.

No `LimitRange` exists in any namespace, so nothing injects a default CPU limit behind your back.
Adding one would silently defeat this convention.

**Infra charts set both as well, in their values file** (since 2026-12-24): ArgoCD (two kustomize
patches in `00_bootstrap/argocd/`), cert-manager, external-dns, the MariaDB operator, MetalLB's
controller, the Alloy operator and kube-state-metrics, Reflector, Reloader, the SOPS operator and
VPA. A chart's default is no request at all. Such a pod is `BestEffort`: the first to be killed
when a node runs short of memory, and counted as zero by the scheduler. The sizes come from the
peak since 2026-12-20: the request at or above it, the limit at three times it or more.

Still without: Piraeus, the MetalLB speaker and `frr-k8s` DaemonSets, node-exporter and the Alloy
collectors' main container. MetalLB's status cleaner is among them because its only key
(`frr-k8s.frrk8s.resources`) also sets the `frr-k8s` DaemonSet's controller container.

**VPA interaction:** every workload here carries a `VerticalPodAutoscaler` with
`updateMode: "InPlace"`. VPA scales requests, and with no CPU limit present there is no
limit-to-request ratio for it to preserve, leaving `resourcePolicy.containerPolicies[].maxAllowed.cpu`
as the single effective ceiling. Simpler, and the intended behaviour.

For memory there is a limit, so every container policy also sets `controlledValues: RequestsOnly`:
the limit stays what the manifest says. With the default the VPA keeps the limit-to-request ratio
and rewrites the limit with each recommendation. A policy's `minAllowed` is the container's floor;
the recommender's own minimum of 250 MiB per pod is lowered to 8 MiB. Both, with their reasons:
`01_infrastructure/vpa/CLAUDE.md`, "Requests only, and the recommender's minimum".

`02_applications/demo/deployment-demo.yaml` predates this convention and still sets CPU limits, as do
some manifests in the applications submodule. They are not being retrofitted; new work follows the
table above.

## Non-root workloads

Never run a container as root just to bind a privileged port (< 1024). Use the
`net.ipv4.ip_unprivileged_port_start` sysctl in the pod `securityContext` instead:

```yaml
securityContext:
  runAsNonRoot: true
  runAsUser: 101 # uid the image expects (101 = nginx in nginx:alpine)
  runAsGroup: 101
  fsGroup: 101 # group-chowns PVCs and emptyDirs so the uid can write
  sysctls:
    - name: net.ipv4.ip_unprivileged_port_start
      value: "80"
```

The sysctl is namespaced and "safe" (Kubernetes >= 1.22): the kubelet allows it
without an allowlist, and no privileged container or capability is needed.

Combine with `readOnlyRootFilesystem: true` in each container's
`securityContext`, mounting `emptyDir` volumes over paths the image writes at
runtime (for stock nginx: `/var/cache/nginx` for the compile-time temp paths
and `/run` for the pid file). `02_applications/demo/deployment-demo.yaml` is
the reference example.

**A pod that mounts host paths needs a uid of its own.** Talos runs etcd as uid 60, the
kube-apiserver as 65534, the controller manager as 65535 and the scheduler as 65536
(`pkg/machinery/constants/constants.go`, v1.15.0), and each reads its keys and config from the
host as that uid. 65534 is also the "nobody" default of many charts and images. A pod with one
of these uids and a host path above those files (`/`, `/system`, `/var/lib`) can read them
without being root. Give such a pod an unused uid, as the node exporter has
(`01_infrastructure/grafana-alloy/CLAUDE.md`, "Node exporter uid"). Without a host path the
shared number is harmless: the pod never sees the files.

The kube-linter pre-push hook enforces this via the `run-as-non-root` and
`no-read-only-root-fs` checks. kube-linter's `unsafe-sysctls` check
blanket-flags all `net.*` sysctls, including this one — Kubernetes-safe
sysctls need a per-object ignore annotation:

```yaml
metadata:
  annotations:
    ignore-check.kube-linter.io/unsafe-sysctls: >-
      net.ipv4.ip_unprivileged_port_start is a safe namespaced sysctl
      (Kubernetes >= 1.22)
```

### seccompProfile is already the cluster default

Do **not** add `seccompProfile: { type: RuntimeDefault }` to new workloads. Talos enables the
kubelet's `defaultRuntimeSeccompProfileEnabled` by default, so every pod that omits
`seccompProfile` already receives `RuntimeDefault` — an explicit block is redundant here. See
`talos/CLAUDE.md`, "Security defaults inherited from Talos".

A few existing manifests set it explicitly. That is harmless and not being retrofitted, but it is
not the pattern to copy, and its absence elsewhere is not a gap to fix. Nothing enforces either
choice: kube-linter has no seccomp check in its default set, so this convention is the only thing
keeping it consistent.

The one case where an explicit block earns its place is a manifest intended to run somewhere other
than this cluster, where the default cannot be assumed. No manifest in this repo is.

## Security feature gates

Two security-related kubelet feature gates are enabled cluster-wide (see `talos/CLAUDE.md` for the full gate table).
Both are opt-in per workload — enabling the gate does not change existing pod behavior.

### UserNamespacesSupport

Runs pod processes inside a Linux user namespace so that UID 0 inside the container maps to an
unprivileged host UID. Requires kernel ≥ 6.3 (Talos default kernel qualifies). Opt in per pod:

```yaml
spec:
  hostUsers: false # top-level pod spec field, not in securityContext
```

Combine with `runAsNonRoot: true` in `securityContext` for defense in depth: user namespaces
protect against container-escape exploits; `runAsNonRoot` prevents privilege escalation inside
the container.

**Verified on this cluster (2026-10-15):** `hostUsers: false` works on all three nodes, including
pods that mount `piraeus-replicated` volumes, on nodes with and without a local replica. The nodes
have no `/etc/subuid` or `/etc/subgid`, and the kubelet does not need them; the requirement is the
`user.max_user_namespaces` sysctl described in `talos/CLAUDE.md`.

Volume mounts are ID-mapped: a file written as uid N inside the pod is stored as uid N on disk,
exactly as without a user namespace. Two consequences:

- Existing data keeps working when a workload switches to or from `hostUsers: false`. No `chown`
  is needed for the switch.
- A process running as root inside the pod creates root-owned files on the volume, although it is
  unprivileged on the host. Keep setting `runAsNonRoot: true`.

### RecursiveReadOnlyMounts

Makes `readOnly: true` volume mounts kernel-recursively read-only (sets `MS_REC` on the bind
mount), blocking bind-mount-based escape paths inside the container. Requires kernel ≥ 5.12.
Opt in per volume mount:

```yaml
volumeMounts:
  - name: config
    mountPath: /etc/app
    readOnly: true
    recursiveReadOnly: Enabled # or IfPossible to tolerate older kernels
```

`Enabled` fails the pod if the kernel does not support it. `IfPossible` silently falls back.
Use `Enabled` for new workloads; `IfPossible` only when the manifest must run on clusters
without this gate.

## Service account tokens

App pods set `automountServiceAccountToken: false` in the pod template unless they call the
Kubernetes API; `02_applications/demo/deployment-demo.yaml` is the reference. A mounted token gives
whoever takes over the pod an authenticated identity at the API server, and the app has no use for
it. Set it per workload, not on the namespace's `default` ServiceAccount, which Kubernetes creates
by itself and git does not manage. k8up's job pods keep their token: they exec into the app pods
through the API.

Check: `kubectl -n <ns> get pod <pod> -o jsonpath='{.spec.volumes[*].name}'` must not list a
`kube-api-access-*` volume.

## Secrets (SopsSecret)

Files containing `SopsSecret` CRDs **must** be named `sopssecret-<descriptive-name>.yaml` (e.g. `sopssecret-cloudflare-token.yaml`).

`.sops.yaml` has a dedicated rule matching `sopssecret-.*\.yaml` that encrypts only `stringData` and `data` keys — the actual secret values within `spec.secretTemplates[*]`. Non-sensitive fields like template names and labels remain readable in git. Files that do not match this pattern fall through to the generic rule, which also encrypts only `data`/`stringData` — sufficient for SopsSecrets since those keys are the same ones that carry the secrets.

The SOPS operator (in `sops-secrets-operator` namespace) decrypts them at runtime using the age key mounted from secret `sops-age-key`.

**NEVER run `sops --decrypt` or any equivalent command to read secret contents.** If a secret file needs to be modified (e.g. adding a field or label), tell the user exactly what change is needed and let them perform the decryption, editing, and re-encryption themselves.

## Recommended labels

Every object in `kubernetes/02_applications/<app>/` **must** carry Kubernetes' [recommended labels](https://kubernetes.io/docs/concepts/overview/working-with-objects/common-labels/) under `metadata.labels`. This repo uses a minimal 3-label subset — `component`, `part-of`, and `version` are skipped by default since on a single-component app they'd just repeat the app name with no disambiguating value; add them only when an app actually has multiple components or a real version to track.

**Preferred: apply them via the app's `kustomization.yaml` `labels:` transformer, not by hand-editing every resource file.** This keeps the label set DRY and impossible to get out of sync across files. Split it into two entries so the selector rule below is enforced automatically instead of relying on every file being edited correctly by hand:

```yaml
labels:
  - pairs:
      app.kubernetes.io/name: <app>
    includeSelectors: true
    includeTemplates: true
  - pairs:
      app.kubernetes.io/instance: <app>
      app.kubernetes.io/managed-by: argocd
    includeSelectors: false
    includeTemplates: true
```

Once the app's `kustomization.yaml` declares this, **do not hand-write `metadata.labels` on individual resource files** — the transformer supplies them everywhere. The one exception is `app.kubernetes.io/component` in an app with more than one workload (see the multi-workload paragraph below).

Selector fields are the exception, and three of them stay explicit on purpose. Kustomize _can_ synthesize `Deployment.spec.selector.matchLabels` and `Service.spec.selector`, but `k8svalidate` and `kube-linter` both validate these files **standalone**, never through a kustomize build:

| Field                                      | Why it stays explicit                                                                                                                  |
| ------------------------------------------ | -------------------------------------------------------------------------------------------------------------------------------------- |
| `Deployment.spec.selector.matchLabels`     | Schema-required; a raw file without it is invalid, so `k8svalidate` fails                                                              |
| `Deployment.spec.template.metadata.labels` | Without it, `kube-linter`'s `mismatching-selector` sees an empty pod template                                                          |
| `Service.spec.selector`                    | A raw Service with no selector trips `kube-linter`'s `dangling-service`                                                                |
| `ServiceMonitor`/`PodMonitor` selectors    | `includeSelectors` only rewrites **built-in** GVK selector paths, never CRD ones — kustomize will never synthesize these, built or not |

Declare only `app.kubernetes.io/name` at those sites, plus `app.kubernetes.io/component` in an app with more than one workload; the transformer adds the other two. That duplication is intentional and renders to the same value the transformer would produce, so it costs nothing.

`kubernetes/02_applications/demo/` is the reference example — `kustomization.yaml` for the transformer, and `deployment-demo.yaml` / `service-demo.yaml` / `servicemonitor-demo.yaml` for the four explicit sites above.

**Exception: SopsSecret files.** SOPS computes a MAC over the _entire_ decrypted document tree — not just the fields matched by `encrypted_regex` — specifically to detect tampering with plaintext fields too. Confirmed the hard way: hand-editing a `SopsSecret`'s plaintext `metadata.labels` after encryption (even though `labels` sits outside `encrypted_regex: ^(stringData|data)$`) broke MAC verification and made the file fail to decrypt. **Never hand-edit any field in an already-encrypted SopsSecret file, plaintext or not** — the repo's existing "never `sops --decrypt`" rule (see "Secrets" above) implicitly covers this, but it's easy to assume non-`encrypted_regex` fields are safe to touch directly. They are not. If a SopsSecret needs new labels, either add them before the first encryption, or decrypt → edit → re-encrypt properly.

The kustomize `labels:` transformer _itself_ is safe to apply over a `SopsSecret`, despite relabeling the rendered object before the SOPS operator reads it back. `demo/sopssecret-demo-k8up-b2.yaml` and `demo/sopssecret-demo-mariadb-user.yaml` carry no `metadata.labels` of their own and take all three labels from the transformer. So a `SopsSecret` does **not** need to be kept out of the transformer's reach, and new ones should not carry a manual label block.

To strip a manual label block from a `SopsSecret` that already has one, go through decrypt → edit → re-encrypt. Do not delete the lines in the encrypted file: that is the hand-edit hazard above, and it will break decryption. If you would rather not touch it at all, leaving the manual block in place is harmless — the transformer adds identical labels on top, a no-op.

**Re-encrypting can reformat the file and break `yamllint`.** Depending on the `sops` version and invocation, the round-trip may drop the leading `---` and emit inconsistent nesting (4 spaces at the outer levels, 2 for nested scalars). `document-start` is `level: error` here and `indentation` is `spaces: consistent`, so the commit gets rejected. Run `pre-commit run yamllint --files <the-file>` after any re-encrypt, and compare against an untouched `sopssecret-*.yaml` for the expected shape.

Fixing that formatting by hand is safe, and this is confirmed, not inferred: re-adding `---` and re-indenting were both verified to leave decryption working. SOPS MACs the decrypted _value tree_, and document-start markers and indentation are framing rather than values, so they fall outside it. This does **not** soften the rule above — editing a plaintext _field_ such as `metadata.labels` does break the MAC. Framing, yes; content, never.

One trap when re-indenting: shift **every** line of a block scalar by the same amount. `sops.age[].enc` is a literal block (`|`), so YAML strips the common leading indentation — a uniform shift is a no-op, but indenting some lines more than others injects real leading whitespace into the age key and decryption fails. Verify with `yq -r '.sops.age[0].enc' <file> | head -2` and confirm the parsed lines start flush at `-----BEGIN AGE ENCRYPTED FILE-----`.

`kubernetes/02_applications/demo/` was migrated to the transformer and is now the reference example, `SopsSecret` files included. The migration was verified label-neutral by diffing `kubectl kustomize` output before and after: identical for the plain manifests, and for the re-encrypted `SopsSecret` files the only differences were ciphertext churn (`enc`, `mac`, `lastmodified`, and the re-encrypted `stringData` values) with no label lines among them. That diff is the check worth repeating on any similar migration — it is what distinguishes a pure refactor from an accidental change to a live object. Hand-writing labels on every file still works if you find an app doing it, but new apps use the transformer.

**Selectors use `app.kubernetes.io/name` only** (plus the component in a multi-workload app, next paragraph) — never `/instance` or any other recommended label. `Deployment.spec.selector.matchLabels`, `Service.spec.selector`, and `ServiceMonitor`/`PodMonitor` `spec.selector.matchLabels` (see "Application metrics scraping" above) all key on `app.kubernetes.io/name: <app>` alone; the pod template and every other object's `metadata.labels` still carry the full 3-label set.

**An app with more than one workload adds `app.kubernetes.io/component` to its selectors.** The transformer stamps one `name` on everything in the folder, so the name alone selects the pods of every workload there: a Service would balance across all of them, and a `podSelector`, a VPA target or `kubectl exec deploy/<name>` could reach the wrong pod. Give each workload its own component value (for example `server` and `worker`). Hand-write it under `metadata.labels` of that workload's own objects (Deployment, Service, VPA, PVC) and in its pod template, because the transformer can only stamp one value per folder. Then name it next to `name` in the workload's Deployment and Service selectors, in its `ServiceMonitor`/`PodMonitor` selector, and in every NetworkPolicy `podSelector` that means this one workload. Objects that belong to the app as a whole (ConfigMaps, rules, SopsSecrets) get no component. `/instance` stays out of selectors here too.

**`Deployment.spec.selector.matchLabels` is immutable once the Deployment exists in the cluster.** Setting this correctly from the start (new apps: use `/plan-application`, which does this by default) avoids the problem entirely. Retrofitting labels onto an **already-deployed** app that needs to change its selector requires deleting the live Deployment so ArgoCD recreates it fresh — `kubectl apply`/ArgoCD sync will otherwise fail with an immutable-field error. Do it in this order:

1. Merge while the old Deployment still runs. ArgoCD applies the rest of the change and its sync fails on the Deployment's selector; once its retries are used up, it does not sync that revision again by itself. Wait until `kubectl -n argocd get application <app> -o jsonpath='{.status.operationState.syncResult.revision} {.status.operationState.phase}{"\n"}'` shows the merge commit and `Failed`.
2. Delete the Deployment and start a sync of the merge commit:

```bash
kubectl delete deployment <app> -n <app>
kubectl -n argocd patch application <app> --type merge \
  -p '{"operation":{"initiatedBy":{"username":"<you>"},"sync":{"revision":"<merge-sha>"}}}'
```

The app is unreachable from the merge until the new pods are ready: its Service already selects the new label, which the old pods do not carry. Do not pause the Application with `argocd.argoproj.io/skip-reconcile` around the merge instead. On 2026-11-18 ArgoCD resumed from its cached pre-merge revision, recreated three Deployments with the old selector, and the apps stayed down until they were deleted and synced again.

Adding a second workload to an already-deployed app is such a retrofit: the first workload's selector gains the component. Commands, scripts and probe files that selected its pods by name alone need the component from then on, or they pick either workload's pod.

The monthly read-data check (see "Backups (k8up)") is such a second workload: its pod carries the app's `name` and the component `restic-read-data-check`. So every app with a k8up `Schedule` hand-writes a component on its main workload from the start, `server` unless the app has names of its own. In the applications submodule, `components/restic-read-data-check/files/check-selectors.sh <app>` lists every selector that would also select the check pod; it must print nothing. `demo` has an inert Schedule and no check, so it still shows the single-workload form.

`Service.spec.selector` is mutable but must keep matching a label the pod template actually carries — update both in the same commit.

`kubernetes/02_applications/demo/` is the reference example (`deployment-demo.yaml`, `service-demo.yaml`, `servicemonitor-demo.yaml`).

## File naming conventions

All YAML files in `kubernetes/` follow `<kind>-[patch-]<descriptive-name>.yaml`:

| Part                 | Rule                                                                                                                                       |
| -------------------- | ------------------------------------------------------------------------------------------------------------------------------------------ |
| `<kind>`             | Lowercased Kubernetes `kind` verbatim — `configmap`, `application`, `ingressroute`, `linstorsatelliteconfiguration`, etc. No abbreviation. |
| `-patch-`            | Added after `<kind>` when the file is a Kustomize strategic-merge or JSON6902 patch.                                                       |
| `<descriptive-name>` | Kebab-case; typically matches `metadata.name` of the contained resource.                                                                   |

`kustomization.yaml` is excluded — it is the Kustomize entry point, not a resource file.

The `sopssecret-*` prefix satisfies both this convention and the `.sops.yaml` encryption rule (see Secrets section above).

**Kustomization lists:** `resources` and `patches` lists in `kustomization.yaml` files must be sorted alphabetically within their logical groups. Sort by the filename **without** the `.yaml` extension, so a name that is a prefix of another comes first: `certificate-wildcard.yaml` before `certificate-wildcard-lan.yaml` (plain byte-wise sort of the full filename would order them the other way around, since `-` < `.`). The wave sections in `kubernetes/kustomization.yaml` are logical groups — sort within each group, not across groups.

**ConfigMap data:** Keys in `data:` blocks of `ConfigMap` files must be sorted alphabetically.

### Non-manifest files: files/ and policies/

A directory with a `kustomization.yaml` holds Kubernetes manifests, that `kustomization.yaml` and
docs (`CLAUDE.md`, `README.md`). Everything else goes into a subdirectory:

| Directory   | Holds                                                                                                                                                                     | Example                                                        |
| ----------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------- | -------------------------------------------------------------- |
| `files/`    | Every file that is not a Kubernetes manifest: scripts and payloads a generator loads, Helm values, their tests, helpers you run by hand. YAML that is not a manifest too. | `mariadb-operator/config/files/mariadb-backup-cleanup.sh`      |
| `policies/` | The NetworkPolicy probe lists `netpol-egress-expectations*.txt` and `netpol-expectations.txt`                                                                             | `02_applications/demo/policies/netpol-egress-expectations.txt` |

- **Next to the `kustomization.yaml` or `application-*.yaml` that loads the file**, since kustomize
  refuses files outside its root. A file nothing loads sits next to the app's top-level
  `kustomization.yaml`. No subdirectories inside `files/` or `policies/`.
- **A ConfigMap value that is a file goes into `files/`, whatever its length:** a script, a YAML,
  TOML or `.conf` config, a CSV policy, `known_hosts`, a dotenv file. There it keeps its real name
  and extension, so editors highlight its syntax and a search by extension finds it. A
  `configMapGenerator` entry loads it. Keep the hash suffix, so kustomize rewrites the references
  and a content change rolls the pods. Set `options.disableNameSuffixHash: true` only when
  something kustomize cannot rewrite names the ConfigMap: a Reloader annotation, or a ConfigMap
  ArgoCD owns by name (`argocd-cm`, `argocd-rbac-cm`, generated with `behavior: merge`).
- **Plain configuration stays in the ConfigMap manifest**, even a value over several lines:
  environment-style keys and flags (`LOG_LEVEL`, `server.insecure`) or a folded list. A value
  written as a `|` block, ending in a newline, is usually a file in disguise.
- **Other inline content over about 5 lines gets its own file:**
  - A container script: `files/<name>.sh` (or `.py`) in a generated ConfigMap, mounted read-only
    at `/scripts`, run as `[sh, /scripts/<name>.sh]`.
  - Helm values: `files/values.yaml` next to the `application-*.yaml`, read through a source with
    `ref: values` and `valueFiles: [$values/kubernetes/<path>/files/values.yaml]`. Every Helm
    Application does this, short values too.
  - A kustomize inline `patch:`: a `<kind>-patch-<name>.yaml` file, not in `files/`.
  - Stays inline: PromQL `expr` and other fields nothing can load from a file, and SopsSecret data.
- **Moving a file into `files/` changes no manifest:** a generator keys a file by its basename, so
  `files: [files/healer.py]` still renders the key `healer.py`.
- **k8svalidate and kube-linter skip `/files/` and patch files.**
- **The `files-dir` pre-commit hook** fails on any non-YAML file under `kubernetes/` outside
  `files/` and `policies/`, docs excepted. It goes by extension and line counts are up to you:
  non-manifest YAML in the wrong place and long inline content pass it.
- **Not covered:** repo tooling outside `kubernetes/` (`scripts/`, `talos/`, `.github/`, `.claude/`).
  The applications submodule also exempts `images/` (Docker build contexts) and the repo tooling at
  its root (`renovate.json`, `.gitignore`).

## Build commands

```bash
# Build the full kubernetes/ tree (resolves Helm charts)
kubectl kustomize --enable-helm kubernetes/

# Build a specific component
kubectl kustomize --enable-helm kubernetes/01_infrastructure/cert-manager/config

# Validate all manifests (pre-push hook — excludes *-patch.yaml)
pre-commit run k8svalidate --all-files
```

Always use `--enable-helm`; without it, Helm-sourced resources are silently omitted.

## Pre-merge checklist

Before merging to `main`, update every `targetRevision` from the feature branch to `main`:

- `application-apps-of-apps.yaml`
- All child `application.yaml` files that reference this repo as source, including each Helm Application's `ref: values` source (it is what makes ArgoCD read a branch's `files/values.yaml`)

Run `grep -r "targetRevision" kubernetes/` to find all occurrences.
