#!/bin/bash
# deploy.sh
# Purpose: Deploy or update K2 (the K5 daemon) in namespace k2
# Scope: Applies manifest.yaml and waits for the StatefulSet; doesn't apply storage-classes.yaml or
#     backup.yaml, and doesn't build images
# Overview: Checks that StorageClass local-path-retain and Secret harbor-creds exist and stops with a
#     message if not, then applies the manifest and waits for the rollout. Safe to run again. It deletes
#     nothing and neither reads nor prints a secret's content.
# Dependencies: kubectl with admin access to the cluster; the image tag in manifest.yaml pushed to Harbor
# Usage: ./apps/k2/deploy.sh
# Related: manifest.yaml, storage-classes.yaml, backup.yaml, build.sh, README.md

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
NAMESPACE="k2"
STORAGE_CLASS="local-path-retain"
PULL_SECRET="harbor-creds"

stop() {
  echo "STOPPED, nothing was changed: $1" >&2
  exit 1
}

command -v kubectl >/dev/null || stop "kubectl isn't installed."
echo "Cluster: $(kubectl config current-context)"

# A failed call (no connection, no permission) stops here with kubectl's own message.
found="$(kubectl get storageclass "${STORAGE_CLASS}" --ignore-not-found -o name)" \
  || stop "couldn't read StorageClasses."
[[ -n "${found}" ]] || stop "StorageClass ${STORAGE_CLASS} is missing. It is cluster-wide; create it with:
  kubectl apply -f ${SCRIPT_DIR}/storage-classes.yaml"

found="$(kubectl -n "${NAMESPACE}" get secret "${PULL_SECRET}" --ignore-not-found -o name)" \
  || stop "couldn't look for Secret ${PULL_SECRET}."
[[ -n "${found}" ]] || stop "Secret ${PULL_SECRET} is missing in namespace ${NAMESPACE}.
  Create the namespace and the Secret first: see 'Before the first deploy' in ${SCRIPT_DIR}/README.md"

kubectl apply -f "${SCRIPT_DIR}/manifest.yaml"
kubectl -n "${NAMESPACE}" rollout status statefulset/k2 --timeout=10m
kubectl -n "${NAMESPACE}" get pods,pvc -o wide
