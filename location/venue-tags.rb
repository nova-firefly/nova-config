# Mounted into Dawarich as config/initializers/zz_venue_tags.rb.
#
# Dawarich 1.26.1 never tags a place by itself. This adds a tag for the venue type when a
# place's OpenStreetMap type is first stored or changes. Nothing else triggers it, so a tag
# you remove stays removed. `location/setup.sh tag-places` tags the places you already had.
#
# Dawarich takes any tag as a sign that you confirmed the place: it shows it on the map and
# never cleans it up. The two modules at the bottom make it ignore these four tags there.
# location/test/smoke.sh checks all of this, so an upgrade that breaks it fails in CI.
module VenueTags
  # The map's timeline only offers the first 8 tags by name. Dawarich starts with 4, so more
  # types here would push some of yours out.
  TYPES = {
    'bar'        => { name: 'Bar',        icon: '🍸', color: '#8E44AD' },
    'brewery'    => { name: 'Brewery',    icon: '🍻', color: '#D68910' },
    'pub'        => { name: 'Pub',        icon: '🍺', color: '#A04000' },
    'restaurant' => { name: 'Restaurant', icon: '🍴', color: '#C0392B' }
  }.freeze

  def self.type_in(geodata)
    geodata.is_a?(Hash) ? geodata.dig('properties', 'osm_value') : nil
  end

  def self.tags
    Tag.where('LOWER(tags.name) IN (?)', TYPES.values.map { |type| type[:name].downcase })
  end

  def self.taggings
    Tagging.where(taggable_type: 'Place', tag_id: tags.select(:id))
  end

  def self.changed(place)
    before, after = place.saved_change_to_geodata.map { |geodata| type_in(geodata) }
    return if before == after

    old = TYPES[before]
    taggings.where(taggable_id: place.id, tag_id: Tag.where('LOWER(name) = ?', old[:name].downcase)).delete_all if old
    add(place)
  end

  # insert_all skips rows that exist, so two jobs doing the same place cannot collide.
  def self.add(place)
    type = TYPES[type_in(place.geodata)]
    return if type.nil? || renamed?(place)

    mine = Tag.where(user_id: place.user_id).where('LOWER(name) = ?', type[:name].downcase)
    Tag.insert_all([type.merge(user_id: place.user_id)], unique_by: %i[user_id name]) unless mine.exists?
    tag = mine.first
    return if tag.privacy_zone?   # would hide the place on the map

    Tagging.insert_all([{ tag_id: tag.id, taggable_type: 'Place', taggable_id: place.id }],
                       unique_by: %i[taggable_type taggable_id tag_id])
  end

  # You gave it a name that is not the venue's ("Sam's flat" above a bar).
  def self.renamed?(place)
    venue = place.geodata.dig('properties', 'name').to_s
    place.name_locked? && (venue.blank? || !place.name.downcase.include?(venue.downcase))
  end

  module NotConfirmed
    def tagged
      super.where(id: Tagging.where(taggable_type: 'Place').where.not(tag_id: VenueTags.tags.select(:id)).select(:taggable_id))
    end
  end

  module StillCleanedUp
    def call
      Place.transaction do
        VenueTags.taggings.where(taggable_id: @place_id).delete_all
        super || raise(ActiveRecord::Rollback)   # kept after all: put the tag back
      end || false
    end
  end
end

Rails.application.config.to_prepare do
  Place.after_commit(on: %i[create update], if: :saved_change_to_geodata?) { VenueTags.changed(self) }
  Place.singleton_class.prepend(VenueTags::NotConfirmed)
  Places::DeleteIfOrphan.prepend(VenueTags::StillCleanedUp)
end
