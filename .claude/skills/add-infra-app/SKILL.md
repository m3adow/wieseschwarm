---
name: add-infra-app
description: Add a new infrastructure Application to kubernetes/01_infrastructure/ following repo conventions. Guides through: pattern selection (Helm+config vs. single-app vs. config-only), wave assignment, directory/file creation, root kustomization.yaml update, and optional SopsSecret setup.
---

You are helping add a new infrastructure component to the `kubernetes/01_infrastructure/` directory. Follow these steps in order.

## Step 1: Gather requirements

Ask the user (if not already provided via $ARGUMENTS):

1. **Component name** — e.g., `prometheus`, `external-dns`
2. **Pattern** — which fits best?
   - **Helm + config** (most common): Helm chart installs the operator; separate `config/` Application manages CRs. Use when the chart installs CRDs or an operator that custom resources depend on.
   - **Helm only**: Single Application, values in `files/values.yaml`. Use for simple components with no custom CRs.
   - **Config only**: Single Application pointing to a `kustomization.yaml` with plain manifests. Use when no Helm chart is involved.
3. **Helm chart details** (if using Helm): repo URL, chart name, version constraint (e.g., `1.x`)
4. **Namespace** — what namespace should the component live in?
5. **Wave** — what sync wave? Refer to `kubernetes/CLAUDE.md` wave table. Infrastructure uses negative waves. Use wave -3 only for operators whose CRDs are consumed by wave -2/-1 resources, with the component's config at wave -2. Simple operators that install no CRDs, or whose CRDs nothing else depends on, belong at wave -2, not wave -3. If it depends on cert-manager or MetalLB, use wave -2 or later.
6. **Secrets needed?** — does this component require any sensitive config (API keys, tokens)? If yes, a `SopsSecret` will be needed.

## Step 2: Create the directory structure

Based on the chosen pattern:

### Helm + config pattern

```
kubernetes/01_infrastructure/<name>/
  application.yaml          # Helm chart Application
  files/
    values.yaml             # Helm values, read through the $values source
  config/
    application.yaml        # Config Application
    kustomization.yaml      # References all config resources
    <resource>.yaml         # CRs, ConfigMaps, etc.
    files/                  # Scripts and payloads a configMapGenerator loads
```

### Helm only

```
kubernetes/01_infrastructure/<name>/
  application.yaml          # Helm chart Application
  files/
    values.yaml             # Helm values, read through the $values source
```

Scripts, config payloads and Helm values never sit inline or loose next to manifests: see
"Non-manifest files" in `kubernetes/CLAUDE.md` (inline content over about 5 lines gets its own file).

### Config only

```
kubernetes/01_infrastructure/<name>/
  application.yaml          # Application pointing to this directory
  kustomization.yaml        # References all resources
  <resource>.yaml
```

## Step 3: Write the Application manifest(s)

Use these templates. All YAML documents must start with `---`.

### Helm Application template

```yaml
---
apiVersion: argoproj.io/v1alpha1
kind: Application
metadata:
  name: <name>
  namespace: argocd
  annotations:
    argocd.argoproj.io/sync-wave: "<wave>"
spec:
  project: default
  sources:
    - repoURL: <helm-repo-url>
      chart: <chart-name>
      targetRevision: <version-constraint>
      helm:
        releaseName: <name>
        valueFiles:
          - $values/kubernetes/01_infrastructure/<name>/files/values.yaml
    - repoURL: git@github.com:m3adow/wieseschwarm.git
      targetRevision: main
      ref: values
  destination:
    server: https://kubernetes.default.svc
    namespace: <namespace>
  syncPolicy:
    automated:
      prune: true
      selfHeal: true
    syncOptions:
      - CreateNamespace=true
```

### Config Application template (git source)

