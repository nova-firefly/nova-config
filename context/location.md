# Location History (`location` stack)

Dawarich at `location.${NOVA_DOMAIN}`: places visited, arrival and departure, and the venue
type (bar, pub, brewery, restaurant). Everything runs on nova. The stack is **opt-in**: it does
nothing until `COMPOSE_PROFILES` in `.env` contains `location`.

> **Claude sessions: do not open, query or print real location data.** That covers the
> database, `/srv/location`, `location_backup`, the web page, the API and Dawarich's exports.
> The `search_visits` connector tool counts too: use it only when the user asks a question about
> their own visits. Test with made-up data in CI (`location/test/smoke.sh`).

## How it fits together

| Container | Job | Networks |
|---|---|---|
| `location-gateway` | nginx, the only way in. 8080 = web page, 8081 = upload path, 8082 = Claude connector, 8083 = Dawarich to Immich | `traefik_default`, edge, `location_mcp` |
| `location-app` | Dawarich (web + background jobs) | edge, db, geo |
| `location-db` / `location-redis` | PostGIS / job queue | db |
| `location-geocoder` | Photon: coordinates to place name + OpenStreetMap type | geo |
| `location-tiles` | map tiles for the region | edge |
| `location-backup` | daily encrypted dump | db |

The edge, db, geo and `location_mcp` networks are all `internal: true`. Dawarich, its database
and the geocoder have no route to the internet. Search results can still leave nova, if you turn
on the Claude connector ("Asking Claude" below).

**Why live data is a bind mount.** `LOCATION_DATA_PATH` (default `/srv/location`) is outside
Docker's volume folder on purpose. `volume-sharer` serves every named volume over Samba and
the dev containers mount them all at `/mnt/volumes`. Do not convert it to named volumes. The
one named volume, `location_backup`, holds encrypted files only.

**Venue type.** Photon returns OpenStreetMap's tag and Dawarich stores it with the place.
`location/place-type.rb` makes it show in the name, for example `Some Name (Brewery)`.
OpenStreetMap tags many breweries as `craft=brewery` and some as `amenity=pub` or `bar`, so the
label is only as good as the map. Fix wrong ones at openstreetmap.org, then refresh map data.

**Venue tags.** `location/venue-tags.rb` tags every new place with its type (Bar, Cafe, Fast food,
Supermarket, ...), so you can filter by type. Streets, towns and plain addresses get no tag.
- **Serves Alcohol** is added to bars, beer gardens, breweries, distilleries, nightclubs, pubs,
  restaurants and wineries. For restaurants it's a guess: the map type doesn't say, so remove it
  from the ones that don't. Cafes and hotels don't get it: add it by hand, or change
  `ALCOHOL_TYPES` in that file.
- For places you had before, run `location/setup.sh tag-places` once on the host.
- A tag you remove stays removed, unless you run `tag-places` again. Places you gave a name of
  your own are skipped.
- Dawarich counts any tag as you confirming the place. Tags that match the place's own type don't
  count: the place stays "unconfirmed" and is cleaned up once no visit uses it.
- The map's timeline shows Serves Alcohol first, then the most used tags, 20 at most.

## Outbound connections

| When | From | To | What it reveals |
|---|---|---|---|
| map setup and updates | setup jobs and host `curl` | `download.geofabrik.de` | your region file, and states you visited or listed (not the counties) |
| map setup and updates | setup jobs and host `curl` | `build.protomaps.com`, `build-metadata.protomaps.dev` | your map area, and states you visited or listed (not the counties) |
| map setup and updates | setup jobs | `www2.census.gov` | nothing personal: one file with every US county |
| map setup and updates | setup jobs | `github.com`, `codeload.github.com` | nothing personal |
| image pulls | Docker | Docker Hub | image names |
| daily | WUD | Docker Hub | image names |
| running | the stack's containers | **nothing** | |
| only with the Claude connector on | the `mcp` stack, answering Claude | Anthropic | **your search results: place names, times and coordinates** |
| only when you look at a photo's map in Immich | your browser | `tiles.immich.cloud` | **the map area around the photo** (see "Immich photos") |
| running | your browser, on Dawarich | **only `location.${NOVA_DOMAIN}`** | |

