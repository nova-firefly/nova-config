# frozen_string_literal: true

# Works out which map areas setup.sh needs, from the public US Census county boundaries.
# Runs in location-fetch and never sees the database or any location data.
#   areas.rb plan        check LOCATION_EXTRA_AREAS and write the cutting shapes to /build/areas
#   areas.rb boundaries  print every county (slug, already covered?, shape) for `setup.sh missing`
require 'json'
require 'zip'

DIR = ENV.fetch('AREAS_DIR', '/build/areas')

def slug(name) = name.unicode_normalize(:nfd).downcase.gsub(/[^a-z0-9 -]/, '').strip.gsub(/[ -]+/, '-')

def ring(xml) = xml[%r{<coordinates>(.*?)</coordinates>}m, 1].split.map { |c| c.split(',').first(2).map(&:to_f) }

def polygons(xml)
  xml.scan(%r{<Polygon.*?</Polygon>}m).map do |p|
    p.scan(%r{<(outer|inner)BoundaryIs>(.*?)</\1BoundaryIs>}m).sort_by { |kind, _| kind == 'outer' ? 0 : 1 }.map { |_, r| ring(r) }
  end
end

# { "utah" => { "grand-county" => [polygon, ...] } }
def counties
  kml = Zip::File.open("#{DIR}/counties.zip") { |z| z.glob('*.kml').first.get_input_stream.read }.force_encoding('UTF-8')
  kml.scan(%r{<Placemark.*?</Placemark>}m).each_with_object(Hash.new { |h, k| h[k] = {} }) do |mark, all|
    field = ->(n) { mark[%r{<SimpleData name="#{n}">(.*?)</SimpleData>}m, 1] }
    all[slug(field['STATE_NAME'])][slug(field['NAMELSAD'])] = polygons(mark)
  end
end

def feature(polys) = { type: 'Feature', properties: {}, geometry: { type: 'MultiPolygon', coordinates: polys } }

ALL = counties
abort 'Could not read the county boundaries' if ALL.size < 50
ALL.default = nil

# { "utah" => ["grand-county"], "wyoming" => :whole }
wanted = ENV.fetch('LOCATION_EXTRA_AREAS', '').split(',').map(&:strip).reject(&:empty?).each_with_object({}) do |area, all|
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
shape = ->(state) { wanted[state] == :whole ? ALL[state].values.flatten(1) : ALL[state].values_at(*wanted[state]).flatten(1) }

case ARGV[0]
when 'plan'
  Dir.glob("#{DIR}/*.{geojson,txt}").each { |f| File.delete(f) }
  w, s, e, n = ENV.fetch('LOCATION_MAP_BBOX').split(',').map(&:to_f)
  box = [[[w, s], [e, s], [e, n], [w, n], [w, s]]]
  wanted.each_key { |state| File.write("#{DIR}/#{state}.geojson", feature(shape[state]).to_json) }
  File.write("#{DIR}/states.txt", wanted.map { |state, c| "#{state} #{c == :whole ? 'whole' : 'cut'}\n" }.join)
  # The tile server is asked for whole states; the counties are cut out on this machine.
  File.write("#{DIR}/tiles-fetch.geojson", feature([box] + wanted.keys.flat_map { |state| ALL[state].values.flatten(1) }).to_json)
  File.write("#{DIR}/tiles-keep.geojson", feature([box] + wanted.keys.flat_map { |state| shape[state] }).to_json)
when 'boundaries'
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
