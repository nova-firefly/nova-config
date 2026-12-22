#!/usr/bin/env bash
# Prepares the location stack: folders, local geocoder index and map tiles.
# Usage: location/setup.sh          full run (first time, or to refresh map data)
#        location/setup.sh sizes    show download sizes and free space, change nothing
#        location/setup.sh dirs     only create folders and fix their owners
#        location/setup.sh missing  list US counties you visited that have no map data yet
# Safe to re-run: the running stack keeps its old data until the new data is complete.
set -euo pipefail
cd "$(dirname "$0")"
[[ -f .env ]] || { echo "No .env found. Copy .env.example to .env first." >&2; exit 1; }
set -o allexport; source ./.env; set +o allexport

DATA="${LOCATION_DATA_PATH:-/srv/location}"
MAX_BYTES=5000000000   # stop and ask above 5 GB

run() { docker compose run --rm -T "$@"; }
step() { echo; echo "==> $*"; }

remote_size() { curl -fsSIL --retry 5 --retry-all-errors "$1" | tr -d '\r' | awk 'tolower($1)=="content-length:"{n=$2} END{print n+0}'; }

sizes() {
  : "${LOCATION_OSM_PBF_URL:?set LOCATION_OSM_PBF_URL in .env}"
  : "${LOCATION_MAP_BBOX:?set LOCATION_MAP_BBOX in .env}"
  local bytes build state states
  bytes=$(remote_size "$LOCATION_OSM_PBF_URL"); build=$bytes
  echo "Main region download:        $((bytes / 1000000)) MB"
  # Each state is downloaded once, however many of its counties you list.
  states=$(tr ',' '\n' <<< "${LOCATION_EXTRA_AREAS:-}" | tr -d ' ' | cut -d/ -f1 | sort -u)
  for state in $states; do
    n=$(remote_size "${LOCATION_US_EXTRACTS_URL:-https://download.geofabrik.de/north-america/us}/${state}-latest.osm.pbf")
    echo "Extra download, ${state}: $((n / 1000000)) MB (deleted after cutting)"
    bytes=$((bytes + n))
    # Only a state listed whole, without a county, adds its full size to the slow part.
    if tr -d ' ' <<< ",${LOCATION_EXTRA_AREAS}," | grep -q ",${state},"; then build=$((build + n)); fi
  done
  echo "Temporary build space, est.: $((build * 15 / 1000000000 + (bytes - build) * 2 / 1000000000 + 2)) GB, plus a little per county (freed afterwards)"
  df -h --output=target,avail / | sed 's/^/  /'
  if (( bytes > MAX_BYTES )) && [[ "${LOCATION_ALLOW_LARGE:-}" != "yes" ]]; then
    echo "Over 5 GB. Pick smaller regions, or re-run with LOCATION_ALLOW_LARGE=yes." >&2
    exit 1
  fi
}

# Runs entirely on this machine and prints county names and counts, never coordinates.
missing() {
  shapes=$(mktemp); trap 'rm -f "$shapes"' EXIT
  run location-fetch boundaries > "$shapes"
  {
    echo "CREATE TEMP TABLE raw (area text, covered boolean, shape text);"
    echo "COPY raw FROM STDIN;"; cat "$shapes"; echo '\.'
    cat <<'SQL'
CREATE TEMP TABLE county AS SELECT area, covered, ST_SetSRID(ST_GeomFromGeoJSON(shape), 4326) AS geom FROM raw;
CREATE INDEX ON county USING gist (geom);
ANALYZE county;
CREATE TEMP TABLE stop AS
  SELECT coalesce(p.lonlat::geometry,
                  (SELECT ST_Centroid(ST_Collect(pt.lonlat::geometry)) FROM points pt WHERE pt.visit_id = v.id)) AS geom
  FROM visits v LEFT JOIN places p ON p.id = v.place_id
  WHERE v.deleted_at IS NULL AND v.status <> 2;   -- 2 = declined
SELECT format('%6s visits  %s', count(*), coalesce(c.area, '(outside the US)'))
FROM stop s LEFT JOIN county c ON ST_Intersects(c.geom, s.geom)
WHERE s.geom IS NOT NULL AND c.covered IS NOT TRUE
GROUP BY c.area ORDER BY count(*) DESC, c.area;
SQL
  } | docker exec -i location-db psql -U location -d location -qAt -v ON_ERROR_STOP=1
  echo "Add the ones you want to LOCATION_EXTRA_AREAS in .env, separated by commas, then run location/setup.sh."
}

cleanup() { docker compose rm -fsv location-nominatim >/dev/null 2>&1 || true; }

case "${1:-all}" in
  sizes) sizes; exit 0 ;;
  missing) missing; exit 0 ;;
  dirs|all) ;;
  *) sed -n 2,7p "$0"; exit 1 ;;
esac

[[ "${1:-all}" == "all" ]] && sizes

step "Folders in ${DATA}"
docker volume create location_backup >/dev/null
run location-dirs
[[ "${1:-all}" == "dirs" ]] && exit 0

if [[ -n "${LOCATION_EXTRA_AREAS:-}" ]]; then
  step "Checking the extra areas"
  run location-fetch plan
fi

step "Geocoder program, map fonts and icons"
run location-fetch photon
run location-fetch assets

step "Map tiles for the region"
build=$(curl -fsS --retry 5 --retry-all-errors https://build-metadata.protomaps.dev/builds.json | grep -oE '"key": *"[0-9]{8}\.pmtiles"' | grep -oE '[0-9]{8}' | sort | tail -1)
[[ -n "$build" ]] || { echo "Could not find the current Protomaps build" >&2; exit 1; }
if [[ -z "${LOCATION_EXTRA_AREAS:-}" ]]; then
  run location-tiles-extract extract "https://build.protomaps.com/${build}.pmtiles" /build/basemap.pmtiles "--bbox=${LOCATION_MAP_BBOX}"
else   # ask for whole states, then cut out the counties here, so nobody learns which ones
  run location-tiles-extract extract "https://build.protomaps.com/${build}.pmtiles" /build/tiles-wide.pmtiles --region=/build/areas/tiles-fetch.geojson
  run location-tiles-extract extract /build/tiles-wide.pmtiles /build/basemap.pmtiles --region=/build/areas/tiles-keep.geojson
fi
run location-fetch publish-tiles

step "OpenStreetMap extract"
run location-fetch osm
if [[ -n "${LOCATION_EXTRA_AREAS:-}" ]]; then run location-cut; fi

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
