#!/usr/bin/env bash
# Prepares the location stack: folders, local geocoder index and map tiles.
# Usage: location/setup.sh          full run (first time, or to refresh all map data)
#        location/setup.sh auto     add map data for newly visited US counties, if any
#        location/setup.sh missing  list visited US counties without map data, change nothing
#        location/setup.sh sizes    show download sizes and free space, change nothing
#        location/setup.sh tag-places  add venue tags to the places you already had
#        location/setup.sh dirs     only create folders and fix their owners
# Safe to re-run: the running stack keeps its old data until the new data is complete.
set -euo pipefail
cd "$(dirname "$0")"
[[ -f .env ]] || { echo "No .env found. Copy .env.example to .env first." >&2; exit 1; }
set -o allexport; source ./.env; set +o allexport

DATA="${LOCATION_DATA_PATH:-/srv/location}"
US_URL="${LOCATION_US_EXTRACTS_URL:-https://download.geofabrik.de/north-america/us}"
MAX_BYTES=5000000000   # stop and ask above 5 GB; `auto` leaves the rest for the next night
work=$(mktemp -d)

run() { docker compose run --rm -T "$@"; }
step() { echo; echo "==> $*"; }
cleanup() { docker compose rm -fsv location-nominatim >/dev/null 2>&1 || true; }
trap 'rm -rf "$work"' EXIT

remote_size() { curl -fsSIL --retry 5 --retry-all-errors "$1" | tr -d '\r' | awk 'tolower($1)=="content-length:"{n=$2} END{print n+0}'; }

rails_run() { # the app key is a secret file, so `docker exec` has to load it itself
  # shellcheck disable=SC2016  # expanded inside the container
  docker exec -u 1000 location-app sh -c 'export SECRET_KEY_BASE="$(cat /run/secrets/location_secret_key_base)"; exec bundle exec rails runner "$1"' sh "$1"
}

# Before any big download: Docker Hub allows 100 requests an hour without an account, and
# WUD shares that allowance.
get_images() {
  local image images
  images=$(docker compose --profile location-setup config --images | sort -u)
  for image in $images; do
    docker image inspect "$image" >/dev/null 2>&1 && continue
    docker pull -q "$image" >/dev/null || { echo "AUTO: FAILED, could not download the image ${image%%@*} (Docker Hub limit?)"; exit 1; }
  done
}

one_at_a_time() { exec 9<setup.sh; flock -n 9 || { echo "AUTO: skipped, another setup run is active"; exit 0; }; }

sizes() {
  : "${LOCATION_OSM_PBF_URL:?set LOCATION_OSM_PBF_URL in .env}"
  : "${LOCATION_MAP_BBOX:?set LOCATION_MAP_BBOX in .env}"
  local bytes build state states n
  bytes=$(remote_size "$LOCATION_OSM_PBF_URL"); build=$bytes
  echo "Main region download:        $((bytes / 1000000)) MB"
  # Each state is downloaded once, however many of its counties you list.
  states=$(tr ',' '\n' <<< "${LOCATION_EXTRA_AREAS:-}" | tr -d ' ' | cut -d/ -f1 | sort -u)
  for state in $states; do
    n=$(remote_size "${US_URL}/${state}-latest.osm.pbf")
    echo "Extra download, ${state}: $((n / 1000000)) MB (deleted after cutting)"
    bytes=$((bytes + n))
    # Only a state listed whole, without a county, adds its full size to the slow part.
    if tr -d ' ' <<< ",${LOCATION_EXTRA_AREAS}," | grep -q ",${state},"; then build=$((build + n)); fi
  done
  echo "Temporary build space, est.: $((build * 15 / 1000000000 + (bytes - build) * 2 / 1000000000 + 2)) GB, plus a little per county (freed afterwards)"
  echo "Map tiles are extra, about 1.5 times these downloads. Areas that 'auto' added are not counted."
  df -h --output=target,avail / | sed 's/^/  /'
  if (( bytes > MAX_BYTES )) && [[ "${LOCATION_ALLOW_LARGE:-}" != "yes" ]]; then
    echo "Over 5 GB. Pick smaller regions, or re-run with LOCATION_ALLOW_LARGE=yes." >&2
    exit 1
  fi
}

psql_app() { docker exec -i location-db psql -U location -d location -qAt -v ON_ERROR_STOP=1; }

# SQL that loads "name <tab> covered <tab> shape" lines into the temp table `county`.
load_counties() {
  echo "CREATE TEMP TABLE raw (area text, covered boolean, shape text);"
  echo "COPY raw FROM STDIN;"; cat "$1"; echo '\.'
  echo "CREATE TEMP TABLE county AS SELECT area, covered, ST_SetSRID(ST_GeomFromGeoJSON(shape), 4326) AS geom FROM raw;"
  echo "CREATE INDEX ON county USING gist (geom); ANALYZE county;"
}

