#!/bin/bash
# push.sh
# Purpose: Push the images that build.sh assembled to Harbor, and check what arrived
# Scope: cr.priv.mlops-club.org/k2/{k2-agents,k2-backup}
# Overview: Takes the Harbor login from HARBOR_USER and HARBOR_PASSWORD, or asks for it. The login goes to
#     skopeo in a private temporary file that is removed at the end; it is never an argument or printed.
#     A tag that already exists with other content is not replaced. After each push the manifest is
#     read back from Harbor and its sha256 must match the local one; the manifest names the config and
#     layers by digest. Safe to run again.
# Dependencies: skopeo, python3; a Harbor robot account limited to project k2, with push and pull
# Usage: ./apps/k2/push.sh <folder made by build.sh>
#     k5 vault run --secret HARBOR_USER --secret HARBOR_PASSWORD -- ./apps/k2/push.sh <folder>
# Related: build.sh, README.md

set -euo pipefail
set +x
umask 077

images="${1:?Usage: push.sh <folder made by build.sh>}"
registry="cr.priv.mlops-club.org"

private="$(mktemp -d "${XDG_RUNTIME_DIR:-${TMPDIR:-/tmp}}/k2-push.XXXXXX")"
trap 'rm -rf "${private}"' EXIT

[[ -n "${HARBOR_USER:-}" ]] || read -rp "Harbor robot name: " HARBOR_USER
[[ -n "${HARBOR_PASSWORD:-}" ]] || { read -rsp "Harbor robot secret (not shown): " HARBOR_PASSWORD; echo; }
# printf is a shell builtin, so the login doesn't show up in the process list.
auth="$(printf '%s:%s' "${HARBOR_USER}" "${HARBOR_PASSWORD}" | base64 | tr -d '\n')"
printf '{"auths":{"%s":{"auth":"%s"}}}' "${registry}" "${auth}" >"${private}/auth.json"
unset HARBOR_USER HARBOR_PASSWORD auth
export REGISTRY_AUTH_FILE="${private}/auth.json"

sha256() { python3 -Ic 'import hashlib, sys; print("sha256:" + hashlib.sha256(sys.stdin.buffer.read()).hexdigest())'; }

for name in k2-agents k2-backup; do
  read -r tag digest < <(python3 -Ic '
import json, sys
image = json.load(open(sys.argv[1]))["manifests"][0]
print(image["annotations"]["org.opencontainers.image.ref.name"], image["digest"])' "${images}/${name}/index.json")
  target="docker://${registry}/k2/${name}:${tag}"

  if skopeo inspect --raw "${target}" >"${private}/before" 2>"${private}/error"; then
    if [[ "$(sha256 <"${private}/before")" == "${digest}" ]]; then
      echo "Already in Harbor: k2/${name}:${tag} ${digest}"
      continue
    fi
    echo "k2/${name}:${tag} is already in Harbor with other content. Nothing was replaced." >&2
    exit 1
  elif ! grep -qiE 'manifest unknown|name unknown|not found' "${private}/error"; then
    cat "${private}/error" >&2
    exit 1
  fi

  skopeo copy --quiet --preserve-digests "oci:${images}/${name}:${tag}" "${target}"
  skopeo inspect --raw "${target}" >"${private}/after"
  if [[ "$(sha256 <"${private}/after")" != "${digest}" ]]; then
    echo "k2/${name}:${tag}: Harbor's copy doesn't match ${digest}. Don't deploy it." >&2
    exit 1
  fi
  echo "Pushed and checked: k2/${name}:${tag} ${digest}"
done
