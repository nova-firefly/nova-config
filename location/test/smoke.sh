#!/usr/bin/env bash
# End-to-end test of the location stack with made-up data, for a THROWAWAY machine only
# (GitHub Actions, see .github/workflows/location-smoke.yml). It writes a test .env and
# creates containers, so it refuses to run anywhere else.
set -euo pipefail
[[ "${GITHUB_ACTIONS:-}" == "true" && "${RUNNER_ENVIRONMENT:-}" == "github-hosted" ]] || { echo "CI only"; exit 1; }
cd "$(dirname "$0")/../.."
[[ ! -e .env ]] || { echo ".env exists, refusing"; exit 1; }

HOST=location.nova.test
ok()   { echo "PASS  $*"; }
fail() { echo "FAIL  $*"; exit 1; }
expect() { [[ "$2" == "$3" ]] && ok "$1 ($2)" || fail "$1: got '$2', wanted '$3'"; }
web()  { curl -sk --resolve "$HOST:443:$PROXY_IP" "$@"; }
code() { web -o /dev/null -w '%{http_code}' "$@"; }
sql()  { docker exec location-db psql -U location -d location -Atc "$1"; }
on_exit() { rc=$?; [[ $rc -eq 0 ]] || { docker ps -a; for c in location-app location-gateway location-geocoder location-tiles location-backup location-db; do echo "── $c"; docker logs --tail 40 "$c" 2>&1 || true; done; }; exit $rc; }
trap on_exit EXIT

echo "── 1. Merged but not configured: nova.sh must skip the stack and succeed"
cp .env.example .env
sed -i -E 's/^(NOVA_DOMAIN)=.*/\1=nova.test/; s/^NTFY_TOPIC=.*/NTFY_TOPIC=/; s/^NOVA_CONFIG_PATH=.*//' .env
./nova.sh up location | tee /tmp/out; grep -q "location: no active services" /tmp/out && ok "skipped without .env values" || fail "not skipped"
[[ -z "$(docker ps -aq -f name=location-)" ]] && ok "no containers created"

echo "── 2. Setup with the demo region"
sudo mkdir -p /srv/location
key=$(openssl rand -hex 32)
{ echo "COMPOSE_PROFILES=location"; echo "PUID=1000"; echo "PGID=1000"; echo "TZ=UTC"
  echo "LOCATION_DB_PASSWORD=$(openssl rand -hex 32)"; echo "LOCATION_SECRET_KEY_BASE=$(openssl rand -hex 64)"
  echo "LOCATION_INGEST_KEY=$key"; echo "LOCATION_BACKUP_PASSPHRASE=$(openssl rand -hex 32)"; } >> .env
if [[ -s /tmp/osm/region.osm.pbf ]]; then   # cached by the workflow, served from this machine
  (cd /tmp/osm && for f in region delaware-latest; do md5sum $f.osm.pbf > $f.osm.pbf.md5; done && exec python3 -m http.server 8088 >/dev/null 2>&1) &
  sleep 1; echo "LOCATION_OSM_PBF_URL=http://172.17.0.1:8088/region.osm.pbf" >> .env
  echo "LOCATION_US_EXTRACTS_URL=http://172.17.0.1:8088" >> .env
fi
sed -i 's|^LOCATION_EXTRA_AREAS=.*|LOCATION_EXTRA_AREAS=delaware/kent-county|' .env
location/setup.sh

location/test/mcp.sh start

echo "── 3. Start behind Traefik, with a password prompt standing in for Authelia"
mkdir -p /tmp/traefik
cat > /tmp/traefik/dyn.yaml <<YAML
http:
  middlewares:
    authelia:
      basicAuth:
        removeHeader: true
        users: ['test:$(openssl passwd -apr1 test)']
YAML
docker run -d --name traefik --network traefik_default \
  -v /var/run/docker.sock:/var/run/docker.sock:ro -v /tmp/traefik:/dyn:ro traefik:v3.6 \
  --providers.docker.exposedByDefault=false --providers.docker.network=traefik_default \
  --providers.file.directory=/dyn --entrypoints.websecure.address=:443 >/dev/null
