# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## Repository layout

- `kubernetes/` — active Kustomize manifests (ArgoCD GitOps); see `kubernetes/CLAUDE.md`
- `kubernetes/02_applications/apps/` — git submodule pointing to the private `wieseschwarm-applications` repo; contains user-facing application manifests
- `kubernetes_old/` — **deprecated** Flux-based structure; do not edit
- `talos/` — Talos OS patches; see `talos/CLAUDE.md`
- `.claude/` — Claude Code config (skills, agents, hooks, permissions)

The `wieseschwarm-applications` submodule is a **private** GitHub repository. It holds application manifests that must not be public (usernames, internal hostnames, etc.). After cloning this repo, populate the submodule with:

```bash
git submodule update --init
```

### Public repo, private submodule: what must not cross

This repository is public. Nothing that exists only inside the private `apps/` submodule may be
named here — not application names, not internal hostnames, usernames, or LAN topology belonging to
one. That applies to documentation and `.claude/` config exactly as much as to manifests. (The
submodule's _repository_ name is already public via `.gitmodules`, so there is no need to scrub
that; it is the app-level detail that must not leak.)

The trap: the submodule is checked out in your working tree, so its app names sit right there while
you write. Naming one in a `CLAUDE.md` "for concreteness" is the easy mistake, and a reviewer
reading only the diff will not notice.

- **Need a worked example?** Cite `kubernetes/02_applications/demo/`. It is public and exists for
  exactly this purpose.
- **Referring to prior art that happens to live in the submodule?** Describe it without naming it:
  "some manifests in the applications submodule", not "`<appname>` does X".
- **Exempt:** the submodule's own `CLAUDE.md` may name its apps freely, as may anything under
  `docs/superpowers/` — that path is gitignored and never committed.

Check before committing. This derives the names from your local checkout rather than listing them,
since hardcoding them here would be the very leak it looks for:

```bash
names=$(ls -d kubernetes/02_applications/apps/*/ | xargs -n1 basename \
        | grep -vxE 'applications|docs|components|images|policies|cloudflare' | paste -sd'|')
git grep -inE "$names"             # content of tracked files
git ls-files | grep -inE "$names"  # and tracked filenames
```

## Path conventions

Never use absolute paths in `.claude/` config files (settings.json, agent files, skills). Use paths relative to the repository root so the repo works regardless of where it is checked out.

## YAML conventions

All YAML documents must start with `---` (yamllint `document-start: required`).

Truthy-like values (`true`, `false`, `yes`, `no`, `on`, `off`) must be quoted when used as strings — yamllint flags bare truthy values as errors.

`*-patch.yaml` files are Kustomize strategic-merge patches, not valid standalone Kubernetes manifests; they are excluded from `k8svalidate`.

## Cluster-internal DNS names

Write every cluster-internal FQDN a workload dials as an **absolute** name, with a trailing dot:

```yaml
- name: DB_HOST
  value: mariadb-cluster-maxscale.mariadb.svc.cluster.local.
```

Pod resolvers run `options ndots:5` with `search <ns>.svc.cluster.local svc.cluster.local cluster.local lan`. A dotless `...svc.cluster.local` has only four dots, below the `ndots` threshold, so the resolver appends every search domain before trying the name as written — four NXDOMAIN round trips per lookup, doubled for A + AAAA, and the `lan` attempt hands the internal service name to the LAN resolver. The trailing dot makes the first query the authoritative one.

This applies wherever a hostname is consumed at runtime: env vars, container args, Helm values, ConfigMap payloads, `cloudflared` tunnel `service:` targets.

**Never add the dot** to a hostname the cluster matches on or requests a certificate for:

| Field                                                      | Reason                                         |
| ---------------------------------------------------------- | ---------------------------------------------- |
| `Ingress.spec.rules[].host`, `Ingress.spec.tls[].hosts[]`  | Hard API validation error (RFC 1123 subdomain) |
| Traefik `IngressRoute` `Host()` matchers                   | Matched against the HTTP `Host` header         |
| cert-manager `dnsNames`, external-dns hostname annotations | ACME identifiers and public DNS records        |

Rule of thumb: a name the workload **dials** gets the dot; a name the cluster **answers to** does not.

## Pre-commit hooks

Two stages — both run in CI (`pre-commit.yaml` workflow):

| Stage        | When      | Includes                                                                      |
| ------------ | --------- | ----------------------------------------------------------------------------- |
| `pre-commit` | On commit | prettier, yamllint, detect-secrets, SOPS guard, minion-scripts-test           |
| `pre-push`   | On push   | k8svalidate (full K8s manifest validation), kube-linter, alertmanager-harness |

Run locally: `pre-commit run --all-files`

