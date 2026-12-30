#!/bin/bash
# memory.sh
# Purpose: Set or remove the cap on the memory Kubernetes pods may use on cluster-node-2
# Scope: One k3s drop-in file on cluster-node-2, and a restart of the k3s service there
# Overview: Takes an etcd snapshot, installs k3s-memory.yaml and restarts k3s. Containers keep running during the restart
#     (KillMode=process); the node's Kubernetes API is away for about a minute, and nodes 1 and 3 keep the
#     etcd majority. If k3s doesn't come back within three
#     minutes, `apply` removes the file again. Refuses to run on another machine, or when nodes 1 or 3
#     aren't Ready.
# Dependencies: Root on cluster-node-2
# Usage: sudo ./nodes/cluster-node-2/memory.sh apply|revert
# Related: k3s-memory.yaml, reserve.sh, .ai/docs/adr/0008-reserve-node-2-for-k5/decision.md

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
NODE=cluster-node-2
DROP_IN=/etc/rancher/k3s/config.yaml.d/50-k5-memory.yaml

stop() {
  echo "STOPPED, nothing was changed: $1" >&2
  exit 1
}

restart_k3s() {
  systemctl restart k3s || return 1
  for _ in {1..36}; do
    if k3s kubectl wait --for=condition=Ready "node/${NODE}" --timeout=5s >/dev/null 2>&1; then
      echo "Memory Kubernetes may use on ${NODE}: $(k3s kubectl get node "${NODE}" --output \
        jsonpath='{.status.allocatable.memory} of {.status.capacity.memory}')"
      return 0
    fi
    sleep 5
  done
  return 1
}

action="${1:-}"
[[ "${action}" == apply || "${action}" == revert ]] || { echo "Usage: sudo $0 apply|revert" >&2; exit 2; }
[[ "$(hostname)" == "${NODE}" ]] || stop "this machine isn't ${NODE}."
[[ "${EUID}" -eq 0 ]] || stop "run it with sudo."
k3s kubectl wait --for=condition=Ready node/cluster-node-1 node/cluster-node-3 --timeout=5s \
  || stop "cluster-node-1 and cluster-node-3 must be Ready."

if [[ "${action}" == apply ]]; then
  k3s etcd-snapshot save --name before-memory-cap || stop "the etcd snapshot failed."
  install -D -m 0644 "${SCRIPT_DIR}/k3s-memory.yaml" "${DROP_IN}"
  restart_k3s && exit 0
  echo "k3s did not come back with the memory cap. Removing the cap again." >&2
fi
rm -f "${DROP_IN}"
restart_k3s || { echo "k3s is not ready. Look at: journalctl -u k3s -n 50" >&2; exit 1; }
[[ "${action}" == revert ]]