# Straight to the container: port 443 on the CI machine may be taken.
PROXY_IP=$(docker inspect -f '{{.NetworkSettings.Networks.traefik_default.IPAddress}}' traefik); export PROXY_IP
./nova.sh up location
wait_healthy() { # the app plus the five others that have a healthcheck
  for _ in $(seq 90); do
    [[ $(docker ps -q --filter name=location- --filter health=healthy | wc -l) -eq 6 ]] && { ok "all containers healthy"; return; }; sleep 5
  done; fail "not healthy: $(docker ps -a --filter name=location- --format '{{.Names}} {{.Status}}')"
}
wait_healthy

echo "── 4. Least privilege and isolation"
expect "app process user" "$(docker exec location-app stat -c %u /proc/1)" 1000
expect "app effective capabilities" "$(docker exec location-app awk '/CapEff/{print $2}' /proc/1/status)" 0000000000000000
[[ -z "$(docker ps --filter name=location- --format '{{.Ports}}' | grep -- '->' || true)" ]] && ok "no host ports" || fail "host port published"
docker exec location-app wget -q -T 5 -t 1 -O /dev/null https://github.com && fail "app reached the internet" || ok "app has no internet"
docker exec location-geocoder wget -q -T 5 -O /dev/null https://github.com && fail "geocoder reached the internet" || ok "geocoder has no internet"
for net in location_db location_edge location_geo; do expect "$net internal" "$(docker network inspect "location_$net" -f '{{.Internal}}')" true; done
docker run --rm --network traefik_default alpine:3 nc -zw3 location-db 5432 2>/dev/null && fail "database reachable from traefik_default" || ok "database unreachable from traefik_default"

echo "── 5. First login page, then the upload key"
expect "web page needs a login" "$(code "https://$HOST/")" 401
node location/test/browser.mjs setup
expect "one user exists" "$(sql 'select count(*) from users')" 1
api=$(sql 'select api_key from users limit 1'); echo "::add-mask::$api"
echo "LOCATION_DAWARICH_API_KEY=$api" >> .env
sed -i '0,/^LOCATION_DAWARICH_API_KEY=$/{//d}' .env
./nova.sh recreate location location-gateway; wait_healthy; sleep 3
rails_run() { # the app key is a secret file, so `docker exec` has to load it itself
  # shellcheck disable=SC2016  # expanded inside the container
  docker exec -u 1000 location-app sh -c 'export SECRET_KEY_BASE="$(cat /run/secrets/location_secret_key_base)"; exec bundle exec rails runner "$1"' sh "$1"
}
value() { sed -n "s/^$1=//p" .env | tail -1; }
docker ps -aq --filter name=location- | xargs docker inspect > /tmp/inspect.json
grep -qE "$api|$(value LOCATION_SECRET_KEY_BASE)|$(value LOCATION_BACKUP_PASSPHRASE)" /tmp/inspect.json &&
  fail "docker inspect shows a key that opens the history" || ok "docker inspect shows no key that opens the history"

U="https://$HOST/ingest/owntracks"; J='Content-Type: application/json'
expect "upload without key"        "$(code -X POST -H "$J" -d '{}' "$U")" 401
expect "upload with wrong key"     "$(code -X POST -H "$J" -H 'Authorization: Bearer nope' -d '{}' "$U")" 401
expect "upload with empty key"     "$(code -X POST -H "$J" -H 'Authorization: Bearer ' -d '{}' "$U")" 401
expect "GET on upload path"        "$(code -H "Authorization: Bearer $key" "$U")" 401
expect "upload key cannot read"    "$(code -H "Authorization: Bearer $key" "https://$HOST/api/v1/visits")" 401
expect "oversized upload"          "$(code -X POST -H "$J" -H "Authorization: Bearer $key" -d "$(printf '%05000d' 0)" "$U")" 413