# "visits|state/county" for visited counties without map data, most visited first; "-" is
# outside the US. Runs entirely on this machine and returns names and counts, no coordinates.
uncovered() {
  run location-fetch boundaries > "$work/shapes"
  {
    load_counties "$work/shapes"
    cat <<'SQL'
CREATE TEMP TABLE stop AS
  SELECT coalesce(p.lonlat::geometry,
                  (SELECT ST_Centroid(ST_Collect(pt.lonlat::geometry)) FROM points pt WHERE pt.visit_id = v.id)) AS geom
  FROM visits v LEFT JOIN places p ON p.id = v.place_id
  WHERE v.deleted_at IS NULL AND v.status <> 2;   -- 2 = declined
SELECT count(*), coalesce(c.area, '-')
FROM stop s LEFT JOIN county c ON ST_Intersects(c.geom, s.geom)
WHERE s.geom IS NOT NULL AND c.covered IS NOT TRUE
GROUP BY c.area ORDER BY count(*) DESC, c.area;
SQL
  } | psql_app
}

# Dawarich looks each GPS point up once and picks a visit's venue from the stored answers, so
# points in the new counties have to forget their "nothing found" and be looked up again.
relookup() {
  local left last=-1 stuck=0
  awk -F'\t' 'NR==FNR{want[$1]; next} $1 in want' "$work/picked" "$work/shapes" > "$work/new-shapes"
  {
    load_counties "$work/new-shapes"
    echo "UPDATE points p SET reverse_geocoded_at = NULL, geodata = '{}' FROM county c WHERE ST_Intersects(c.geom, p.lonlat::geometry);"
  } | psql_app
  rails_run 'Point.not_reverse_geocoded.complete.in_batches(of: 1000) do |batch|
    ids = batch.pluck(:id)
    Sidekiq.redis { |r| r.pipelined { |p| ids.each { |id| p.del(Point.geocode_dedup_key(id)) } } }
    ActiveJob.perform_all_later(ids.map { |id| ReverseGeocodingJob.new("Point", id, force: true) })
  end'
  while (( stuck < 60 )); do   # give up after 10 minutes without progress
    left=$(psql_app <<< "SELECT count(*) FROM points WHERE reverse_geocoded_at IS NULL AND timestamp IS NOT NULL AND lonlat IS NOT NULL")
    (( left == 0 )) && return
    if (( left == last )); then stuck=$((stuck + 1)); else stuck=0; last=$left; fi
    sleep 10
  done
  echo "Lookups stopped with ${left} points left; Dawarich retries them every night"
}

missing() {
  uncovered > "$work/uncovered"
  awk -F'|' '{printf "%6d visits  %s\n", $1, ($2=="-" ? "(outside the US, never added)" : $2)}' "$work/uncovered"
  echo "'location/setup.sh auto' adds these. To choose yourself, use LOCATION_EXTRA_AREAS in .env."
}

