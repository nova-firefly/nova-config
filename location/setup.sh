#!/usr/bin/env bash
# Prepares the location stack: folders, local geocoder index and map tiles.
# Usage: location/setup.sh          full run (first time, or to refresh map data)
#        location/setup.sh sizes    show download sizes and free space, change nothing
#        location/setup.sh dirs     only create folders and fix their owners
# Safe to re-run: the running stack keeps its old data until the new data is complete.
set -euo pipefail
cd "$(dirname "$0")"
[[ -f .env ]] || { echo "No .env found. Copy .env.example to .env first." >&2; exit 1; }
set -o allexport; source ./.env; set +o allexport

DATA="${LOCATION_DATA_PATH:-/srv/location}"
MAX_BYTES=5000000000   # stop and ask above 5 GB

run() { docker compose run --rm -T "$@"; }
step() { echo; echo "==> $*"; }

sizes() {
  : "${LOCATION_OSM_PBF_URL:?set LOCATION_OSM_PBF_URL in .env}"
  : "${LOCATION_MAP_BBOX:?set LOCATION_MAP_BBOX in .env}"
  local bytes
  bytes=$(curl -fsSIL --retry 5 --retry-all-errors "$LOCATION_OSM_PBF_URL" | tr -d '\r' | awk 'tolower($1)=="content-length:"{n=$2} END{print n+0}')
  echo "OSM extract download:        $((bytes / 1000000)) MB"
  echo "Temporary build space, est.: $((bytes * 15 / 1000000000 + 2)) GB (Docker's disk, freed afterwards)"
  df -h --output=target,avail / | sed 's/^/  /'
  if (( bytes > MAX_BYTES )) && [[ "${LOCATION_ALLOW_LARGE:-}" != "yes" ]]; then
    echo "Over 5 GB. Pick a smaller region, or re-run with LOCATION_ALLOW_LARGE=yes." >&2
    exit 1
  fi
}

cleanup() { docker compose rm -fsv location-nominatim >/dev/null 2>&1 || true; }

case "${1:-all}" in
  sizes) sizes; exit 0 ;;
  dirs|all) ;;
  *) sed -n 2,6p "$0"; exit 1 ;;
esac

[[ "${1:-all}" == "all" ]] && sizes

step "Folders in ${DATA}"
docker volume create location_backup >/dev/null
run location-dirs
[[ "${1:-all}" == "dirs" ]] && exit 0

step "Geocoder program, map fonts and icons"
run location-fetch photon
run location-fetch assets

step "Map tiles for the region"
build=$(curl -fsS --retry 5 --retry-all-errors https://build-metadata.protomaps.dev/builds.json | grep -oE '"key": *"[0-9]{8}\.pmtiles"' | grep -oE '[0-9]{8}' | sort | tail -1)
[[ -n "$build" ]] || { echo "Could not find the current Protomaps build" >&2; exit 1; }
run location-tiles-extract extract "https://build.protomaps.com/${build}.pmtiles" /build/basemap.pmtiles "--bbox=${LOCATION_MAP_BBOX}"
run location-fetch publish-tiles

step "OpenStreetMap extract"
run location-fetch osm

step "Building the place index (the slow part)"
trap cleanup EXIT
cleanup
docker compose up -d location-nominatim
until [[ "$(docker inspect -f '{{.State.Health.Status}}' location-nominatim)" == "healthy" ]]; do
  if [[ "$(docker inspect -f '{{.State.Running}}' location-nominatim)" != "true" ]]; then
    docker logs --tail 40 location-nominatim >&2
    echo "Nominatim import failed (log above)" >&2; exit 1
  fi
  sleep 10
done
run location-geocoder-import
cleanup

step "Switching to the new index"
geocoder_up=$(docker ps -q -f name=^location-geocoder$)
[[ -n "$geocoder_up" ]] && docker stop location-geocoder >/dev/null
run location-fetch publish-geocoder
if [[ -n "$geocoder_up" ]]; then docker start location-geocoder >/dev/null; docker restart location-tiles >/dev/null; fi

step "Done"
echo "Next: ./nova.sh up location"
