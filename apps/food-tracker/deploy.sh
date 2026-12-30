#!/bin/bash
# deploy.sh
# Purpose: Deploy or update the food-tracker app in namespace food-tracker
# Scope: Applies manifest.yaml with the given image tag; doesn't apply access.yaml or backup.yaml
# Overview: Checks that the namespace and StorageClass exist, makes Secret postgres with random passwords if
#     there is none, applies the manifest, and waits for both rollouts. Safe to run again: existing
#     passwords are never replaced, and nothing is deleted. The passwords are never printed, written to a
#     file or passed as an argument. Going back is the same command with the previous tag.
# Dependencies: kubectl with the rights in access.yaml, envsubst, openssl; Secret harbor-creds; the image
#     tag in Harbor project food-tracker
# Usage: ./apps/food-tracker/deploy.sh <image tag>
# Related: manifest.yaml, access.yaml, backup.yaml, README.md

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
NAMESPACE="food-tracker"

stop() {
  echo "STOPPED, nothing was changed: $1" >&2
  exit 1
}

export FOOD_TRACKER_APP_VERSION="${1:-}"
[[ "${FOOD_TRACKER_APP_VERSION}" =~ ^[A-Za-z0-9_][A-Za-z0-9_.-]{0,127}$ ]] || stop "usage: deploy.sh <image tag>"
[[ "${FOOD_TRACKER_APP_VERSION}" != "latest" ]] || stop "use a tag that never moves, not latest."
command -v envsubst >/dev/null || stop "envsubst isn't installed."
echo "Cluster: $(kubectl config current-context)"

kubectl get namespace "${NAMESPACE}" -o name >/dev/null \
  || stop "namespace ${NAMESPACE} is missing: a cluster admin applies ${SCRIPT_DIR}/access.yaml first."
kubectl get storageclass local-path-retain -o name >/dev/null \
  || stop "StorageClass local-path-retain is missing: see apps/k2/storage-classes.yaml."

# "create" refuses to replace an existing Secret, so this needs no right to read it.
# password: the app and the backup. superuser-password: the owner, for repairs.
if message="$(kubectl -n "${NAMESPACE}" create secret generic postgres \
  --from-file=password=<(openssl rand -hex 32 | tr -d '\n') \
  --from-file=superuser-password=<(openssl rand -hex 32 | tr -d '\n') 2>&1)"; then
  echo "Made Secret postgres with random passwords."
elif [[ "${message}" == *"already exists"* ]]; then
  echo "Secret postgres exists: kept."
else
  stop "couldn't make Secret postgres: ${message}"
fi

envsubst '${FOOD_TRACKER_APP_VERSION}' <"${SCRIPT_DIR}/manifest.yaml" | kubectl apply -f -
kubectl -n "${NAMESPACE}" rollout status statefulset/postgres --timeout=5m
kubectl -n "${NAMESPACE}" rollout status deployment/food-tracker --timeout=5m
kubectl -n "${NAMESPACE}" get pods,pvc -o wide
