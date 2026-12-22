# Mounted into Dawarich as config/initializers/zz_place_type.rb.
#
# Dawarich has two jobs that name a new place. ReverseGeocodingJob produces "Name (Bar)";
# Places::NameFetchingJob produces "Name, Street, City" and, as of 1.26.1, usually runs last
# (always, for imported history), so the venue type never shows. This runs the first job
# again after the second. Names you edit yourself are locked and stay as they are.
# location/test/smoke.sh checks the result, so an upgrade that breaks this fails in CI.
Rails.application.config.to_prepare do
  Places::NameFetchingJob.after_perform do |job|
    ReverseGeocodingJob.perform_later('place', job.arguments.first)
  end
end