Two locks enforce the rows for the running containers and your browser: the internal networks, and a `Content-Security-Policy`
sent by the gateway that makes the browser refuse other sites. Dawarich's own defaults
(`tyles.dwri.xyz` map tiles, `protomaps.github.io` fonts) are rewritten to local copies.
Links you click yourself still open normally. Backups leave nova only through Backrest.

Consequences, all intended: supporter-badge checks, the "What's New" widget,
Photoprism and other integrations, email, and place names or map detail outside your region
do not work.

## Setup

1. Add the `LOCATION_*` values from `.env.example` to `.env`, and leave
   `LOCATION_DAWARICH_API_KEY` empty for now. Save `LOCATION_BACKUP_PASSPHRASE` in a password
   manager: without it the backups cannot be opened.
2. `location/setup.sh sizes` shows the download size and free disk and changes nothing.
3. `nohup location/setup.sh > ~/location-setup.log 2>&1 &` builds the local map data; `nohup` keeps
   it going if your terminal drops. For a 430 MB extract, allow an hour, 13 GB of temporary disk and
   5 GB of free RAM (2.9 GB seen for the search database on nova, plus 1.3 GB for the import job in
   CI). It keeps 1.3 GB. The log shows `==> Done` when it worked.
4. Add `location` to `COMPOSE_PROFILES`, then `./nova.sh up location`. The first start takes a
   few minutes while Dawarich loads its tables.
5. Open `https://location.${NOVA_DOMAIN}/setup/new` straight away and create the only account.
   The page closes for good once an account exists.
6. In Dawarich, copy the API key from the account settings into `LOCATION_DAWARICH_API_KEY`,
   then `./nova.sh recreate location location-gateway`.
7. Settings → Data processing → "Visit radius (meters)": consider 50 m instead of 100 m. Two venues
   closer together than the radius are merged into one visit.

Secrets are read when a container is created. After changing one in `.env`, use
`./nova.sh recreate location <service>`; `up` does not notice.

## Sending data from Home Assistant

The phone reports to Home Assistant as it does today, and Home Assistant forwards each point
to one upload-only path. Nothing new is exposed: the path accepts private source addresses
only, needs `LOCATION_INGEST_KEY`, allows 60 requests a minute, and cannot read anything.

These changes belong in the Home Assistant config repo. `secrets.yaml`:

```yaml
location_upload_url: "https://location.<your domain>/ingest/owntracks"
location_upload_auth: "Bearer <LOCATION_INGEST_KEY>"
```

`configuration.yaml`, then restart Home Assistant:

```yaml
rest_command:
  location_upload:
    url: !secret location_upload_url
    method: post
    content_type: "application/json"
    headers:
      authorization: !secret location_upload_auth
    payload: >-
      {{ {"_type": "location", "tid": "ha", "lat": lat, "lon": lon,
          "acc": acc, "tst": tst} | to_json }}
```

