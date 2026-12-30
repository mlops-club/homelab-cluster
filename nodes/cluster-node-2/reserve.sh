#!/bin/bash
# reserve.sh
# Purpose: Reserve cluster-node-2 for K5 with a taint, show the reservation, or remove it
# Scope: The taint dedicated=k5:NoSchedule on cluster-node-2; no pod is stopped or moved
# Overview: `apply` first checks that every workload that must stay on the node tolerates the taint, and
#     changes nothing if one doesn't: without the toleration it could not start again after a restart.
#     That covers the named workloads and every DaemonSet with a pod on the node, except those not needed there.
#     `status` shows the taint and the pods that don't belong on the node.
#     `revert` removes the taint.
# Dependencies: kubectl; apply and revert need the right to change nodes
# Usage: ./nodes/cluster-node-2/reserve.sh apply|status|revert
# Related: k3s-ansible/inventory/cluster/hosts.ini (sets the same taint when the node is built),
#     .ai/docs/adr/0008-reserve-node-2-for-k5/decision.md

set -euo pipefail

NODE=cluster-node-2
TAINT_KEY=dedicated
TAINT_VALUE=k5
# Workloads that stay on the node: namespace, kind/name
MUST_TOLERATE=(
  "k2 statefulset/k2"
  "radar deployment/radar"
  "metallb-system daemonset/speaker"
)
# DaemonSets the node does without: namespace/name
NOT_NEEDED=(
  "gpu-operator/gpu-operator-node-feature-discovery-worker" # finds GPUs; the node has none
)

# Lists the pods that don't tolerate the taint: kind of owner, namespace, name of owner, name of pod
# shellcheck disable=SC2016
PODS_TEMPLATE='{{range .items}}{{$ok := false}}{{$kind := "-"}}{{$owner := "-"}}
{{- range .metadata.ownerReferences}}{{$kind = .kind}}{{$owner = .name}}{{end}}
{{- range .spec.tolerations}}{{$key := or .key ""}}{{$effect := or .effect "NoSchedule"}}
{{- if eq $effect "NoSchedule"}}
{{- if and (eq $key "") (eq (or .operator "") "Exists")}}{{$ok = true}}{{end}}
{{- if and (eq $key "'"${TAINT_KEY}"'") (eq (or .value "") "'"${TAINT_VALUE}"'")}}{{$ok = true}}{{end}}
{{- end}}{{end}}
{{- if not $ok}}{{printf "%s %s %s %s\n" $kind .metadata.namespace $owner .metadata.name}}{{end}}{{end}}'

pods_without_toleration() {
  kubectl get pods --all-namespaces --field-selector "spec.nodeName=${NODE},status.phase=Running" \
    --output go-template="${PODS_TEMPLATE}"
}

check_tolerations() {
  local entry namespace workload tolerated pods kind owner missing=0
  for entry in "${MUST_TOLERATE[@]}"; do
    read -r namespace workload <<<"${entry}"
    tolerated="$(kubectl get "${workload}" --namespace "${namespace}" --output \
      jsonpath="{.spec.template.spec.tolerations[?(@.key==\"${TAINT_KEY}\")].value}")"
    if [[ "${tolerated}" != "${TAINT_VALUE}" ]]; then
      echo "MISSING toleration ${TAINT_KEY}=${TAINT_VALUE}: ${workload} in namespace ${namespace}" >&2
      missing=1
    fi
  done
  pods="$(pods_without_toleration)" || return 1
  while read -r kind namespace owner _; do
    [[ "${kind}" == DaemonSet ]] || continue
    [[ " ${NOT_NEEDED[*]} " == *" ${namespace}/${owner} "* ]] && continue
    # Named workloads are reported above
    [[ " ${MUST_TOLERATE[*]} " == *" ${namespace} daemonset/${owner} "* ]] && continue
    echo "MISSING toleration ${TAINT_KEY}=${TAINT_VALUE}: daemonset/${owner} in namespace ${namespace}" >&2
    missing=1
  done <<<"${pods}"
  return "${missing}"
}

show_status() {
  echo "Taints on ${NODE}: $(kubectl get node "${NODE}" --output jsonpath='{.spec.taints}')"
  echo "Pods on ${NODE} without the toleration (DaemonSet pods left out):"
  pods_without_toleration | awk '$1 != "DaemonSet" {print "  " $2 "/" $4}'
  echo "DaemonSets the node does without, not started there again: ${NOT_NEEDED[*]}"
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
