# Mounted into Dawarich as config/initializers/zz_venue_tags.rb.
#
# Dawarich 1.26.1 never tags a place by itself. When a place's OpenStreetMap type is first
# stored or changes, this adds a tag for that type, plus "Serves Alcohol" where it applies.
# Nothing else triggers it, so a tag you remove stays removed. `location/setup.sh tag-places`
# tags the places you already had.
#
# Dawarich takes any tag as a sign that you confirmed the place: it shows it on the map and
# never cleans it up. NotConfirmed and StillCleanedUp make it ignore automatic tags there.
# location/test/smoke.sh checks all of this, so an upgrade that breaks it fails in CI.
module VenueTags
  ALCOHOL = 'Serves Alcohol'
  # A guess for restaurants: most do, and OpenStreetMap's type does not say. Cafes and hotels
  # are left out for the same reason.
  ALCOHOL_TYPES = %w[bar biergarten brewery distillery nightclub pub restaurant winery].freeze
  NOT_VENUES = %w[boundary highway place].freeze   # borders, streets, towns and plain addresses
  COLOR = '#5D6D7E'
  ICONS = {
    'Bar' => '🍸', 'Biergarten' => '🍺', 'Brewery' => '🍻', 'Cafe' => '☕', 'Cinema' => '🎬', 'Fast food' => '🍔',
    'Fuel' => '⛽', 'Hotel' => '🏨', 'Park' => '🌳', 'Pub' => '🍺', 'Restaurant' => '🍴', 'Supermarket' => '🛒',
    ALCOHOL => '🍷'
  }.freeze

  # Tag names for a place, the type first: Dawarich uses the first tag's icon and color.
  def self.names_for(geodata)
    properties = (geodata['properties'] if geodata.is_a?(Hash)) || {}
    type = properties['osm_value'].to_s.strip.downcase
    return [] if type.empty? || %w[yes no].include?(type) || NOT_VENUES.include?(properties['osm_key'])

    [type.tr('_', ' ').capitalize, (ALCOHOL if ALCOHOL_TYPES.include?(type))].compact
  end

  # Tags on places that match the place's own type. The same tag on another place is yours.
  def self.taggings
    type = "LOWER(BTRIM(places.geodata -> 'properties' ->> 'osm_value'))"
    automatic = Tagging.where(taggable_type: 'Place').joins(:tag).joins('JOIN places ON places.id = taggings.taggable_id')
                       .where("LOWER(tags.name) = REPLACE(#{type}, '_', ' ') OR (LOWER(tags.name) = ? AND #{type} IN (?))",
                              ALCOHOL.downcase, ALCOHOL_TYPES)
    Tagging.where(id: automatic.select(:id))
  end

  def self.changed(place)
    before, after = place.saved_change_to_geodata.map { |geodata| names_for(geodata) }
    return if before == after

    (before - after).each do |name|
      Tagging.where(taggable_type: 'Place', taggable_id: place.id, tag_id: named(place, name).select(:id)).delete_all
    end
    add(place, after - before)
  end

  # insert_all skips rows that exist, so two jobs doing the same place cannot collide.
  def self.add(place, names = names_for(place.geodata))
    return if renamed?(place)

    names.each do |name|
      unless named(place, name).exists?
        Tag.insert_all([{ user_id: place.user_id, name: name, icon: ICONS[name], color: COLOR }], unique_by: %i[user_id name])
      end
      tag = named(place, name).first
      next if tag.privacy_zone?   # would hide the place on the map

      Tagging.insert_all([{ tag_id: tag.id, taggable_type: 'Place', taggable_id: place.id }],
                         unique_by: %i[taggable_type taggable_id tag_id])
    end
  end

  def self.named(place, name)
    Tag.where(user_id: place.user_id).where('LOWER(tags.name) = ?', name.downcase)
  end

  # You gave it a name that is not the venue's ("Sam's flat" above a bar).
  def self.renamed?(place)
    venue = place.geodata.dig('properties', 'name').to_s
    place.name_locked? && (venue.blank? || !place.name.downcase.include?(venue.downcase))
  end

  module NotConfirmed
    def tagged
      super.where(id: Tagging.where(taggable_type: 'Place').where.not(id: VenueTags.taggings.select(:id)).select(:taggable_id))
    end
  end

  module StillCleanedUp
    def call
      Place.transaction do
        VenueTags.taggings.where(taggable_id: @place_id).delete_all
        super || raise(ActiveRecord::Rollback)   # kept after all: put the tags back
      end || false
    end
  end

  # The map's timeline offers the first 8 tags by name. Show "Serves Alcohol", then the
  # most used ones.
  module TimelineTags
    def index
      super
      @timeline_tags = current_user.tags.left_joins(:taggings).group('tags.id').limit(20).order(
        Arel.sql("(LOWER(tags.name) = '#{ALCOHOL.downcase}') DESC, COUNT(taggings.id) DESC, tags.name")
      ).to_a
    end
  end
end

Rails.application.config.to_prepare do
  Place.after_commit(on: %i[create update], if: :saved_change_to_geodata?) { VenueTags.changed(self) }
  Place.singleton_class.prepend(VenueTags::NotConfirmed)
  Places::DeleteIfOrphan.prepend(VenueTags::StillCleanedUp)
  Map::MaplibreController.prepend(VenueTags::TimelineTags)
end
