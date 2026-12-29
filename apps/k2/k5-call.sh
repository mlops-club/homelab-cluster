#!/bin/bash
# k5-call.sh
# Purpose: Call the K2 daemon's owner API (/cli/...) from an admin's machine
# Scope: One HTTP call inside the k2-daemon container of pod k2-0 in namespace k2
# Overview: Runs curl in the container against 127.0.0.1:7420. The daemon's owner token is read inside
#     the container and reaches curl through a file descriptor, and a request body comes from stdin, so
#     neither appears in a command line, here or in the container. Prints the daemon's answer, which can
#     itself hold a secret (a new API key), and exits non-zero for an HTTP error.
# Dependencies: kubectl with exec rights in namespace k2, K2 running
# Usage: ./apps/k2/k5-call.sh GET '/cli/settings?project=/var/lib/k2/work/golden-rules'
#     printf '{"id":"<id>"}' | ./apps/k2/k5-call.sh POST /cli/api-keys/revoke
#     ./apps/k2/k5-call.sh POST '/cli/workspace/create?path=<path>' </dev/null
# Related: README.md, deploy.sh

set -euo pipefail

if [[ $# -ne 2 || ! "$1" =~ ^(GET|POST)$ || "$2" != /cli/* ]]; then
  echo "Usage: $0 GET|POST /cli/<route>   (a POST body is read from stdin)" >&2
  exit 2
fi
[[ "$1" == POST ]] || exec </dev/null

# shellcheck disable=SC2016 # expanded by the container's shell
kubectl -n k2 exec -i k2-0 -c k2-daemon -- sh -c '
case "$2" in *\?*) sep="&" ;; *) sep="?" ;; esac
[ "$1" = GET ] || set -- "$1" "$2" --data-binary @-
method=$1 route=$2; shift 2
curl -sS --fail-with-body -X "$method" -H "Content-Type: application/json" "$@" -K /dev/fd/3 3<<EOF
url = "http://127.0.0.1:7420${route}${sep}token=$(cat /var/lib/k2/.k2/daemon.token)"
EOF' sh "$1" "$2"
echo
