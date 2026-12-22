#!/bin/sh
# Runs inside location-cut (called by setup.sh), without any network. Cuts the wanted
# counties out of each state file and joins them with the main region.
set -eu
cd /build
files="base.osm.pbf"
while read -r state how; do
  if [ "$how" = whole ]; then
    files="$files areas/$state.osm.pbf"
  else
    osmium extract --no-progress -s smart -S types=multipolygon,boundary \
      -p "areas/$state.geojson" "areas/$state.osm.pbf" -O -o "areas/$state.cut.osm.pbf"
    files="$files areas/$state.cut.osm.pbf"
  fi
done < areas/states.txt
# Neighbouring files from different days can hold two versions of one road or border.
# time-filter keeps only the newest: the importer refuses duplicates.
# shellcheck disable=SC2086  # file names without spaces, meant to split
osmium merge --no-progress $files -O -o merged.osm.pbf
osmium time-filter --no-progress merged.osm.pbf -O -o region.osm.pbf
rm -f merged.osm.pbf base.osm.pbf areas/*.osm.pbf
ls -l region.osm.pbf
