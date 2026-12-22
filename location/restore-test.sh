#!/usr/bin/env bash
# Restores the newest encrypted backup into a throwaway database, prints row counts, and
# deletes it. The live database is not touched. Usage: location/restore-test.sh
set -euo pipefail
cd "$(dirname "$0")"
cleanup() { docker compose rm -fsv location-restore-db >/dev/null 2>&1 || true; }
trap cleanup EXIT
cleanup
docker compose up -d --wait location-restore-db
docker compose run --rm -T location-restore