# Picks the new counties and queues them. Prints counts only: this output reaches log files.
pick() {
  local area state n total=0 later=0 free ram
  declare -A size
  uncovered > "$work/uncovered"
  : > "$work/picked"
  while IFS='|' read -r _ area; do
    [[ "$area" == "-" ]] && continue
    state=${area%%/*}
    if [[ -z "${size[$state]:-}" ]]; then
      n=$(remote_size "${US_URL}/${state}-latest.osm.pbf" 2>/dev/null) || n=0
      (( n > 0 )) || { size[$state]=none; later=$((later + 1)); continue; }
      n=$((n * 5 / 2))   # the places file plus its map tiles
      if (( total > 0 && total + n > MAX_BYTES )); then size[$state]=none; later=$((later + 1)); continue; fi
      size[$state]=$n; total=$((total + n))
    fi
    if [[ "${size[$state]}" == none ]]; then later=$((later + 1)); else echo "$area" >> "$work/picked"; fi
  done < "$work/uncovered"

  added=$(wc -l < "$work/picked")
  if (( added == 0 )); then echo "AUTO: nothing new (${later} without a download)"; exit 0; fi
  free=$(df --output=avail -B1 / | tail -1); ram=$(awk '/MemAvailable/{print $2 * 1024}' /proc/meminfo)
  if (( free < $(remote_size "$LOCATION_OSM_PBF_URL") * 15 + total + 8000000000 )); then echo "AUTO: FAILED, not enough free disk for ${added} new counties"; exit 1; fi
  if (( ram < 5000000000 )); then echo "AUTO: skipped until the next run, under 5 GB of RAM free"; exit 0; fi
  echo "Adding ${added} counties, about $((total / 1000000)) MB to download, ${later} left for later"
  run location-fetch queue < "$work/picked"
}

case "${1:-all}" in
  sizes) sizes; exit 0 ;;
  missing) missing; exit 0 ;;
  tag-places)   # prints a count only; puts back venue tags you removed by hand
    rails_run 'before = VenueTags.taggings.count
      Place.find_each { |place| VenueTags.add(place) }
      puts "#{VenueTags.taggings.count - before} places tagged"'
    exit 0 ;;
  dirs|all) one_at_a_time ;;
  auto)
    one_at_a_time
    [[ -n "$(docker ps -q -f name=^location-db$)" ]] || { echo "AUTO: skipped, the location stack is not running"; exit 0; } ;;
  *) sed -n 3,8p "$0"; exit 1 ;;
esac

[[ "${1:-all}" == "all" ]] && sizes

step "Folders in ${DATA}"
docker volume create location_backup >/dev/null
run location-dirs
[[ "${1:-all}" == "dirs" ]] && exit 0

if [[ "${1:-all}" == "auto" ]]; then
  step "Looking for new counties"
  pick
else
  run location-fetch forget   # drop cached map data so everything below is fresh
fi

step "Container images"
get_images

step "Geocoder program, map fonts and icons"
run location-fetch photon
run location-fetch assets

step "Working out what to download"
run location-fetch plan > "$work/tiles"

step "Map tiles"
build=$(curl -fsS --retry 5 --retry-all-errors https://build-metadata.protomaps.dev/builds.json | grep -oE '"key": *"[0-9]{8}\.pmtiles"' | grep -oE '[0-9]{8}' | sort | tail -1)
[[ -n "$build" ]] || { echo "Could not find the current Protomaps build" >&2; exit 1; }
planet="https://build.protomaps.com/${build}.pmtiles"
tiles() { run location-tiles-extract "$@" < /dev/null; }
if [[ "$(run location-fetch has-overview)" == no ]]; then
  tiles extract "$planet" /build/plan/overview.pmtiles --maxzoom=7   # the whole world, zoomed out
  run location-fetch keep overview
fi
while read -r name how; do
  if [[ "$how" == wide ]]; then
    tiles extract "$planet" /build/plan/wide.pmtiles --minzoom=8 "--region=/build/plan/${name}.wide.geojson"
    tiles extract /build/plan/wide.pmtiles "/build/plan/${name}.pmtiles" --minzoom=8 "--region=/build/plan/${name}.keep.geojson"
  else
    tiles extract "$planet" "/build/plan/${name}.pmtiles" --minzoom=8 "--region=/build/plan/${name}.keep.geojson"
  fi
  run location-fetch keep "$name" < /dev/null
done < "$work/tiles"
mapfile -t pieces < <(run location-fetch pieces)
tiles merge "${pieces[@]}" /build/basemap.pmtiles
# Switch the map now: it does not depend on the slow steps below, which may still fail.
run location-fetch publish-tiles
if [[ -n "$(docker ps -q -f name=^location-tiles$)" ]]; then docker restart location-tiles >/dev/null; fi

step "OpenStreetMap extracts"
run location-fetch osm
run location-cut

step "Building the place index (the slow part)"
trap 'cleanup; rm -rf "$work"' EXIT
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

step "Switching to the new place index"
geocoder_up=$(docker ps -q -f name=^location-geocoder$)
[[ -n "$geocoder_up" ]] && docker stop location-geocoder >/dev/null
run location-fetch publish-geocoder
if [[ -n "$geocoder_up" ]]; then docker start location-geocoder >/dev/null; fi

if [[ -n "$geocoder_up" && -n "$(docker ps -q -f name=^location-app$)" ]]; then
  for _ in $(seq 60); do [[ "$(docker inspect -f '{{.State.Health.Status}}' location-geocoder)" == healthy ]] && break; sleep 5; done
  # Dawarich keeps lookup answers for a day, including "nothing found here".
  rails_run 'Geocoder::Lookup.get(:photon).cache.expire(:all)'
fi

if [[ "${1:-all}" == "auto" ]]; then
  step "Naming past visits"
  relookup
  # Re-detects the whole history in the background. Visits you confirmed or edited are kept.
  rails_run 'User.ids.each { |id| Visits::UserRedetectJob.perform_later(id) }'
  echo "AUTO: added ${added} new counties"
  exit 0
fi

step "Done"
echo "Next: ./nova.sh up location"
