#!/usr/bin/env bash
# Usage: cluster-status.sh <out.md>   (env: GRAFANA_PROM_URL GRAFANA_PROM_USER GRAFANA_READ_TOKEN)
# Writes what runs in the cluster, read from Grafana Cloud. Always exits 0 and prints nothing:
# a missing status must not stop a run, and the log of a public repository is public.
set -uo pipefail

out=${1:?usage: cluster-status.sh <out.md>}
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

unavailable() {
  printf 'Cluster status not available: %s\n' "$1" > "$out"
  exit 0
}

[[ -n ${GRAFANA_READ_TOKEN:-} && -n ${GRAFANA_PROM_URL:-} && -n ${GRAFANA_PROM_USER:-} ]] \
  || unavailable 'no token, URL or user is configured.'

# q <name> <promql>: runs an instant query and keeps its result list as $tmp/<name>.json
q() {
  local code
  # The credentials go in on stdin: a command line shows in the process list.
  code=$(curl -s -o "$tmp/raw" -w '%{http_code}' --max-time 20 -K - \
    --data-urlencode "query=$2" "${GRAFANA_PROM_URL%/}/api/v1/query" \
    <<< "user = \"$GRAFANA_PROM_USER:$GRAFANA_READ_TOKEN\"" 2> /dev/null) \
    || unavailable 'Grafana Cloud did not answer.'
  [[ $code == 200 ]] || unavailable "Grafana Cloud answered HTTP ${code//[^0-9]/}."
  jq -e '.status == "success" and (.data.result | type == "array")' "$tmp/raw" > /dev/null 2>&1 \
    || unavailable 'Grafana Cloud sent no query result.'
  jq '.data.result' "$tmp/raw" > "$tmp/$1.json"
}

# not_up <kind> <wanted> <ready>: a workload kind's objects with fewer ready pods than wanted.
# The "$1" in the format is PromQL's capture group, not a shell parameter.
not_up() {
  printf 'label_replace(label_replace(%s - %s > 0, "kind", "%s", "", ""), "name", "$1", "%s", "(.+)")' \
    "$2" "$3" "$1" "$1"
}

q nodes 'kube_node_info'
q images 'count by (namespace, container, image_spec) (kube_pod_container_info)'
# A cluster always runs containers. None means the token sees nothing or no metrics arrive,
# and the empty sections below would read as a healthy cluster.
[[ $(jq length "$tmp/images.json") -gt 0 ]] || unavailable 'Grafana Cloud returned no data.'
q workloads "$(not_up deployment kube_deployment_spec_replicas kube_deployment_status_replicas_available) or $(
  not_up statefulset kube_statefulset_replicas kube_statefulset_status_replicas_ready
) or $(not_up daemonset kube_daemonset_status_desired_number_scheduled kube_daemonset_status_number_available)"
q restarts '(round(increase(kube_pod_container_status_restarts_total[24h])) > 0)
  * on (namespace, pod, container) group_left (reason)
    max by (namespace, pod, container, reason) (kube_pod_container_status_last_terminated_reason)
  or on (namespace, pod, container) round(increase(kube_pod_container_status_restarts_total[24h])) > 0'
q jobs 'kube_job_failed > 0'
q volumes 'kubelet_volume_stats_used_bytes / kubelet_volume_stats_capacity_bytes > 0.8'

# section <title> <name> <jq filter printing one line per result> <text when there is none>
section() {
  local lines
  lines=$(jq -r ".[] | $3" "$tmp/$2.json" | sort -u) || return 1
  printf '\n## %s\n\n%s\n' "$1" "${lines:-$4}"
}

{
  printf '# Cluster status\n\n'
  printf 'Read from Grafana Cloud at %s. The metrics are up to a few minutes old.\n' "$(date -u +%Y-%m-%dT%H:%MZ)"
  printf 'The token may show only part of the cluster: a namespace that is missing here may still run.\n'
  section 'Node versions' nodes \
    '.metric | "- \(.node): \(.os_image), kubelet \(.kubelet_version), kernel \(.kernel_version), \(.container_runtime_version)"' \
    'No data.' \
    && section 'Running images' images '.metric | "- \(.namespace)/\(.container): \(.image_spec)"' 'No data.' \
    && section 'Workloads not fully up' workloads \
      '"- \(.metric.kind) \(.metric.namespace)/\(.metric.name): \(.value[1]) not available"' 'None.' \
    && section 'Restarts in the last 24 hours' restarts \
      '"- \(.metric.namespace)/\(.metric.pod) (\(.metric.container)): \(.value[1])" + (if .metric.reason then ", last reason \(.metric.reason)" else "" end)' \
      'None.' \
    && section 'Failed jobs' jobs '"- \(.metric.namespace)/\(.metric.job_name)"' 'None.' \
    && section 'Volumes over 80 %' volumes \
      '"- \(.metric.namespace)/\(.metric.persistentvolumeclaim): \(.value[1] | tonumber * 100 | floor) %"' 'None.'
} > "$tmp/status.md" 2> /dev/null || unavailable 'the answer could not be read.'
mv "$tmp/status.md" "$out"
