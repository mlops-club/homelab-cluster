#!/bin/bash
# backup.sh
# Purpose: Write one checked, encrypted dump of the food-tracker database to the NAS
# Scope: Runs in the backup image, started by CronJob backup (../backup.yaml)
# Overview: Dumps the database to the scratch volume, reads the whole dump back with pg_restore, refuses a dump
#     without any table, encrypts it with age to a .partial file, and renames that file once everything has
#     succeeded. Older backups are removed only after that. Any error exits non-zero. Logs sizes and counts,
#     never content.
# Dependencies: bash, pg_dump, pg_restore, pg_isready, age, coreutils
# Environment: PGHOST, PGUSER, PGDATABASE, PGPASSWORD, AGE_RECIPIENT (public key), KEEP (default 14),
#     DEST (/backup), SCRATCH (/scratch)
# Related: Dockerfile, restore-test.sh, ../backup.yaml, ../README.md (Backup)

set -euo pipefail
umask 077

fail() {
  echo "BACKUP FAILED: $1" >&2
  exit 1
}
trap 'echo "BACKUP FAILED: error in line ${LINENO}" >&2' ERR

keep="${KEEP:-14}"
dest="${DEST:-/backup}/archives"
dump="${SCRATCH:-/scratch}/food-tracker.dump"

[[ "${AGE_RECIPIENT:-}" =~ ^age1[0-9a-z]{50,}$ ]] \
  || fail "AGE_RECIPIENT isn't an age public key: put it in apps/food-tracker/backup.yaml"
[[ "${keep}" =~ ^[1-9][0-9]*$ ]] || fail "KEEP must be 1 or more"

# The network rules reach a new pod after a few seconds.
for attempt in {1..30}; do
  pg_isready --quiet --timeout=3 && break
  [[ "${attempt}" -lt 30 ]] || fail "Postgres doesn't answer"
  sleep 2
done

mkdir -p "${dest}"
chmod 0755 "${dest}"
find "${dest}" -maxdepth 1 -name '*.partial' -mmin +1440 -delete

pg_dump --format=custom --file="${dump}"
pg_restore --file=/dev/null "${dump}"
tables="$(pg_restore --list "${dump}" | grep -c ' TABLE DATA ' || true)"
[[ "${tables}" -gt 0 ]] || fail "the dump has no tables: wrong or empty database?"

name="food-tracker-$(date -u +%Y%m%dT%H%M%SZ).dump.age"
partial="${dest}/${name}.partial"
trap 'rm -f -- "${partial}" "${dump}"' EXIT
age --recipient "${AGE_RECIPIENT}" --output "${partial}" "${dump}"
[[ "$(head -c 21 "${partial}")" == "age-encryption.org/v1" ]] || fail "the backup has no age header"
sync "${partial}"
digest="$(sha256sum <"${partial}" | cut -d' ' -f1)"
echo "${digest}  ${name}" >"${dest}/${name}.sha256"
# Encrypted, so readable for everyone: the key's owner copies it from the NAS with another account.
chmod 0644 "${partial}" "${dest}/${name}.sha256"
mv -- "${partial}" "${dest}/${name}"
echo "wrote ${name}: $(stat -c %s "${dest}/${name}") bytes, ${tables} tables"

mapfile -t backups < <(find "${dest}" -maxdepth 1 -name 'food-tracker-*.dump.age' -printf '%f\n' | sort -r)
for old in "${backups[@]:keep}"; do
  rm -- "${dest}/${old}"
  rm -f -- "${dest}/${old}.sha256"
  echo "removed ${old}"
done
echo "OK: $((${#backups[@]} < keep ? ${#backups[@]} : keep)) backups kept (limit ${keep})"
