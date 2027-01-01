# CLAUDE.md

Helm chart Application at wave -3. Namespace: `vpa`. Wave -3 is required because VPA installs the `VerticalPodAutoscaler` CRD; wave -2 config apps may create VPA objects and would fail if the CRD is not yet registered.

VPA (Vertical Pod Autoscaler) automatically recommends — and optionally adjusts — CPU and
memory requests for running workloads based on observed usage. It consists of three controllers:

| Controller            | Role                                                                 |
| --------------------- | -------------------------------------------------------------------- |
| **Recommender**       | Watches container usage via the metrics API; stores recommendations  |
| **Updater**           | Evicts pods when their requests deviate from recommendations         |
| **Admission webhook** | Mutates pods at creation to inject VPA-recommended resource requests |

## How to use VPA for a workload

Create a `VerticalPodAutoscaler` object in the same namespace as the target Deployment.
Start with `updateMode: "Off"` to collect recommendations without touching pods:

```yaml
---
apiVersion: autoscaling.k8s.io/v1
kind: VerticalPodAutoscaler
metadata:
  name: my-app
  namespace: my-namespace
spec:
  targetRef:
    apiVersion: apps/v1
    kind: Deployment
    name: my-app
  updatePolicy:
    updateMode: "Off"
  resourcePolicy:
    containerPolicies:
      - containerName: "*"
        controlledValues: RequestsOnly
        minAllowed:
          cpu: 10m
          memory: 32Mi
        maxAllowed:
          cpu: "2"
          memory: 2Gi
```

## Update modes

| Mode                | Effect                                                                                                                                                                                              |
| ------------------- | --------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `Off`               | Recommendations computed and stored; nothing applied                                                                                                                                                |
| `Initial`           | Requests set at pod creation only; no evictions                                                                                                                                                     |
| `Recreate`          | Requests set at creation + pods evicted when recommendations drift                                                                                                                                  |
| `InPlaceOrRecreate` | **Default for active management.** Resizes containers in-place first; falls back to eviction only when in-place resize is not possible (Kubernetes ≥ 1.33 with `InPlacePodVerticalScaling` enabled) |
| `Auto`              | Alias for `InPlaceOrRecreate` in recent VPA versions; prefer explicit `InPlaceOrRecreate`                                                                                                           |

## Viewing recommendations

After 24–48 hours of data collection:

```bash
kubectl describe vpa my-app -n my-namespace
```

Look for the `Recommendation` section. When satisfied with the values, promote to
`updateMode: "InPlaceOrRecreate"` — it resizes in-place first and only evicts as
a fallback, making it the preferred active mode for all workloads.

## Requests only, and the recommender's minimum

Every container policy here sets `controlledValues: RequestsOnly` and its own `minAllowed`.

- **Requests only.** With the default, `RequestsAndLimits`, the VPA keeps the manifest's
  limit-to-request ratio and rewrites the limit with every recommendation, so the limit in git
  says nothing. Until 2026-12-22 a cache pod with 256Mi in git ran with a 2000Mi limit that way.
  With `RequestsOnly` the limit is what the Deployment says, and the VPA caps a recommendation
  at it.
- **The recommender's minimum is out of the way.** The recommender never goes below a minimum
  per pod, split evenly over the pod's containers: 250 MiB of memory and 25m CPU by default. The
  memory minimum is 8 MiB here (`--pod-recommendation-min-memory-mb` in `files/values.yaml`).
  That is below the 10 MB its histogram resolves, so it no longer decides anything. A policy's
  `minAllowed` is the container's floor: set it to what the container needs when idle. The CPU
  minimum keeps its default; 25m per pod costs nothing.
- **Never lower the minimum while a VPA still controls limits.** The same ratio then shrinks
  them: a container with a 32Mi request and a 128Mi limit in git that uses 5 MiB would get a
  limit of about 20Mi.
- **Sizing a limit:** three times the measured peak or more, with the right-sizing queries in
  `grafana-alloy/CLAUDE.md`. Grafana keeps the memory series only since 2026-12-20.

## File naming

VPA object files follow the standard convention: `verticalpodautoscaler-<name>.yaml`.