`alertmanager-harness` (local hook, needs Docker) runs `scripts/alertmanager-telegram-test.py`, about
70 s, only when a push touches `kubernetes/01_infrastructure/grafana-alloy/config/` or the harness.
CI skips it in the `--all-files` run, where its file filter would always match, and runs it in a
separate step with `--from-ref` set to the PR base. Bypass locally with
`SKIP=alertmanager-harness git push`.

kube-linter runs as a `local` hook with a customized `entry` pinning the
`stackrox/kube-linter` docker image (the upstream `kube-linter-docker` hook
hardcodes a stale image tag). Renovate bumps the pin via a regex manager.

The prettier hook uses `rbubley/mirrors-prettier`, the maintained fork of the
archived `pre-commit/mirrors-prettier`. Renovate has no replacement preset for
that migration, so the repo URL is pinned by hand; only the rev is tracked.

## SOPS encryption

`.sops.yaml` controls what gets encrypted. Most manifests encrypt only `data`/`stringData` fields; `talos/secret/` files are fully encrypted. Helm values (`kubernetes/**/files/values.yaml`) are plain text and stay that way: ArgoCD cannot decrypt them, so a secret goes into a SopsSecret instead. Never commit unencrypted secrets — the `forbid-secrets` hook catches most cases.

Requires the Age key at `$SOPS_AGE_KEY_FILE` (default: `~/.config/sops/age/keys.txt`). To mount it in the cluster: `make sops-bootstrap`.

For SopsSecret CRD naming and encryption scope, see `kubernetes/CLAUDE.md`.

## ArgoCD bootstrap procedure

See `kubernetes/CLAUDE.md` for the full bootstrap procedure and pre-merge checklist.

## Branch and PR conventions

- Branch naming: `feature/<description>`
- Merge strategy: merge commits to `main`, keeping the branch's whole commit history (no squash, no rebase merge)
- Branch updates: rebase onto `main` and force-push with `--force-with-lease`; never merge `main` into a feature branch
- PRs required — no direct pushes to `main`
- GitHub Actions run pre-commit on all files for every PR
- Commit messages: plain descriptive, no `feat:`/`fix:` prefixes

## Custom skills and agents

Six skills in `.claude/skills/`:

| Skill                | Purpose                                                                                 |
| -------------------- | --------------------------------------------------------------------------------------- |
| `add-infra-app`      | Guided walkthrough for adding a new infrastructure component to `01_infrastructure/`    |
| `csi-rclone-upgrade` | Supervised upgrade, rollback or restart of the rclone CSI driver; the user merges       |
| `plan-application`   | Guided walkthrough for planning a new user-facing application in `02_applications/apps` |
| `talos-regen-apply`  | Regenerate Talos control plane config and apply to all nodes                            |
| `validate-manifests` | Build manifests with kustomize and run yamllint + k8svalidate                           |
| `argocd-bootstrap`   | Step-by-step ArgoCD bootstrap (user-invocable only)                                     |

Two agents in `.claude/agents/`:

| Agent                | Purpose                                                                                      |
| -------------------- | -------------------------------------------------------------------------------------------- |
| `talos-upgrader`     | Orchestrate safe rolling Talos OS upgrades with pre-flight checks and cold-boot verification |
| `talos-k8s-upgrader` | Orchestrate safe Kubernetes version upgrades on Talos                                        |

## m3adows LL-minion

A GitHub App bot (`m3adows-ll-minion[bot]`) that implements issues and assesses pull requests. The logic lives in this repository as two reusable workflows, `.github/workflows/minion-assess.yaml` and `.github/workflows/minion-issue.yaml`, plus `.github/minion/` (prompts, scripts, `opencode.json`). Each target repository calls them from its own `.github/workflows/minion.yaml`. The bot has no cluster access; it can be given a status read from Grafana Cloud ("Cluster status" below).

| Trigger                                                      | Result                                                                               |
| ------------------------------------------------------------ | ------------------------------------------------------------------------------------ |
| Label `minion` on an issue the owner opened                  | The worker implements it and opens a pull request                                    |
| Renovate PR whose description lacks `**Automerge**: Enabled` | The default assessor comments on it                                                  |
| `gh workflow run minion.yaml -f pr=<n>`                      | Repeats the assessment for that PR                                                   |
| `/minion <text>` comment                                     | Follow-up work or a question on the issue or PR                                      |
| `/minion review` comment on a pull request                   | One review or assessment by the big model; on an issue it is an ordinary instruction |

The bot reads only the owner's and its own text in issues and comments. `/minion review` works on pull requests only (the bot's and Renovate's). On the bot's PR the comment must be exactly `/minion review`; on a Renovate PR any comment that starts with `/minion review`, in any case, starts the big assessment. Follow-ups belong on the bot's PR: `/minion` on an issue that already has an open bot PR opens a second PR.

