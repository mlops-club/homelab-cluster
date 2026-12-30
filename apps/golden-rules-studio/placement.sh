#!/bin/bash
# placement.sh
# Purpose: Set, show or remove the Golden Rules Studio's placement rule and memory reservation
# Scope: Deployment golden-rules-studio in namespace golden-rules-studio
# Overview: `apply` patches the Deployment with placement-patch.yaml and waits until the studio is
#     ready. If the rule is already set, nothing changes and nothing restarts. `revert` removes the
#     rule and sets the memory request back to 512Mi. Either change restarts the studio once (Recreate).
# Dependencies: kubectl with patch rights on the Deployment
# Usage: ./apps/golden-rules-studio/placement.sh apply|status|revert
# Related: placement-patch.yaml, README.md

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
NAMESPACE=golden-rules-studio
DEPLOYMENT=golden-rules-studio

show_status() {
  local rule
  rule="$(kubectl get deployment "${DEPLOYMENT}" --namespace "${NAMESPACE}" \
    --output jsonpath='{.spec.template.spec.affinity.nodeAffinity}')"
  echo "Placement rule: ${rule:-none}"
  echo "Memory: $(kubectl get deployment "${DEPLOYMENT}" --namespace "${NAMESPACE}" \
    --output jsonpath='{.spec.template.spec.containers[0].resources}')"
  kubectl get pods --namespace "${NAMESPACE}" --selector "app=${DEPLOYMENT}" --output wide
}

wait_until_ready() {
  kubectl rollout status "deployment/${DEPLOYMENT}" --namespace "${NAMESPACE}" --timeout=300s
}

case "${1:-}" in
  apply)
    kubectl patch deployment "${DEPLOYMENT}" --namespace "${NAMESPACE}" \
      --patch-file "${SCRIPT_DIR}/placement-patch.yaml"
    wait_until_ready
    show_status
    ;;
  status)
    show_status
    ;;
  revert)
    kubectl patch deployment "${DEPLOYMENT}" --namespace "${NAMESPACE}" \
      --patch '{"spec":{"template":{"spec":{"affinity":null,"containers":[{"name":"golden-rules-studio",
        "resources":{"requests":{"memory":"512Mi"}}}]}}}}'
    wait_until_ready
    show_status
    ;;
  *)
    echo "Usage: $0 apply|status|revert" >&2
    exit 2
    ;;
esac