An automation (replace `device_tracker.my_phone` everywhere with your own phone, nobody else's):

```yaml
alias: Location history upload
mode: queued
max: 20
triggers:
  - trigger: state
    entity_id: device_tracker.my_phone
  - trigger: time_pattern
    minutes: "/5"
variables:
  lat: "{{ state_attr('device_tracker.my_phone', 'latitude') }}"
  lon: "{{ state_attr('device_tracker.my_phone', 'longitude') }}"
  acc: "{{ state_attr('device_tracker.my_phone', 'gps_accuracy') | int(999) }}"
  tst: "{{ states['device_tracker.my_phone'].last_reported | as_timestamp | int }}"
conditions:
  - "{{ lat is number and lon is number and acc <= 100 }}"
  - "{{ now().timestamp() - tst < 1200 }}"
actions:
  - action: rest_command.location_upload
    data: { lat: "{{ lat }}", lon: "{{ lon }}", acc: "{{ acc }}", tst: "{{ tst }}" }
```

The five-minute trigger matters: a visit needs at least three points over five minutes, and a
phone lying on a table may not change state. It repeats the phone's last report with that
report's own time, so a repeat of the same report is ignored and a dead phone sends nothing.

On the phone, in the companion app: allow location "all the time" and turn on Background
location. High accuracy mode finds visits better but uses more battery.

Check the path from the host. `401` is right (reachable, no key). `403` or a timeout means
the name does not resolve to nova's LAN address there:

```bash
curl -s -o /dev/null -w '%{http_code}\n' -X POST https://location.<your domain>/ingest/owntracks
```

Points sent while the stack is down are lost; Home Assistant does not retry. Home Assistant also
keeps positions itself: in its recorder database, in automation traces, and possibly in its log
when an upload fails. Those sit in the `ha_config` volume, which Samba and the dev containers can
read. This stack does not change that. To shrink it, exclude the phone's `device_tracker` from
the recorder, or shorten `purge_keep_days`.

## Asking Claude

Optional and off by default. Claude can search your visits, for example "when was I last at a
brewery?", through Dawarich's built-in MCP endpoint.

> **This sends location data to Claude.** Every search result goes to Anthropic: the visit's name,
> place, city and country, arrival and departure, and the **exact coordinates**. They stay in the
> conversation under your Claude account's data settings. Claude can also run searches you didn't
> spell out, up to 50 visits at a time. Leave `LOCATION_MCP_KEY` empty if you don't want that.

```
Claude -> Traefik -> pomerium -> mcp-token-proxy -> location-gateway:8082 -> Dawarich /api/v1/mcp
          TLS,       sign-in,    adds               checks LOCATION_MCP_KEY,
          rate       one tool    LOCATION_MCP_KEY   swaps in the Dawarich API key
          limit
```

- **One tool:** `search_visits` matches text in visit, place, city, country and area names. Pomerium
  refuses everything else, including `get_latest_location`, `get_timeline`, `get_travel_stats`,
  `get_places_visited` and anything a later version adds. Claude still sees those names in the
  tool list. You can switch them off in the connector's settings.
- **Searching by type** works because the type is part of the name: search for `(Bar)`, `(Pub)`,
  `(Brewery)` or `(Restaurant)`.
- **Two keys:** the Dawarich API key opens everything, so it stays in `location-gateway`.
  `LOCATION_MCP_KEY` only opens port 8082, which only leads to `/api/v1/mcp`. There it would
  allow all five tools, so neither key appears in `docker inspect`.
- **Logs:** Pomerium logs who called which tool and when, never the search or the result.
  `location/mcp-quiet.rb` stops Dawarich from writing search text to its log when a call fails.

### Turn it on

The `mcp` stack must already work (`context/oura-mcp.md` "Setup"), and so must this one, including
`LOCATION_DAWARICH_API_KEY`. On nova, from the nova-config directory:

1. Create the key: `echo "LOCATION_MCP_KEY=$(openssl rand -hex 32)" >> .env`
2. Recreate what changed, location stack first:
   ```bash
   ./nova.sh up location                          # new Dawarich log setting; also makes the network
   ./nova.sh recreate location location-gateway   # loads the new nginx file
   ./nova.sh recreate mcp mcp-token-proxy
   ./nova.sh recreate mcp pomerium
   ```
3. Wait two minutes, then run `./mcp/verify-location-mcp.sh`. It never reads location data.
4. Claude → Settings → Connectors → **Add custom connector**, with only the URL
   `https://location-mcp.${NOVA_DOMAIN}/mcp`. Sign in at Authelia with 2FA. Do this **more than an
   hour** after adding or reconnecting another connector (`context/mcp.md` "Known limits").
5. In the connector's tool settings, turn off every tool except `search_visits`.

### Turn it off

Remove the connector in Claude, empty `LOCATION_MCP_KEY` in `.env`, then
`./nova.sh recreate location location-gateway`. Port 8082 then refuses everyone. To cut off every
connector at once, use the kill switch in `context/mcp.md`. Results already sent to Claude stay in
those conversations until you delete them.

To change the key, set a new value and recreate `location-gateway` and `mcp-token-proxy`.

## Immich photos

Dawarich can show your Immich photos on the map and, with "Enrich Photos", save a location to
photos that have none. It has no network in common with Immich: `location-gateway` port 8083
passes on four calls (search, preview, one photo's details, change one photo) and refuses the
rest, including delete and originals.

1. Immich → Account settings → API keys → new key with only `asset.read`, `asset.view` and
   `asset.update`. Leave out `asset.update` if you do not want Enrich Photos: Immich then refuses it.
2. Dawarich → Settings → Integrations → Immich: URL `http://location-gateway:8083`, and the key.
3. Enrich Photos is in the map's settings panel, under the tools. Pick dates and a tolerance,
   scan, untick what looks wrong, then enrich. A notification reports how many were saved.

Before you enrich:

- **There is no undo button.** Start with one day. Immich changes its database and writes a
  sidecar file (`.xmp`); it does not change the original photo.
- **The location goes where the photo goes.** People you share an album with, and public links
  that show metadata, can see it.
- **Immich's map is not local.** By default your browser loads it from `tiles.immich.cloud`, which
  then sees the area around a photo you open. Immich → Administration → Settings → Map turns the
  map off.
- `asset.update` also covers a photo's description, date and favourite mark. Dawarich 1.26.1
  sends only latitude and longitude; check again when you upgrade.
- Links from Dawarich to a photo in Immich do not open, because they use the internal address.
- "Import Immich data" is something else: it copies photo locations into your history as points.

## Avoiding duplicates

Dawarich ignores a point only if user, time and position are all identical. Two trackers
following the same person never match, so they both count. Use **one live source at a time**:

- OwnTracks or Dawarich's phone app instead of Home Assistant: turn off the automation first.
- History files: import only periods the live source does not cover.
- If an import overlaps anyway, delete that import in Dawarich. Its points go with it.

## Imports

Dawarich → Imports. Accepts Google Timeline, GPX, GeoJSON, OwnTracks `.rec`, KML and others.

**Google Timeline (Android):** Settings → Location → Location services → Timeline → Export
Timeline data. The file stays on the phone until you move it. Import it **before** turning on
the Home Assistant automation, or on the same day. Upload over your home network: Traefik
allows 60 seconds per upload. When it says completed, run Settings → Data processing →
"Re-run detection on full history" (once an hour at most). Places outside your region get no name.

Tested in CI with ten years of made-up data (456,000 points, 37 MB file): stored within 2 minutes,
place lookups done after 50 minutes, Redis peak 135 MB, database 634 MB. Expect it to be slower on
nova. `docker stats location-redis` shows how close it is to its limit.

## Places you travel to

Place names and detailed maps exist for the main region plus the US counties in the cache. A
nightly timer adds counties by itself. Nothing is looked up online per place: Dawarich looks up
every GPS point, so an online service would receive most of a trip's route.

Install once: `sudo ./host-scripts/install-nova-location-areas.sh`. At 02:40 it runs
`location/setup.sh auto`, which:

1. compares visits with public county boundaries, on nova only, and stops if nothing is new;
2. downloads the **state** files, cuts out the new counties and keeps only those;
3. switches to the new map, then rebuilds the place index (as long as the first setup took) while
   the old index keeps working;
4. looks up the GPS points in the new counties again, then re-runs visit detection, so earlier
   visits there get their venue. Confirmed visits are not touched. Until then such a visit shows
   nothing, or a town or county name.

It queues at most about 5 GB of new states per night, most visited first, and continues the next
night. It skips a night with under 5 GB of RAM free, and fails with a push message when disk is
short. Later trips to the same state download that state's places file again but reuse map pieces.

**What it reveals:** Geofabrik and Protomaps see your IP address asking for a state, usually the
night after you got there. Never the county, place or time. To avoid that, do not install the timer
and run `location/setup.sh auto` whenever you like.

- `location/setup.sh missing` lists what the next run would add. **Claude sessions must not run it,
  and must not read `journalctl -u nova-location-areas`**: visited places are personal. The run
  log and push messages contain counts only.
- `LOCATION_EXTRA_AREAS` in `.env` adds counties or whole states before you go there.
- Outside the US nothing is added automatically. Only the main region setting works there.
- The list of added counties is `/srv/location/build/cache/auto.txt`. Delete a line and run
  `location/setup.sh` to drop one, though a visit there adds it again.

## Export and API

- Everything as a zip: Dawarich → account settings → "Export my data". Points alone: Exports.
- API reference: `/api-docs` on the same address. It needs the API key, and Authelia is in
  front, so it is for use from your browser.

## Backups

`location-backup` writes once a day to the `location_backup` volume: a database dump and the
uploaded files, encrypted with `LOCATION_BACKUP_PASSPHRASE`, kept 14 days. A Backrest
plan that covers `/volumes` copies them off the host. Check that such a plan exists and runs:
without one, the backups sit on the same disk as the data. The live database is outside
Backrest's view on purpose. The container turns unhealthy, which Beszel reports, when the
newest backup is older than 26 hours.

```bash
docker exec location-backup bash /backup.sh now   # back up now
location/restore-test.sh                          # restore into a throwaway database, print counts
```

**Real restore** (add a name such as `location-20260101-030000` to pick an older backup):

```bash
docker stop location-app
docker exec location-backup bash /backup.sh restore-live
docker start location-app
```

The replaced database is kept as `location_before_<time>`. Drop it when you are happy:
`docker exec location-db dropdb -U location location_before_<time>`.

Uploaded files, only needed after losing `/srv/location/storage`:

```bash
docker exec location-backup bash /backup.sh decrypt-files | sudo tar -xf - -C /srv/location/storage
```

On a new host: restore the `location_backup` volume from Backrest, put the old `.env` back,
run `location/setup.sh`, `./nova.sh up location`, then the real restore above.

## Upgrades and rollback

Images are pinned and WUD only notifies. Dawarich releases often and migrates its database on
start, so an older image may not run on a newer database.

1. Read the release notes. Change the tag **and** digest in `location/compose.yaml` in a PR.
   The smoke test must pass: it also covers `place-type.rb`, `venue-tags.rb`, `mcp-quiet.rb`, the Claude connector
   and the map rewriting.
2. `docker exec location-backup bash /backup.sh now`
3. Deploy with `./nova.sh up location`.

**Rollback:** put the old tag and digest back, then do a real restore of the backup from step 2
before starting the old version. Do not jump Postgres major versions by changing the tag.

**Refresh map data** once or twice a year: `location/setup.sh`. The stack keeps running. It downloads
everything again, including the counties that were added automatically.

## Turning it off, and deleting everything

Off, keeping data: `./nova.sh down location`, then remove `location` from `COMPOSE_PROFILES`.
Do it in that order: with the profile off, `down` no longer sees the containers.

Delete everything:

```bash
./nova.sh down location
sudo rm -r /srv/location
docker volume rm location_backup
```

Also: turn off the Home Assistant automation, remove the `LOCATION_*` values, and forget the
old snapshots in Backrest, which still hold the encrypted dumps. Home Assistant
keeps its own location history in its recorder database, with or without this stack.

## Monitoring

Kuma checks `/healthz` on the gateway, which confirms the database and job queue answer.
Docker healthchecks cover each service, and Beszel alerts on unhealthy ones. No check notices
that the phone stopped sending: look at the map now and then.

## Troubleshooting

| Symptom | Likely cause |
|---|---|
| Upload returns 401 | wrong `LOCATION_INGEST_KEY`, or the gateway was not recreated after adding the API key |
| Upload returns 403 | request did not come from a private address |
| Immich connection test fails in Dawarich | URL must be exactly `http://location-gateway:8083`; 401 or 403 = wrong key or a missing permission; 502 = `immich_server` is down |
| Claude is signed in but `search_visits` fails | `LOCATION_MCP_KEY` differs or is empty: recreate `location-gateway` and `mcp-token-proxy`. Or this stack is down |
| Claude: "access denied" for a tool | intended for everything except `search_visits` |
| `network location_mcp ... could not be found` | Compose was run directly before `nova.sh` made the network: `./nova.sh up location` |
| Map update fails with "Docker Hub limit?" | too many requests from this address in the last hour, often WUD after several recreates. The next nightly run tries again |
| Map is blank in some places | no map data there: detail exists for the main region and counties already added. The tile server answers 204 for the rest |
| Map is blank everywhere | `setup.sh` not finished, or outside `LOCATION_MAP_BBOX` and `LOCATION_EXTRA_AREAS` |
| `location-geocoder` restarts | `setup.sh` not finished: no `photon.jar` or index |
| Visits have no names | in a county not added yet (`location/setup.sh missing`), or the geocoder was down. Settings → Background jobs → "Start reverse geocoding" |
| Wrong venue in a dense street | open the visit and pick from the nearby places |
