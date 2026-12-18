# Downloads the GYR efiler release zips into gyr_efiler/ and prints their SHA-256s. The app
# also downloads (and verifies) them on demand, see MefService.ensure_gyr_efiler_file, so
# this is for local development and for pinning a new release: add the printed checksums to
# MefService::RELEASE_SHA256.
#
# Needs GYR_EFILER_RELEASES_BUCKET (the releases bucket in your environment's AWS account)
# and AWS credentials for it, for example AWS_PROFILE=efiler-api-nonprod.
require_relative "../config/environment"

MefService.download_gyr_efiler.each do |filename, sha256|
  puts "#{sha256}  #{filename}"
end
