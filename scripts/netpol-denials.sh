#!/usr/bin/env bash
# Counts kube-network-policies denials per node, direction, source and destination pod.
# Reads the "Packet verdict" lines that kube-network-policies v1.1.3+ logs for every denied packet.
# Usage: scripts/netpol-denials.sh [SINCE_TIME]   e.g. scripts/netpol-denials.sh 2026-10-25T06:00:00Z
set -euo pipefail

since=()
[[ $# -ge 1 ]] && since=(--since-time="$1")

for p in $(kubectl -n kube-system get pods -l k8s-app=flannel -o name); do
  node=$(kubectl -n kube-system get "$p" -o jsonpath='{.spec.nodeName}')
  kubectl -n kube-system logs "$p" -c kube-network-policies "${since[@]}" | awk -v N="$node" '
    NR == 1 { first = $2 }
    /"Packet verdict"/ && /verdict="deny"/ {
      match($0, /direction="[a-z]+"/); k = substr($0, RSTART + 11, RLENGTH - 12)
      match($0, /srcPod="[^"]*"/); k = k " " substr($0, RSTART, RLENGTH)
      match($0, /dstPod="[^"]*"/); k = k " " substr($0, RSTART, RLENGTH)
      if (k ~ /^egress/) { match($0, / dst="[^"]*"/); k = k substr($0, RSTART, RLENGTH) }
      c[k]++; n++
    }
    END {
      print N ": " n + 0 " denials since " first
      for (k in c) print "  " c[k] "  " k
    }'
done