Models are named only in `.github/minion/opencode.json`. The worker and the default reviewer and assessor run on DeepSeek V4.1 Flash 1214, about a cent per run in the trial. `/minion review` asks GPT-6.1 Sol, between $0.60 and $3 per run in the trial.

The OpenRouter account is set to "ZDR only". A host qualifies for a model only if the list at `/api/v1/endpoints/zdr` contains it with `safety_retention: false`; check that before changing a model. GPT-6.3 Astra and Gemini 4 failed it, GPT-6.1 Sol passes on Azure (checked 2026-12-17).

Each workflow has two jobs. The first runs the model with a read-only token and without the App key. The second holds the App token, publishes the result and never runs model-driven code. The model's output therefore reaches only a `feature/issue-*` branch of the target repository, and every `pull_request` workflow there runs that code, so those workflows must hold read permissions only and no secrets.

This repository is public, so its bot runs, logs and `agent-out` artifacts are readable by anyone. The bot reads only the owner's and its own text, but whatever the model writes into a log or artifact here is public.

**Cluster status.** Where a target repository has the variables `GRAFANA_PROM_URL` and `GRAFANA_PROM_USER` and the secret `GRAFANA_READ_TOKEN`, and its caller passes them on, a step before the model run writes `agent-out/cluster.md` with `.github/minion/scripts/cluster-status.sh`: node versions, running images, workloads that are not fully up, restarts of the last 24 hours, failed jobs and volumes over 80 %. The script sends six fixed queries to Grafana Cloud's metrics; nothing touches the cluster. Without the URL the step is skipped and an assessment says that the running systems were not inspected. A status that cannot be read, or that comes back empty, becomes the single line "Cluster status not available: <reason>", and the run goes on.

The token belongs to an access policy with the scope `metrics:read` only. Here its label selectors admit only the metrics the script reads (`kube_*`, `kubelet_volume_stats_*`) in the namespaces and pods that come from this repository, plus `kube_node_info`, because `agent-out` is a public artifact. Both limits matter: the node exporter runs in `monitoring`, and its `mountpoint` label lists the volume paths of every pod on a node, private apps included. A new infrastructure namespace stays invisible until the policy names it. One step holds the token, but all of a job's secrets reach its runner, so count it as readable by the model: it sees everything the selectors admit, not only what the script asks for.

Check what this repository's token can read before its first use and after every change to its selectors. The check lists every series name with its namespace and every label value of the last 14 days; the token goes to curl on stdin and is written nowhere:

```bash
read -rsp "Token: " t; echo; read -rp "Prometheus instance ID: " u
url=https://prometheus-prod-65-prod-eu-west-2.grafana.net/api/prom start=$(date -d '14 days ago' +%s)
get() { curl -sS --fail-with-body -K - -G "$url/api/v1/$1" "${@:2}" <<< "user = \"$u:$t\""; }
{
  echo "## series by name and namespace"
  get query --data-urlencode 'query=count by (__name__, namespace) ({__name__=~".+"})' |
    jq -r '.data.result[].metric | "\(.__name__) \(.namespace // "-")"' | sort
  for l in $(get labels -d "start=$start" | jq -r '.data[]'); do
    echo "## $l"
    get "label/$l/values" -d "start=$start" | jq -r '.data[]'
  done
} > /tmp/minion-token-view.txt
unset t
```

Expected: only `kube_*` and `kubelet_volume_stats_*` series in the namespaces the selectors name, plus `kube_node_info`, and no label value that names something from the applications submodule. Read the values as well as searching them: the root leak check's list holds app names only, while container names and volume paths of those apps leak just as well.

**Parent docs.** A caller that passes `parent_docs: true` gets this repository's `CLAUDE.md` files and `kubernetes/02_applications/demo/` in the folder `.parent-docs/` of its checkout, from the same ref as the scripts, for the issue workflow's worker, reviewer and fixer. The applications repository's caller does, because its `CLAUDE.md` defers to `kubernetes/CLAUDE.md` here. The folder sits inside the checkout because OpenCode denies reads outside it, and `.git/info/exclude` keeps it out of the change. Assessments do without it.

A run can be watched on its run page. Its working files stay for seven days as the artifact `agent-out`.

To stop a run, use "Cancel workflow" on the run page or `gh run cancel <id> -R <repo>`. A cancelled issue run comments "The run was cancelled; nothing was published.", a cancelled `/minion review` comments "The review was cancelled.", and a cancelled assessment posts nothing. Issue runs queue one after another per issue or PR, while a newer assessment replaces an older one of the same size.

The target repositories' callers run the workflows from `main`, so merging a new OpenCode version's Renovate PR here rolls it out to every target repo from the next run on. Before merging, check in a throwaway container that the agents still read `opencode.json` as intended. Run it from the root of a checkout of the Renovate branch; the container sees none of the workstation's files, though it has network access:

