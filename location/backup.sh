#!/bin/bash
# Runs inside location-backup (loop, now, restore-live) and location-restore (restore-test).
# Each backup is three files in /backup:
#   location-<time>.db.enc       pg_dump custom format, encrypted
#   location-<time>.files.enc    tar of uploads and exports, encrypted
#   location-<time>.sha256       written last, so it marks a complete backup
# Encryption: openssl AES-256-CBC, PBKDF2 with 600000 rounds, LOCATION_BACKUP_PASSPHRASE.
set -euo pipefail
umask 077

PASS=/run/secrets/location_backup_passphrase
KDF=(-aes-256-cbc -pbkdf2 -iter 600000 -pass "file:${PASS}")

check_pass() { [[ $(wc -c < "$PASS") -ge 20 ]] || { echo "LOCATION_BACKUP_PASSPHRASE is missing or under 20 characters" >&2; exit 1; }; }

# True only when the database answers and has no user. A database that is down is not
# "waiting": it falls through to a backup that fails loudly.
no_user_yet() {
  case "$(psql -Atc "select to_regclass('public.users') is not null" 2>/dev/null)" in
    f) return 0 ;;
    t) [[ "$(psql -Atc 'select count(*) from users')" == 0 ]] ;;
    *) return 1 ;;
  esac
}

backup() {
  local name; name="location-$(date +%Y%m%d-%H%M%S)"
  cd /backup
  rm -f ./*.part
  pg_dump -Fc --no-owner | openssl enc "${KDF[@]}" -salt -out "${name}.db.enc.part"
  tar -C /storage -cf - . | openssl enc "${KDF[@]}" -salt -out "${name}.files.enc.part"
  mv "${name}.db.enc.part" "${name}.db.enc"
  mv "${name}.files.enc.part" "${name}.files.enc"
  sha256sum "${name}.db.enc" "${name}.files.enc" > "${name}.sha256.part"
  mv "${name}.sha256.part" "${name}.sha256"
  # Prune only after a new backup is complete.
  find . -maxdepth 1 -name 'location-*' -mtime "+${KEEP_DAYS:-14}" -delete
  echo "$(date '+%F %T') backup complete: ${name}"
}

# Choose a backup (newest by default) and check its checksums.
pick() {
  cd /backup
  base="${1:-$(find . -maxdepth 1 -name 'location-*.sha256' | sort | tail -1)}"
  base="${base#./}"; base="${base%.sha256}"
  [[ -n "$base" && -f "${base}.sha256" ]] || { echo "FAIL: no complete backup found" >&2; exit 1; }
  echo "Using ${base}"
  sha256sum -c --quiet "${base}.sha256"
}

decrypt() { openssl enc -d "${KDF[@]}" -in "/backup/${base}.$1.enc"; }

# template0, because this Postgres image pre-creates extensions that collide with the dump.
restore_into() {
  dropdb --if-exists "$1"
  createdb -T template0 "$1"
  decrypt db | pg_restore --no-owner --exit-on-error -d "$1"
}

case "${1:?usage: backup.sh loop|now|restore-test|restore-live|decrypt-files}" in
  now) check_pass; backup ;;
  loop)
    check_pass
    while true; do
      if no_user_yet; then
        [[ -e /tmp/waiting ]] || echo "Waiting for the first Dawarich user before backing up"
        touch /tmp/waiting; sleep 300 & wait $!; continue
      fi
      rm -f /tmp/waiting
      if ! find /backup -name 'location-*.sha256' -mmin -1380 | grep -q .; then
        # A separate process: `backup || ...` would switch off set -e inside the function,
        # and a failed pg_dump could then be recorded as a complete backup.
        bash "$0" now || echo "$(date '+%F %T') backup FAILED, retrying in 1 hour" >&2
      fi
      sleep 3600 & wait $!
    done
    ;;
  restore-test)
    check_pass; pick "${2:-}"
    decrypt files | tar -tf - | wc -l | sed 's/^/files in upload archive: /'
    restore_into restore_test
    # Counts only: no names, dates or coordinates are printed.
    for t in users points visits places imports; do
      printf '%-8s %s rows\n' "$t" "$(psql -d restore_test -Atc "select count(*) from ${t}")"
    done
    [[ "$(psql -d restore_test -Atc 'select count(*) from users')" -gt 0 ]] || { echo "FAIL: restored database has no users" >&2; exit 1; }
    echo "RESTORE TEST PASSED"
    ;;
  restore-live)   # replaces the live database; stop location-app first (context/location.md)
    check_pass; pick "${2:-}"
    restore_into location_restored
    psql -d postgres -v ON_ERROR_STOP=1 -qc "select pg_terminate_backend(pid) from pg_stat_activity where datname='${PGDATABASE}'" >/dev/null
    old="location_before_$(date +%Y%m%d%H%M%S)"
    psql -d postgres -v ON_ERROR_STOP=1 -qc "alter database ${PGDATABASE} rename to ${old}" \
      -c "alter database location_restored rename to ${PGDATABASE}"
    echo "Database restored. The previous one is kept as ${old}; drop it once you are happy."
    ;;
  decrypt-files)   # tar of uploads and exports to stdout
    check_pass; pick "${2:-}" >&2; decrypt files ;;
  *) echo "unknown command: $1" >&2; exit 1 ;;
esac