```yaml
---
apiVersion: argoproj.io/v1alpha1
kind: Application
metadata:
  name: <name>-config
  namespace: argocd
  annotations:
    argocd.argoproj.io/sync-wave: "<wave+1>"
spec:
  project: default
  source:
    repoURL: git@github.com:m3adow/wieseschwarm.git
    targetRevision: main
    path: kubernetes/01_infrastructure/<name>/config
  destination:
    server: https://kubernetes.default.svc
    namespace: <namespace>
  syncPolicy:
    automated:
      prune: true
      selfHeal: true
    syncOptions:
      - CreateNamespace=true
```

**Important:** when working on a feature branch, set the git sources' `targetRevision` (the config Application's, and the Helm Application's `ref: values` source, or ArgoCD keeps reading `main`'s values) to that branch for testing and change it back to `main` before merging — see the pre-merge checklist in `kubernetes/CLAUDE.md`.

**ServerSideApply:** do NOT add `- ServerSideApply=true` to `syncOptions` by default — see "ArgoCD syncOptions" in `kubernetes/CLAUDE.md`. Opt in only when the chart installs CRDs too large for client-side apply (annotation size limit), and pair it with the `argocd.argoproj.io/compare-options: ServerSideDiff=true` annotation (see `k8up/CLAUDE.md` for a documented example).

## Step 4: Write the config kustomization.yaml (if using config/)

```yaml
---
apiVersion: kustomize.config.k8s.io/v1beta1
kind: Kustomization
resources:
  - <resource>.yaml
```

## Step 5: Handle secrets (if needed)

If the component requires a secret:

1. Create `kubernetes/01_infrastructure/<name>/config/sopssecret-<name>-<purpose>.yaml`
2. The filename **must** match `sopssecret-*.yaml` — see root CLAUDE.md for why.
3. Template:

```yaml
---
apiVersion: isindir.github.com/v1alpha3
kind: SopsSecret
metadata:
  name: <name>-sops
  namespace: <namespace>
spec:
  secretTemplates:
    - name: <secret-k8s-name>
      stringData:
        <key>: <plaintext-value>
```

4. Encrypt it: `sops --encrypt --in-place kubernetes/01_infrastructure/<name>/config/sopssecret-<name>-<purpose>.yaml`
5. Add it to the config `kustomization.yaml` resources list.

## Step 6: Register in root kustomization.yaml

Add entries to `kubernetes/kustomization.yaml` under `resources:`. Order matters for readability — group by component:

```yaml
# <ComponentName>
- 01_infrastructure/<name>/application.yaml
- 01_infrastructure/<name>/config/application.yaml # if using config pattern
```

## Step 6b: NetworkPolicy

Every new infra namespace gets `kubernetes/01_infrastructure/network-policies/<ns>/` (baseline component + one `networkpolicy-allow-*.yaml` per cross-namespace or apiserver source), listed in that directory's `kustomization.yaml`. Follow "Adding a namespace" in `kubernetes/01_infrastructure/network-policies/CLAUDE.md`. Webhook and aggregated-API pods need the host-source `ipBlock` set. Select on the labels the pods actually carry (`kubectl get pods --show-labels`), not the ones you expect.

Also:

- Add the new namespace to `evictableNamespaces.exclude` in `kubernetes/01_infrastructure/descheduler/files/values.yaml`, or the descheduler treats its pods like an app's and may evict them at night.
- Infra namespaces stay egress-open. Add the new namespace to `egress_exempt` in `scripts/netpol-coverage.sh`, or the check flags it for missing `default-deny-egress`.
- A LAN-only UI or dashboard IngressRoute references the `lan-clients-only` middleware (`middlewares: [{name: lan-clients-only, namespace: traefik}]`); see "LAN-only routes" in `kubernetes/CLAUDE.md`. Public routes don't.
- Set `automountServiceAccountToken: false` on pods that never call the Kubernetes API. Most operators and controllers do call it; keep the chart default for those.

## Step 7: Validate

Run the validate-manifests skill or:

```bash
kubectl kustomize --enable-helm kubernetes/ | kubectl apply --dry-run=client -f -
pre-commit run k8svalidate --all-files
```

Check for missing CRDs (common with Helm charts — the CRDs must be installed before config resources can validate).
