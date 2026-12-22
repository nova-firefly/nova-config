#!/bin/bash
# Runs inside location-fetch (called by setup.sh). Downloads public map data only.
set -euo pipefail

PHOTON_VERSION="1.3.0"
PHOTON_SHA256="a89707c0045e4807b2a1180e132e68e108d998709f48b6c94b98a6e281f571a5"
ASSETS_COMMIT="028c18f713baecad011301ff7a69acc39bcc2ae7"   # protomaps/basemaps-assets
COUNTIES_URL="https://www2.census.gov/geo/tiger/GENZ2024/kml/cb_2024_us_county_500k.zip"
COUNTIES_SHA256="6b8cb48faba362e629fa179c77a01e3df4472d25730c7275a1cced3f940e6a69"

get() { wget -q --tries=6 --waitretry=20 --retry-connrefused --timeout=60 -O "$2" "$1"; }

get_osm() { # url file
  get "$1" "$2"
  get "$1.md5" /build/region.md5
  chmod a+r "$2"
  [[ "$(cut -d' ' -f1 /build/region.md5)" == "$(md5sum "$2" | cut -d' ' -f1)" ]] \
    || { echo "OSM extract checksum mismatch, run setup again" >&2; exit 1; }
}

areas() { # county boundaries for the whole US: the same download whatever you chose
  [[ -d /build/cache ]] || mkdir -m 700 /build/cache
  if ! echo "${COUNTIES_SHA256}  /build/cache/counties.zip" | sha256sum -c --quiet >/dev/null 2>&1; then
    get "$COUNTIES_URL" /build/cache/counties.zip
    echo "${COUNTIES_SHA256}  /build/cache/counties.zip" | sha256sum -c --quiet >&2
  fi
  cd /var/app && bundle exec ruby /areas.rb "$1"
}

case "${1:?usage: fetch.sh <step>, see setup.sh}" in
  photon)
    if echo "${PHOTON_SHA256}  /photon/photon.jar" | sha256sum -c --quiet 2>/dev/null; then
      echo "Photon ${PHOTON_VERSION} already present"; exit 0
    fi
    get "https://github.com/komoot/photon/releases/download/${PHOTON_VERSION}/photon-${PHOTON_VERSION}.jar" /build/photon.jar
    echo "${PHOTON_SHA256}  /build/photon.jar" | sha256sum -c --quiet
    mv /build/photon.jar /photon/photon.jar
    ;;
  assets)   # map fonts and icons
    get "https://codeload.github.com/protomaps/basemaps-assets/tar.gz/${ASSETS_COMMIT}" /build/assets.tar.gz
    rm -rf /build/assets && mkdir /build/assets
    tar -xzf /build/assets.tar.gz -C /build/assets --strip-components=1
    rm -rf /maps/assets/fonts /maps/assets/sprites
    cp -r /build/assets/fonts /build/assets/sprites /maps/assets/
    chmod -R a+rX /maps/assets
    rm -rf /build/assets /build/assets.tar.gz
    ;;
  plan|boundaries) areas "$1" ;;
  forget)   # the list of automatically added counties stays
    [[ -d /build/cache ]] || mkdir -m 700 /build/cache
    rm -f /build/cache/*.pbf /build/cache/*.areas /build/cache/base.url /build/cache/*.pmtiles /build/cache/tiles-*.txt
    ;;
  queue) cat > /build/cache/auto.pending ;;   # becomes permanent in publish-geocoder
  has-overview) if [[ -f /build/cache/overview.pmtiles ]]; then echo yes; else echo no; fi ;;
  keep)     # a finished map piece moves to the cache, its tile list last
    mv "/build/plan/$2.pmtiles" "/build/cache/$2.pmtiles"
    if [[ -f "/build/plan/$2.txt" ]]; then mv "/build/plan/$2.txt" "/build/cache/$2.txt"; fi
    rm -f /build/plan/wide.pmtiles
    ;;
  pieces)
    echo /build/cache/overview.pmtiles
    for t in /build/cache/tiles-*.txt; do echo "${t%.txt}.pmtiles"; done
    ;;
  osm)
    if [[ "$(cat /build/cache/base.url 2>/dev/null || true)" != "$LOCATION_OSM_PBF_URL" ]]; then
      get_osm "$LOCATION_OSM_PBF_URL" /build/cache/base.osm.pbf
      echo "$LOCATION_OSM_PBF_URL" > /build/cache/base.url
    fi
    while read -r state _ need; do
      if [[ "$need" == get ]]; then get_osm "${LOCATION_US_EXTRACTS_URL}/${state}-latest.osm.pbf" "/build/plan/${state}.osm.pbf"; fi
    done < /build/plan/states.txt
    ;;
  publish-tiles)
    chmod a+r /build/basemap.pmtiles
    mv /build/basemap.pmtiles /maps/tiles/basemap.pmtiles
    ;;
  publish-geocoder)
    [[ -d /build/photon/photon_data ]] || { echo "Photon import produced no data" >&2; exit 1; }
    rm -rf /photon/photon_data.new && cp -r /build/photon/photon_data /photon/photon_data.new
    rm -rf /photon/photon_data.old
    if [[ -d /photon/photon_data ]]; then mv /photon/photon_data /photon/photon_data.old; fi
    mv /photon/photon_data.new /photon/photon_data
    rm -rf /photon/photon_data.old /build/photon /build/region.osm.pbf /build/region.md5 /build/plan
    if [[ -f /build/cache/auto.pending ]]; then
      cat /build/cache/auto.pending >> /build/cache/auto.txt; rm /build/cache/auto.pending
    fi
    ;;
  *) echo "unknown step: $1" >&2; exit 1 ;;
esac
