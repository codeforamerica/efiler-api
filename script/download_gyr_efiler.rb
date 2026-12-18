# Downloads the GYR efiler release zips into gyr_efiler/. The app also downloads them on
# demand, see MefService.ensure_gyr_efiler_file, so this is only for fetching them up front
# in local development.
#
# Needs GYR_EFILER_RELEASES_BUCKET (the releases bucket in your environment's AWS account)
# and AWS credentials for it, for example AWS_PROFILE=efiler-api-nonprod.
require_relative "../config/environment"

MefService.download_gyr_efiler.each { |path| puts path }