echo "── 6. A made-up evening: a bar, then a restaurant"
# Nearest named venue of a type that is at least `min` metres from "lon lat". Closer than the
# visit radius (100 m by default), Dawarich merges two venues into one visit.
near() { # type min "lon lat"
  docker exec location-app wget -qO- "http://location-geocoder:2322/reverse?lon=7.4246&lat=43.7357&radius=5&limit=50&osm_tag=amenity:$1" |
    jq -r --argjson min "$2" --argjson x "${3% *}" --argjson y "${3#* }" '
      [.features[]|select(.properties.name)
       |select(((((.geometry.coordinates[0]-$x)*80400)|.*.)+(((.geometry.coordinates[1]-$y)*111200)|.*.)|sqrt)>=$min)][0]
      |[(.geometry.coordinates|map(tostring)|join(" ")),.properties.name]|@tsv'
}
IFS=$'\t' read -r bar_at bar_name < <(near bar 0 "7.4246 43.7357")
IFS=$'\t' read -r food_at food_name < <(near restaurant 400 "$bar_at")
echo "bar: $bar_name / restaurant: $food_name"
day=$(date -u -d yesterday +%F)
point() { # "lon lat" time
  local lon=${1% *} lat=${1#* }
  jq -cn --argjson lat "$lat" --argjson lon "$lon" --argjson tst "$(date -u -d "$day $2" +%s)" \
    '{_type:"location",tid:"ha",lat:$lat,lon:$lon,acc:12,tst:$tst}'
}
{ for m in 00 03 06; do point "7.4130 43.7300" "18:$m"; done
  for m in 15 20 25 30 35 40 45 50 55; do point "$bar_at" "18:$m"; done
  for m in 00 05 10; do point "$bar_at" "19:$m"; done
  for m in 16 18; do point "7.4180 43.7320" "19:$m"; done
  for m in 25 30 35 40 45 50 55; do point "$food_at" "19:$m"; done
  for m in 00 05 10 15; do point "$food_at" "20:$m"; done
  for m in 25 28 31; do point "7.4130 43.7300" "20:$m"; done; } > /tmp/track.jsonl
send() { while read -r p; do c=$(code -X POST -H "$J" -H "Authorization: Bearer $key" -d "$p" "$U"); [[ $c == 200 ]] || fail "upload returned $c"; sleep 1; done < /tmp/track.jsonl; }
send; n=$(sql 'select count(*) from points'); expect "points stored" "$n" "$(wc -l < /tmp/track.jsonl)"
send; expect "same points again are ignored" "$(sql 'select count(*) from points')" "$n"

rails_run "
  Point.find_each { |p| ReverseGeocodingJob.perform_now('Point', p.id) }
  VisitSuggestingJob.perform_now(user_id: User.first.id, start_at: '${day}T00:00:00Z', end_at: '${day}T23:59:59Z')"
sleep 20
web -u test:test "https://$HOST/api/v1/visits?api_key=$api&start_at=${day}T00:00:00Z&end_at=${day}T23:59:59Z" > /tmp/visits.json
jq -r '.[]|[.started_at,.ended_at,.name,.place.name,.status]|@tsv' /tmp/visits.json
jq -e --arg n "$bar_name"  'any(.[]; (.place.name//"")==($n+" (Bar)"))' /tmp/visits.json >/dev/null && ok "bar visit has name and type" || fail "bar visit missing"
jq -e --arg n "$food_name" 'any(.[]; (.place.name//"")==($n+" (Restaurant)"))' /tmp/visits.json >/dev/null && ok "restaurant visit has name and type" || fail "restaurant visit missing"
sql "select p.name, p.geodata->'properties'->>'osm_key', p.geodata->'properties'->>'osm_value' from visits v join places p on p.id=v.place_id"

echo "── 6a. Venue tags"
tagged() { # place name
  docker exec -i location-db psql -U location -d location -At -v name="$1" <<< "select coalesce(string_agg(distinct t.name, ','), '') from places p join taggings g on g.taggable_type='Place' and g.taggable_id=p.id join tags t on t.id=g.tag_id where p.name=:'name'"
}
expect "tag on the bar"        "$(tagged "$bar_name (Bar)")" "Bar,Serves Alcohol"
expect "tag on the restaurant" "$(tagged "$food_name (Restaurant)")" Restaurant
sql 'delete from taggings' >/dev/null
rails_run "Place.find_each { |p| ReverseGeocodingJob.perform_now('place', p.id) }"
expect "removed tags stay removed" "$(sql 'select count(*) from taggings')" 0
location/setup.sh tag-places
expect "tag-places tags the bar" "$(tagged "$bar_name (Bar)")" "Bar,Serves Alcohol"
location/setup.sh tag-places | grep -q '^0 places tagged' && ok "a second run adds nothing" || fail "tag-places is not stable"
# shellcheck disable=SC2016  # Ruby, not shell
rails_run '
  def check(what, good) = good ? puts("PASS  #{what}") : abort("FAIL  #{what}")
  u = User.first
  make = lambda do |name, type, key = "amenity", **more|
    u.places.create!(name: name, latitude: 43.70, longitude: 7.40, source: :photon,
                     geodata: { "properties" => { "name" => "Made Up", "osm_key" => key, "osm_value" => type } }, **more)
  end
  names = ->(place) { Tag.joins(:taggings).where(taggings: { taggable_type: "Place", taggable_id: place.id }).pluck(:name).sort }
  a = make.call("Made Up (Pub)", "pub")
  check "a new pub is tagged", names.call(a) == ["Pub", "Serves Alcohol"] && a.reload.tags.first.name == "Pub"
  check "a venue tag does not confirm the place", Place.unconfirmed_for(u).exists?(a.id)
  a.update!(geodata: { "properties" => { "name" => "Made Up", "osm_value" => "brewery" } })
  check "the tag follows a changed type", names.call(a) == ["Brewery", "Serves Alcohol"]
  a.tags << u.tags.create!(name: "Mine")
  check "your own tag confirms the place", !Place.unconfirmed_for(u).exists?(a.id)
  check "your own tag prevents cleanup", !Places::DeleteIfOrphan.call(a.id) && names.call(a) == ["Brewery", "Mine", "Serves Alcohol"]
  b = make.call("Made Up (Bar)", "bar")
  check "a venue tag does not prevent cleanup", Places::DeleteIfOrphan.call(b.id) && !Place.exists?(b.id) && names.call(b).empty?
  c = make.call("Home of Sam", "bar", user_named: true)
  check "a place with your own name is left alone", names.call(c).empty?
  d = make.call("Made Up", "bar", user_named: true)
  check "a venue you picked yourself is tagged", names.call(d) == ["Bar", "Serves Alcohol"]
  d.update!(geodata: { "properties" => { "name" => "Made Up", "osm_key" => "amenity", "osm_value" => "fast_food" } })
  check "Serves Alcohol goes when the type no longer fits", names.call(d) == ["Fast food"]
  e = make.call("Made Up (Restaurant)", "restaurant")
  check "a restaurant is not marked as serving alcohol", names.call(e) == ["Restaurant"]
  e.tags << u.tags.find_by!(name: "Serves Alcohol")
  check "adding Serves Alcohol by hand confirms the place", !Place.unconfirmed_for(u).exists?(e.id)
  f = make.call("Made Up (Residential)", "residential", "highway")
  check "a street gets no tag", names.call(f).empty?
  [a, c, d, e, f].each(&:destroy!)
  u.tags.find_by(name: "Mine").destroy!' || fail "venue tags"

echo "── 6b. Claude connector (mcp stack)"
BAR="$bar_name" location/test/mcp.sh check
wait_healthy

echo "── 6c. Immich: find photos, add a location to one, and nothing else"
ikey=$(openssl rand -hex 16); echo "::add-mask::$ikey"
docker run -d --name immich_server --network traefik_default -e "KEY=$ikey" -e "DAY=$day" \
  -v "$PWD/location/test/immich.mjs:/immich.mjs:ro" node:22-alpine node /immich.mjs >/dev/null
sleep 2
relay() { # method path [key]
  docker exec immich_server node -e 'const [m,p,k]=process.argv.slice(1); fetch("http://location-gateway:8083"+p,{method:m,headers:{"x-api-key":k||"","content-type":"application/json"},body:m==="GET"?undefined:"{}"}).then(r=>console.log(r.status))' "$@"
}
photo=/api/assets/00000000-0000-4000-8000-000000000001
expect "photo search with a wrong key" "$(relay POST /api/search/metadata nope)" 401
expect "photo details with the key"    "$(relay GET "$photo" "$ikey")" 200
seen() { docker exec immich_server wget -qO- http://127.0.0.1:2283/calls; }
before=$(seen | jq '.calls|length')
expect "deleting photos"               "$(relay DELETE /api/assets "$ikey")" 404
expect "deleting one photo"            "$(relay DELETE "$photo" "$ikey")" 405
expect "original photo"                "$(relay GET "$photo/original" "$ikey")" 404
expect "changing many photos at once"  "$(relay PUT /api/assets "$ikey")" 404
expect "other Immich pages"            "$(relay GET /api/users/me "$ikey")" 404
expect "GET on photo search"           "$(relay GET /api/search/metadata "$ikey")" 405
expect "blocked calls that reached Immich" "$(( $(seen | jq '.calls|length') - before ))" 0
docker exec location-app wget -q -T 5 -t 1 -O /dev/null http://immich_server:2283/calls && fail "app reached Immich directly" || ok "app cannot reach Immich directly"

rails_run "
  r = Immich::ConnectionTester.new('http://location-gateway:8083', '$ikey').call
  abort r.inspect unless r[:success]
  u = User.first
  u.update!(settings: u.settings.merge('immich_url' => 'http://location-gateway:8083', 'immich_api_key' => '$ikey'))" && ok "Dawarich's own Immich connection test" || fail "Dawarich's Immich connection test"
enrich() { web -u test:test -X POST -H "$J" -d @- "https://$HOST/api/v1/immich/$1?api_key=$api"; }
echo "{\"start_date\":\"$day\",\"end_date\":\"$day\"}" | enrich enrich/scan > /tmp/scan.json
expect "photos without a location that were matched" "$(jq -r '[.matches[].immich_asset_id]|join(",")' /tmp/scan.json)" "${photo##*/}"
jq '{assets:[.matches[]|{immich_asset_id,latitude,longitude}]}' /tmp/scan.json | enrich enrich > /tmp/enrich.json
expect "location updates sent, failed" "$(jq -r '"\(.pending),\(.failed)"' /tmp/enrich.json)" "1,0"
expect "fields changed in Immich" "$(seen | jq -r '.photos[0].sent')" "latitude,longitude"
expect "photo that had a location is unchanged" "$(seen | jq -r '.photos[1]|"\(.sent) \(.exifInfo.latitude)"')" "null 43.7311"
seen | jq -e --argjson lon "${bar_at% *}" --argjson lat "${bar_at#* }" '.photos[0].exifInfo|((.latitude-$lat)|fabs)<0.0001 and ((.longitude-$lon)|fabs)<0.0001' >/dev/null && ok "the photo is now at the bar" || fail "wrong location on the photo"
for _ in $(seq 20); do [[ $(seen | jq --arg p "GET $photo" '[.calls[]|select(.==$p)]|length') -ge 2 ]] && break; sleep 3; done
[[ $(seen | jq --arg p "GET $photo" '[.calls[]|select(.==$p)]|length') -ge 2 ]] && ok "Dawarich checked the saved location" || fail "saved location never checked"
docker rm -f immich_server >/dev/null
./nova.sh recreate location location-gateway >/dev/null; wait_healthy; ok "gateway starts without Immich"

echo "── 7. Imports: Google Timeline (Android), GPX, GeoJSON"
cat > /tmp/Timeline.json <<JSON
{"semanticSegments":[
 {"startTime":"2025-03-01T09:00:00.000Z","endTime":"2025-03-01T11:00:00.000Z","timelinePath":[{"point":"43.7384°, 7.4246°","time":"2025-03-01T09:10:00.000Z"},{"point":"43.7390°, 7.4250°","time":"2025-03-01T09:20:00.000Z"}]},
 {"startTime":"2025-03-01T11:00:00.000Z","endTime":"2025-03-01T12:00:00.000Z","visit":{"hierarchyLevel":0,"probability":0.9,"topCandidate":{"placeId":"made-up","semanticType":"UNKNOWN","probability":0.9,"placeLocation":{"latLng":"43.7396°, 7.4270°"}}}}],
 "rawSignals":[],"userLocationProfile":{}}
JSON
cat > /tmp/walk.gpx <<'GPX'
<?xml version="1.0"?><gpx version="1.1" creator="test" xmlns="http://www.topografix.com/GPX/1/1"><trk><name>made up</name><trkseg>
<trkpt lat="43.7340" lon="7.4200"><time>2025-03-02T09:00:00Z</time></trkpt><trkpt lat="43.7345" lon="7.4205"><time>2025-03-02T09:01:00Z</time></trkpt><trkpt lat="43.7350" lon="7.4210"><time>2025-03-02T09:02:00Z</time></trkpt></trkseg></trk></gpx>
GPX
echo '{"type":"FeatureCollection","features":[{"type":"Feature","geometry":{"type":"Point","coordinates":[7.4215,43.7355]},"properties":{"timestamp":1741000000}},{"type":"Feature","geometry":{"type":"Point","coordinates":[7.4216,43.7356]},"properties":{"timestamp":1741000060}}]}' > /tmp/points.geojson
for f in Timeline.json walk.gpx points.geojson; do expect "import $f accepted" "$(code -u test:test -F "file=@/tmp/$f" "https://$HOST/api/v1/imports?api_key=$api")" 201; done
for _ in $(seq 30); do [[ "$(sql 'select count(*) from imports where processed=0 or processed is null')" == 0 ]] && break; sleep 3; done
sleep 10
web -u test:test "https://$HOST/api/v1/imports?api_key=$api" | jq -r '.[]|[.name,.source,.status,.points_count,.error_message]|@tsv' | tee /tmp/imports.tsv
expect "imports with points" "$(sql 'select count(distinct import_id) from points where import_id is not null')" 3

echo "── 7b. A new county is noticed and added automatically"
pois() { docker exec location-app wget -qO- "http://location-geocoder:2322/reverse?lon=$1&lat=$2&radius=3&limit=5&osm_tag=amenity:restaurant" | jq '.features|length'; }
[[ "$(pois -75.524 39.158)" -gt 0 ]] && ok "restaurants found in the listed county" || fail "listed county has no places"
expect "restaurants in the county not listed" "$(pois -75.385 38.690)" 0
tile() { web -u test:test -o /dev/null -w '%{size_download}' "https://$HOST/basemap/$1.mvt"; }
[[ "$(tile 14/4754/6252)" -gt 1000 ]] && ok "map detail in the listed county" || fail "no map detail in the listed county"
stay() { for m in 00 05 10 15 20 25 30 35; do point "$1" "$2:$m"; done; }
# A restaurant from OpenStreetMap with nothing else nearby
day=$(date -u -d '3 days ago' +%F)
{ stay "-75.5240 39.1580" 10; stay "-75.1901488 38.6580942" 15; } > /tmp/track.jsonl; send
rails_run "VisitSuggestingJob.perform_now(user_id: User.first.id, start_at: '${day}T00:00:00Z', end_at: '${day}T23:59:59Z')"
label() { sql "select coalesce(p.name, v.location_label, 'Unknown Location') from visits v left join places p on p.id=v.place_id where v.deleted_at is null and v.started_at::date='$day' and extract(hour from v.started_at) between 14 and 15 limit 1"; }
sleep 5; before=$(label); echo "label before: $before"
[[ -n "$before" && "$before" != *Grill* ]] && ok "visit in the new county has no venue yet" || fail "expected a visit without a venue"
location/setup.sh missing | tee /tmp/missing
grep -q 'delaware/sussex-county' /tmp/missing && ok "visited county without map data is listed" || fail "missing county not listed"
grep -q 'delaware/kent-county' /tmp/missing && fail "covered county listed as missing" || ok "covered county is not listed"
grep -qE '[0-9]+\.[0-9]{2}' /tmp/missing && fail "coordinates in the list" || ok "the list has no coordinates"
# With an image that cannot be downloaded it must stop early, say so and change nothing
sed -i.bak 's|iboates/osmium:1.19.0@sha256:b051|iboates/osmium:1.19.0@sha256:0000|' location/compose.yaml
if location/setup.sh auto > /tmp/noimage 2>&1; then fail "missing image not noticed"; fi
mv location/compose.yaml.bak location/compose.yaml
grep -q 'AUTO: FAILED, could not download the image iboates/osmium:1.19.0' /tmp/noimage && ok "a missing image is reported before downloading" || { cat /tmp/noimage; fail "unclear message for a missing image"; }
! grep -q 'Map tiles' /tmp/noimage && ok "nothing was downloaded" || fail "downloads started without the image"
# The map must switch even when a later step fails: here the place files cannot be downloaded
if bash -c 'sed "s|^run location-fetch osm\$|echo \"made-up failure\"; exit 1|" location/setup.sh > location/setup-broken.sh && bash location/setup-broken.sh auto' > /tmp/broken 2>&1; then fail "made-up failure not triggered"; fi
rm -f location/setup-broken.sh; grep -q 'made-up failure' /tmp/broken || { cat /tmp/broken; fail "stopped somewhere else"; }
for _ in $(seq 10); do [[ "$(tile 14/4770/6281)" -gt 1000 ]] && break; sleep 2; done
[[ "$(tile 14/4770/6281)" -gt 1000 ]] && ok "the new map is in use although the update failed later" || fail "map waits for the place index"
expect "places still come from the old index" "$(pois -75.385 38.690)" 0
location/setup.sh auto | tee /tmp/auto; grep -q 'AUTO: added 1 new counties' /tmp/auto && ok "the new county was added" || fail "auto did not add it"
grep -qiE 'delaware|sussex' /tmp/auto && fail "auto output names the place" || ok "auto output has counts only"
[[ "$(pois -75.385 38.690)" -gt 0 ]] && ok "restaurants found in the new county" || fail "new county has no places"
[[ "$(pois -75.524 39.158)" -gt 0 ]] && ok "the first county is still there" || fail "first county lost"
[[ "$(tile 14/4770/6281)" -gt 1000 ]] && ok "map detail in the new county" || fail "no map detail in the new county"
for _ in $(seq 36); do [[ "$(label)" == "Holly Lake Grill (Restaurant)" ]] && break; sleep 5; done
expect "the earlier visit now has its venue and type" "$(label)" "Holly Lake Grill (Restaurant)"
location/setup.sh auto | tee /tmp/auto; grep -q 'AUTO: nothing new' /tmp/auto && ok "a second run does nothing" || fail "auto is not stable"
day=$(date -u -d yesterday +%F)

echo "── 8. Full export"
rails_run "Users::ExportData.new(User.first).export; e = User.first.exports.last; puts \"export #{e.status} #{e.file.byte_size > 0}\"" | tee /tmp/export
grep -q "export completed true" /tmp/export && ok "full export written" || fail "export"

echo "── 9. The map loads and contacts nothing but this host"
node location/test/browser.mjs map "$day"

echo "── 10. Encrypted backup and restore test"
docker exec location-backup bash /backup.sh now
docker exec location-backup sh -c 'head -c 8 $(ls /backup/*.db.enc | tail -1)' | grep -q Salted && ok "dump is encrypted" || fail "dump not encrypted"
location/restore-test.sh | tee /tmp/restore; grep -q "RESTORE TEST PASSED" /tmp/restore && ok "restore test" || fail "restore test"

echo "── 11. Real restore: lose the points, then bring them back"
before=$(sql 'select count(*) from points')
docker stop location-app >/dev/null; sql 'delete from points' >/dev/null
docker exec location-backup bash /backup.sh restore-live
docker start location-app >/dev/null; wait_healthy
expect "points after restore" "$(sql 'select count(*) from points')" "$before"
expect "visits readable after restore" "$(code -u test:test "https://$HOST/api/v1/visits?api_key=$api&start_at=${day}T00:00:00Z&end_at=${day}T23:59:59Z")" 200
docker exec location-backup bash /backup.sh decrypt-files | tar -tf - | grep -q . && ok "uploads can be decrypted" || fail "uploads archive"

echo "── 12. Rate limit"
for _ in $(seq 80); do code -X POST -H "$J" -d '{}' "$U"; echo; done | sort | uniq -c | tee /tmp/rate; grep -q 429 /tmp/rate && ok "rate limit applies" || fail "no rate limit"

echo "── 13. No coordinates in container logs"
for c in location-app location-gateway location-geocoder location-tiles traefik; do docker logs "$c" 2>&1 | grep -E '43\.7[0-9]{2}|38\.658|38\.690|39\.158|[?&]lat=' | head -3 | sed "s/^/$c: /" || true; done | tee /tmp/leak
[[ ! -s /tmp/leak ]] && ok "logs are clean" || fail "coordinates in logs"

docker stats --no-stream --format 'table {{.Name}}\t{{.MemUsage}}'; sudo sh -c 'du -sh /srv/location/*' ; docker images --format '{{.Size}}\t{{.Repository}}' | sort -u
echo "ALL TESTS PASSED"
