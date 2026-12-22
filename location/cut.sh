#!/bin/sh
# Runs inside location-cut (called by setup.sh), without any network. Cuts the wanted
# counties out of newly downloaded state files, then joins everything with the main region.
set -eu
cd "${BUILD_DIR:-/build}"
files="cache/base.osm.pbf"
while read -r state how need; do
  if [ "$need" = get ]; then
    if [ "$how" = whole ]; then
      mv "plan/$state.osm.pbf" "cache/$state.osm.pbf"
    else
      osmium extract --no-progress -s smart -S types=multipolygon,boundary \
        -p "plan/$state.geojson" "plan/$state.osm.pbf" -O -o "cache/$state.osm.pbf"
      rm "plan/$state.osm.pbf"
    fi
    mv "plan/$state.areas" "cache/$state.areas"
  fi
  files="$files cache/$state.osm.pbf"
done < plan/states.txt
# Neighbouring files from different days can hold two versions of one road or border.
# time-filter keeps only the newest: the importer refuses duplicates.
# shellcheck disable=SC2086  # file names without spaces, meant to split
osmium merge --no-progress $files -O -o merged.osm.pbf
osmium time-filter --no-progress merged.osm.pbf -O -o region.osm.pbf
rm -f merged.osm.pbf
chmod a+r region.osm.pbf
