# frozen_string_literal: true

# Works out which map data setup.sh needs, from the public US Census county boundaries.
# Runs in location-fetch and never sees the database or any location data.
#   areas.rb plan        write what is not in the cache yet to /build/plan, print the tile jobs
#   areas.rb boundaries  print every county (name, already covered?, shape), for finding new ones
# Areas come from LOCATION_EXTRA_AREAS plus the lists `setup.sh auto` keeps in the cache.
require 'json'
require 'zip'
require 'fileutils'

CACHE = "#{ENV.fetch('BUILD_DIR', '/build')}/cache"
PLAN = "#{ENV.fetch('BUILD_DIR', '/build')}/plan"
ZOOM = 8         # map pieces are whole tiles of this zoom (about 120 km), so they never overlap
INSET = 0.0001   # degrees; keeps a piece from touching its neighbours

def slug(name) = name.unicode_normalize(:nfd).downcase.gsub(/[^a-z0-9 -]/, '').strip.gsub(/[ -]+/, '-')

def ring(xml) = xml[%r{<coordinates>(.*?)</coordinates>}m, 1].split.map { |c| c.split(',').first(2).map(&:to_f) }

def polygons(xml)
  xml.scan(%r{<Polygon.*?</Polygon>}m).map do |p|
    p.scan(%r{<(outer|inner)BoundaryIs>(.*?)</\1BoundaryIs>}m).sort_by { |kind, _| kind == 'outer' ? 0 : 1 }.map { |_, r| ring(r) }
  end
end

# { "utah" => { "grand-county" => [polygon, ...] } }
def counties
  kml = Zip::File.open("#{CACHE}/counties.zip") { |z| z.glob('*.kml').first.get_input_stream.read }.force_encoding('UTF-8')
  kml.scan(%r{<Placemark.*?</Placemark>}m).each_with_object(Hash.new { |h, k| h[k] = {} }) do |mark, all|
    field = ->(n) { mark[%r{<SimpleData name="#{n}">(.*?)</SimpleData>}m, 1] }
    all[slug(field['STATE_NAME'])][slug(field['NAMELSAD'])] = polygons(mark)
  end
end

def feature(polys) = { type: 'Feature', properties: {}, geometry: { type: 'MultiPolygon', coordinates: polys } }.to_json

# ── Map tiles ──
def tile_x(lon) = ((lon + 180) / 360 * 2**ZOOM).floor.clamp(0, 2**ZOOM - 1)

def tile_y(lat)
  r = lat * Math::PI / 180
  ((1 - Math.log(Math.tan(r) + 1 / Math.cos(r)) / Math::PI) / 2 * 2**ZOOM).floor.clamp(0, 2**ZOOM - 1)
end

def lat_of(y) = Math.atan(Math.sinh(Math::PI * (1 - 2.0 * y / 2**ZOOM))) * 180 / Math::PI

def box_tiles(w, s, e, n) = (tile_x(w)..tile_x(e)).to_a.product((tile_y(n)..tile_y(s)).to_a)

def tiles_of(polys)
  polys.flat_map do |p|
    lons, lats = p.first.transpose
    box_tiles(lons.min, lats.min, lons.max, lats.max)
  end.uniq
end

def tile_shape(tiles)
  feature(tiles.map do |x, y|
    w, e = [x, x + 1].map { |v| v * 360.0 / 2**ZOOM - 180 }
    n, s = [y, y + 1].map { |v| lat_of(v) }
    w += INSET; s += INSET; e -= INSET; n -= INSET
    [[[w, s], [e, s], [e, n], [w, n], [w, s]]]
  end)
end

# ── Which areas ──
ALL = counties
abort 'Could not read the county boundaries' if ALL.size < 50
ALL.default = nil

def list(name) = File.exist?("#{CACHE}/#{name}") ? File.readlines("#{CACHE}/#{name}", chomp: true) : []

# { "utah" => ["grand-county"], "wyoming" => :whole }
def parse(areas)
  areas.map(&:strip).reject(&:empty?).each_with_object({}) do |area, all|
    state, county, extra = area.split('/')
    abort "Unknown state in LOCATION_EXTRA_AREAS: #{area}" if ALL[state].nil? || extra
    if county.nil?
      all[state] = :whole
    elsif ALL[state].key?(county)
      all[state] = (all[state] || []) | [county] unless all[state] == :whole
    else
      near = ALL[state].keys.select { |k| k.start_with?(county[0, 3]) }
      abort "Unknown county in LOCATION_EXTRA_AREAS: #{area}. Close matches: #{near.empty? ? 'none' : near.join(', ')}"
    end
  end
end

chosen = ENV.fetch('LOCATION_EXTRA_AREAS', '').split(',') + list('auto.txt')

case ARGV[0]
when 'plan'
  wanted = parse(chosen + list('auto.pending'))
  FileUtils.rm_rf(PLAN)
  FileUtils.mkdir_p(PLAN, mode: 0o700)
  shape = ->(state) { wanted[state] == :whole ? ALL[state].values.flatten(1) : ALL[state].values_at(*wanted[state]).flatten(1) }

  # Places: a state file is downloaded again only when its list of counties changed.
  states = wanted.map do |state, list|
    key = list == :whole ? 'whole' : list.sort.join("\n")
    File.write("#{PLAN}/#{state}.areas", key)
    File.write("#{PLAN}/#{state}.geojson", feature(shape[state]))
    have = File.exist?("#{CACHE}/#{state}.osm.pbf") && File.exist?("#{CACHE}/#{state}.areas") && File.read("#{CACHE}/#{state}.areas") == key
    "#{state} #{list == :whole ? 'whole' : 'cut'} #{have ? 'have' : 'get'}\n"
  end
  File.write("#{PLAN}/states.txt", states.join)

  # Map: one piece for the main region, then one per state for tiles no other piece holds.
  have = Dir.glob("#{CACHE}/tiles-*.txt").flat_map { |f| File.readlines(f, chomp: true).map { |l| l.split.map(&:to_i) } }
  number = Dir.glob("#{CACHE}/tiles-*.txt").map { |f| f[/tiles-(\d+)/, 1].to_i }.max || 0
  piece = lambda do |tiles, wide|
    name = "tiles-#{number += 1}"
    File.write("#{PLAN}/#{name}.txt", tiles.map { |t| t.join(' ') }.join("\n"))
    File.write("#{PLAN}/#{name}.keep.geojson", tile_shape(tiles))
    # The tile server is asked for the whole state; the counties are cut out on this machine.
    File.write("#{PLAN}/#{name}.wide.geojson", tile_shape(wide)) if wide
    have.concat(tiles)
    puts "#{name} #{wide ? 'wide' : 'direct'}"
  end
  piece.call(box_tiles(*ENV.fetch('LOCATION_MAP_BBOX').split(',').map(&:to_f)), nil) if have.empty?
  wanted.each_key do |state|
    fresh = tiles_of(shape[state]) - have
    piece.call(fresh, tiles_of(ALL[state].values.flatten(1))) unless fresh.empty?
  end
when 'boundaries'
  wanted = parse(chosen)
  base = ENV.fetch('LOCATION_OSM_PBF_URL', '')[%r{/us/([a-z-]+)-latest}, 1]
  ALL.each do |state, list|
    list.each do |county, polys|
      covered = state == base || wanted[state] == :whole || wanted[state]&.include?(county)
      puts "#{state}/#{county}\t#{covered ? 't' : 'f'}\t#{{ type: 'MultiPolygon', coordinates: polys }.to_json}"
    end
  end
else
  abort 'usage: areas.rb plan|boundaries'
end
