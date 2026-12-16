# Downloads the GYR efiler release zips into gyr_efiler/. The app also does this on demand
# (see MefService.ensure_gyr_efiler_file), so this script is only needed to pre-fetch them,
# for example for local development.
#
# Credentials come from GYR_EFILER_RELEASES_AWS_ACCESS_KEY_ID and
# GYR_EFILER_RELEASES_AWS_SECRET_ACCESS_KEY when set, otherwise the default AWS chain.
require_relative "../config/environment"

MefService.download_gyr_efiler
