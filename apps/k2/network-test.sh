#!/bin/bash
# network-test.sh
# Purpose: Show whether network-block.yaml works, by trying connections from the K2 pod
# Scope: Read-only connection attempts from pod k2-0; sends no login and changes nothing
# Overview: "before" runs without the block and checks that every target can be reached, because a target
#     that is simply down would look blocked later. "after" runs with the block and checks that the
#     internet targets still answer and the internal ones can't be connected to. Exits non-zero if any
#     line is not as expected.
# Dependencies: kubectl with exec rights in namespace k2, K2 running
# Usage: ./apps/k2/network-test.sh before|after
# Related: network-block.yaml, README.md (Network block)

set -euo pipefail

mode="${1:-}"
if [[ "$mode" != before && "$mode" != after ]]; then
  echo "Usage: $0 before|after" >&2
  exit 2
fi

# Prints "<group> <name> <yes|no>": yes means an HTTP answer (open) or a TCP connection (internal).
results="$(kubectl -n k2 exec -i k2-0 -c k2-daemon -- sh <<'SH'
open() {
  code=$(curl -s -o /dev/null -m 10 -w '%{http_code}' "$2" </dev/null)
  if [ "$code" = 000 ]; then echo "open $1 no"; else echo "open $1 yes"; fi
}
internal() {
  time=$(curl -sk -o /dev/null -m 5 -w '%{time_connect}' "$2" </dev/null)
  case "$time" in *[1-9]*) echo "internal $1 yes" ;; *) echo "internal $1 no" ;; esac
}
open claude https://api.anthropic.com/
open azure https://azure.microsoft.com/
open github https://github.com/
open pypi https://pypi.org/simple/
internal kubernetes-api https://10.43.0.1/
internal other-node https://192.168.50.96:6443/
internal own-node https://192.168.50.226:10250/
internal nas-lan telnet://192.168.50.192:2049
internal nas-tailscale telnet://100.117.142.58:2049
echo "end of-test yes"
SH
)"

bad=0
done_seen=0
while read -r group name reached; do
  if [[ "$group" == end ]]; then done_seen=1; continue; fi
  want=yes
  [[ "$mode" == after && "$group" == internal ]] && want=no
  verdict=ok
  if [[ "$reached" != "$want" ]]; then verdict="NOT AS EXPECTED"; bad=1; fi
  printf '%-16s reached=%-4s expected=%-4s %s\n' "$name" "$reached" "$want" "$verdict"
done <<<"$results"

if [[ "$done_seen" -ne 1 ]]; then
  echo "STOP: the test didn't run to its end, so it shows nothing." >&2
  exit 1
fi
if [[ "$bad" -ne 0 ]]; then
  if [[ "$mode" == before ]]; then
    echo "A target that can't be reached now proves nothing in the 'after' run. Fix or replace it first." >&2
  else
    echo "STOP: don't add a sign-in, token or key to K2 until every line is ok." >&2
  fi
  exit 1
fi
echo "All lines are as expected ($mode)."
