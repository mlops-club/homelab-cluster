#!/bin/bash
# reserve.sh
# Purpose: Reserve cluster-node-2 for K5 with a taint, show the reservation, or remove it
# Scope: The taint dedicated=k5:NoSchedule on cluster-node-2; no pod is stopped or moved
# Overview: `apply` first checks that every workload that must stay on the node tolerates the taint, and
#     changes nothing if one doesn't: without the toleration it could not start again after a restart.
#     `status` shows the taint, the memory Kubernetes may use, and the pods that don't belong on the node.
#     `revert` removes the taint.
# Dependencies: kubectl; apply and revert need the right to change nodes
# Usage: ./nodes/cluster-node-2/reserve.sh apply|status|revert
# Related: memory.sh, .ai/docs/adr/0008-reserve-node-2-for-k5/decision.md

set -euo pipefail

NODE=cluster-node-2
TAINT_KEY=dedicated
TAINT_VALUE=k5
# Workloads that stay on the node: namespace, kind/name
MUST_TOLERATE=(
  "k2 statefulset/k2"
  "radar deployment/radar"
  "opentelemetry deployment/gateway-collector"
)

# Lists pods that neither belong to a DaemonSet nor tolerate the taint
# shellcheck disable=SC2016
PODS_TEMPLATE='{{range .items}}{{$ok := false}}
{{- range .metadata.ownerReferences}}{{if eq .kind "DaemonSet"}}{{$ok = true}}{{end}}{{end}}
{{- range .spec.tolerations}}{{if eq (or .key "") "'"${TAINT_KEY}"'"}}{{$ok = true}}{{end}}{{end}}
{{- if not $ok}}{{printf "  %s/%s\n" .metadata.namespace .metadata.name}}{{end}}{{end}}'

check_tolerations() {
  local entry namespace workload tolerated missing=0
  for entry in "${MUST_TOLERATE[@]}"; do
    read -r namespace workload <<<"${entry}"
    tolerated="$(kubectl get "${workload}" --namespace "${namespace}" --output \
      jsonpath="{.spec.template.spec.tolerations[?(@.key==\"${TAINT_KEY}\")].value}")"
    if [[ "${tolerated}" != "${TAINT_VALUE}" ]]; then
      echo "MISSING toleration ${TAINT_KEY}=${TAINT_VALUE}: ${workload} in namespace ${namespace}" >&2
      missing=1
    fi
  done
  return "${missing}"
}

show_status() {
  echo "Taints on ${NODE}: $(kubectl get node "${NODE}" --output jsonpath='{.spec.taints}')"
  echo "Memory Kubernetes may use: $(kubectl get node "${NODE}" --output \
    jsonpath='{.status.allocatable.memory} of {.status.capacity.memory}')"
  echo "Pods on ${NODE} without the toleration (DaemonSet pods left out):"
  kubectl get pods --all-namespaces --field-selector "spec.nodeName=${NODE},status.phase=Running" \
    --output go-template="${PODS_TEMPLATE}"
}

case "${1:-}" in
  apply)
    check_tolerations || { echo "STOPPED, nothing was changed." >&2; exit 1; }
    kubectl taint node "${NODE}" "${TAINT_KEY}=${TAINT_VALUE}:NoSchedule" --overwrite
    show_status
    ;;
  status)
    check_tolerations || true
    show_status
    ;;
  revert)
    kubectl taint node "${NODE}" "${TAINT_KEY}:NoSchedule-"
    show_status
    ;;
  *)
    echo "Usage: $0 apply|status|revert" >&2
    exit 2
    ;;
esac
