#!/bin/bash
# restore-test.sh
# Purpose: Prove that a backup of the food-tracker database can be opened and restored
# Scope: Runs on the machine of the private age key's owner; never touches the cluster or the live database
# Overview: Checks the backup's checksum, starts a throwaway Postgres container without network, decrypts the backup
#     straight into it (no decrypted file is written), prints the row count of every table, and removes the
#     container with its data. Any error exits non-zero. Never prints content.
# Dependencies: docker or podman, age, sha256sum or shasum
# Usage: ./apps/food-tracker/backup/restore-test.sh <backup>.dump.age <private key file>
#     The file <backup>.dump.age.sha256 must be in the same folder as the backup.
# Related: backup.sh, ../backup.yaml, ../README.md (Restore)

set -euo pipefail

IMAGE="docker.io/library/postgres:17.12-bookworm@sha256:b05ed042e6779f57c6a9b67eb475035c254a7ac8b6dfb1280491aa5bd83da3b8"

fail() {
  echo "RESTORE TEST FAILED: $1" >&2
  exit 1
}

[[ $# -eq 2 ]] || fail "usage: restore-test.sh <backup>.dump.age <private key file>"
backup="$1"
key="$2"
[[ -r "${backup}" ]] || fail "can't read ${backup}"
[[ -r "${backup}.sha256" ]] || fail "can't read ${backup}.sha256"
[[ -r "${key}" ]] || fail "can't read the private key file"
command -v age >/dev/null || fail "age isn't installed"
engine="$(command -v docker || command -v podman)" || fail "docker or podman isn't installed"

if command -v sha256sum >/dev/null; then
  actual="$(sha256sum <"${backup}" | cut -d' ' -f1)"
else
  actual="$(shasum -a 256 <"${backup}" | cut -d' ' -f1)"
fi
[[ "${actual}" == "$(cut -d' ' -f1 <"${backup}.sha256")" ]] || fail "the checksum doesn't match: damaged file?"
echo "Checksum: ok"

container="food-restore-test-$$"
trap '"${engine}" rm --force --volumes "${container}" >/dev/null 2>&1 || true' EXIT
# Without a network nobody can reach this Postgres, so it needs no password.
"${engine}" run --detach --name "${container}" --network none --env POSTGRES_HOST_AUTH_METHOD=trust \
  --env POSTGRES_DB=food_restore_test "${IMAGE}" >/dev/null

# Over 127.0.0.1, because the image's first, temporary server listens on its socket only.
ready=""
for _ in {1..60}; do
  if "${engine}" exec "${container}" pg_isready --quiet --host=127.0.0.1; then
    ready=yes
    break
  fi
  sleep 1
done
[[ -n "${ready}" ]] || fail "the throwaway Postgres didn't start"

age --decrypt --identity "${key}" "${backup}" \
  | "${engine}" exec --interactive "${container}" \
    pg_restore --username=postgres --exit-on-error --no-owner --dbname=food_restore_test \
  || fail "the backup couldn't be decrypted or restored"

query="SELECT format('SELECT %L, count(*) FROM %I.%I', schemaname || '.' || tablename, schemaname, tablename)
  FROM pg_tables WHERE schemaname NOT IN ('pg_catalog', 'information_schema') ORDER BY 1 \\gexec"
echo "Rows per table:"
"${engine}" exec --interactive "${container}" psql --username=postgres --dbname=food_restore_test \
  --no-align --tuples-only --field-separator=': ' --set=ON_ERROR_STOP=1 <<<"${query}"
echo "OK: ${backup##*/} can be decrypted and restored"