```bash
docker run --rm --mount type=bind,source="$PWD/.github/minion/opencode.json",target=/cfg.json,readonly node:26-slim sh -c \
  'npm i -g opencode-ai@<version> >/dev/null && for a in worker reader reader-big; do echo "== $a" >&2; OPENCODE_CONFIG=/cfg.json opencode debug agent "$a"; done' |
  jq -c '{model,variant}, (.permission[]|select(.permission=="edit")|[.pattern,.action])'
```

Each agent must show its model and the variant `max`. `reader` and `reader-big` must deny edits except `agent-out/assessment.md` and `agent-out/review.md`. After merging, start one assessment by hand: `gh workflow run minion.yaml -R <repo> -f pr=<n>`.

Secrets `AGENT_APP_PRIVATE_KEY` and `OPENROUTER_API_KEY` and the variable `AGENT_APP_CLIENT_ID` are set in each target repository. The `minion-scripts-test` hook runs `.github/minion/scripts/test.sh` when the scripts, the prompts, `opencode.json` or `workflows/minion-*` change.

## Renovate

`renovate.json` auto-bumps Helm chart versions in Application specs, container image tags, pre-commit hook revisions, and the pinned upstream manifests listed below. Minor, patch and digest updates (`packageRules` automerge entry) are auto-merged via GitHub's native auto-merge once required status checks pass — this includes Helm chart bumps, so a passing CI run does not guarantee wave-ordering or values compatibility was considered. Major updates still open as regular PRs requiring manual review and merge.

Five dependencies are exempt from auto-merge at any update type:

| Dependency                                   | Why                                                                                                                                                                                                                                             |
| -------------------------------------------- | ----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `siderolabs/talos`                           | Merging changes only the declared installer tag. Nodes keep running the old version until a rolling upgrade via the `talos-upgrader` agent.                                                                                                     |
| `piraeusdatastore/piraeus-operator`          | Replicated storage. CI never exercises DRBD, so green checks are not evidence the bump is safe.                                                                                                                                                 |
| `ghcr.io/veloxpack/charts/csi-driver-rclone` | Restarting the driver breaks the mount of every running consumer until those pods restart. Upgrade with the `csi-rclone-upgrade` skill.                                                                                                         |
| `opencode-ai`                                | A release can change the config format; then the agents' permission rules would no longer apply. Check the new version against `.github/minion/opencode.json` as described under "m3adows LL-minion" before merging.                            |
| `k8up` (Helm chart)                          | While `k8up.backupImage` overrides the job image, a new operator would run beside the old job image. Merge by hand and drop the override once k8up ships restic 0.20.0 or newer ("Job image" in `kubernetes/01_infrastructure/k8up/CLAUDE.md`). |

Seven things need explicit configuration because Renovate would otherwise miss them:

| What                                        | Manager              | Note                                                                                                                                                                                                                                      |
| ------------------------------------------- | -------------------- | ----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `.pre-commit-config.yaml` hook revs         | `pre-commit`         | Disabled by default in Renovate; enabled explicitly.                                                                                                                                                                                      |
| kube-linter image in the local hook `entry` | regex custom manager | The pin lives inside a shell command string, not an image field.                                                                                                                                                                          |
| ArgoCD install manifest URL                 | regex custom manager | A `raw.githubusercontent.com` URL is not a kustomize remote base.                                                                                                                                                                         |
| Piraeus operator manifest URL               | regex custom manager | A `releases/download/` asset URL is not a kustomize remote base.                                                                                                                                                                          |
| Talos Image Factory installer tag           | regex custom manager | `factory.talos.dev` serves no registry tag list, so the version is read from `siderolabs/talos` releases instead of the registry. Do not move `talos/` under the `kubernetes` manager.                                                    |
| Alertmanager harness and break-glass images | regex custom manager | `yq`, `mimirtool` and `prom/alertmanager` pins in `scripts/alertmanager-telegram-test.py` and `grafana-alloy/CLAUDE.md`. The harness takes the render and push images from the CronJob, so a CronJob bump is tested with the new version. |
| OpenCode CLI pin in the agent workflows     | regex custom manager | `OPENCODE_VERSION` in `.github/workflows/minion-assess.yaml` and `minion-issue.yaml`, read from the npm package `opencode-ai`.                                                                                                            |

Kubernetes control-plane versions live in the gitignored `talos/secret/controlplane.yaml` and are therefore invisible to Renovate. They are upgraded manually via the `talos-k8s-upgrader` agent.

Auto-merge depends on repo-level settings that aren't visible in this tree: `allow_auto_merge` is enabled on the repo, and branch protection on `main` requires the `checks` and `pre-commit` status checks before any merge (including auto-merge).
