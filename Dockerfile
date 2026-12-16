# syntax=docker/dockerfile:1
# check=error=true;skip=InvalidDefaultArgInFrom

# This Dockerfile is designed for production, not development. Build it by hand with:
# docker login dhi.io
# docker build --platform linux/amd64 --build-arg RUBY_VERSION="$(cat .ruby-version)" -t efiler_api .
# docker run -d -p 8080:8080 -e RAILS_MASTER_KEY=<value from config/master.key> --name efiler_api efiler_api

# Uses Docker Hardened Images (DHI): https://docs.docker.com/dhi/
# DHI images are not public. Run `docker login dhi.io` with Docker Hub
# credentials before building locally.
#
# Base images are pinned by tag rather than digest, so every build picks up the
# latest patched base for these versions.

# For a containerized dev environment, see Dev Containers: https://guides.rubyonrails.org/getting_started_with_devcontainer.html

# RUBY_VERSION must be passed as a build-arg from .ruby-version. There is no
# default, so an unresolved FROM fails the build rather than letting a stale
# hardcoded version drift out of sync. That defaultless ARG is what
# InvalidDefaultArgInFrom flags, hence the skip in the check directive above.
ARG RUBY_VERSION
# Major version of the Temurin JRE that runs the GYR efiler jar.
ARG JAVA_VERSION=21

# The hardened Temurin image is a JRE-only runtime. The final stage copies the JRE
# from it; nothing else from this image reaches the final image.
FROM dhi.io/eclipse-temurin:$JAVA_VERSION AS java

FROM dhi.io/ruby:$RUBY_VERSION-dev AS base

# Rails app lives here
WORKDIR /rails

# Docker's DHI catalog replaced the OS ID with "dhi" on 2026-11-29. Amazon
# Inspector does not recognize that ID and skips OS package scanning, so report the
# distro as Debian. /etc/os-release is normally a symlink to /usr/lib/os-release;
# --follow-symlinks edits the target instead of replacing the link, and the loop
# covers the case where they are separate files. Remove this once Inspector
# supports ID=dhi.
RUN for f in /etc/os-release /usr/lib/os-release; do \
      if [ -e "$f" ]; then sed -i --follow-symlinks 's/^ID=.*/ID=debian/' "$f"; fi; \
    done && \
    grep -qx 'ID=debian' /etc/os-release

# The base records its packages twice: in dpkg's database (/var/lib/dpkg/status) and
# as one file per package in /var/lib/dpkg/status.d. apt only maintains the first, so
# status.d goes stale once an apt step changes a base package, and Inspector reports
# the stale version. Every package in status.d is also in dpkg's database, so remove
# it before anything changes. The check fails the build if a future base lists a
# package only in status.d, since removing it would hide that package from scans.
RUN for f in /var/lib/dpkg/status.d/*; do \
      [ -f "$f" ] || continue; \
      p=$(sed -n 's/^Package: //p' "$f"); \
      dpkg-query -W "$p" >/dev/null 2>&1 || { echo "$p is recorded only in status.d" >&2; exit 1; }; \
    done && \
    rm -rf /var/lib/dpkg/status.d

# Install base packages. Runtime only:
# - ca-certificates: TLS to AWS and the IRS MeF endpoints.
# - libjemalloc2: preloaded by bin/docker-entrypoint.
# - unzip: MefService unpacks the efiler config zip with it at runtime.
# Not installed: curl (the load balancer health-checks /up), libvips (the app does
# not process images), postgresql-client (db:prepare goes through the pg gem, and
# the precompiled pg gem bundles its own libpq), and no apt-get upgrade (the DHI
# base is patched upstream, so rebuild to pick up patches).
RUN apt-get update -qq && \
    apt-get install --no-install-recommends -y ca-certificates libjemalloc2 unzip && \
    rm -rf /var/lib/apt/lists /var/cache/apt/archives

ARG DEPLOY_ENV="production"
# Set production environment
ENV RAILS_ENV=${DEPLOY_ENV} \
    BUNDLE_DEPLOYMENT="1" \
    BUNDLE_PATH="/usr/local/bundle" \
    BUNDLE_WITHOUT="development"

# Throw-away build stage to reduce size of final image
FROM base AS build

# Install packages needed to build gems
RUN apt-get update -qq && \
    apt-get install --no-install-recommends -y build-essential git libpq-dev libyaml-dev pkg-config && \
    rm -rf /var/lib/apt/lists /var/cache/apt/archives

# Install application gems. Some gems ship development lockfiles (for example
# bundler-audit's spec fixtures, and git gems' own Gemfile.lock). Bundler only reads
# the app's lockfile in /rails, but Inspector reports every package version those
# files name as if it were installed, so remove them.
COPY Gemfile Gemfile.lock ./
RUN bundle install && \
    rm -rf ~/.bundle/ "${BUNDLE_PATH}"/ruby/*/cache "${BUNDLE_PATH}"/ruby/*/bundler/gems/*/.git && \
    find "${BUNDLE_PATH}" -type f \( -name Gemfile.lock -o -name yarn.lock -o -name package-lock.json \) -delete && \
    bundle exec bootsnap precompile --gemfile

# Copy application code
COPY . .

# Precompile bootsnap code for faster boot times
RUN bundle exec bootsnap precompile app/ lib/

# Final stage for app image
FROM base

# Leave the kernel headers out of the running image. The -dev base ships a compiler
# toolchain for the build stage, but nothing compiles at runtime. Inspector reports
# every Linux kernel CVE against linux-libc-dev, although a container runs the host's
# kernel. Purging it also removes libc6-dev, g++ and build-essential; the runtime
# libraries Ruby links against stay. The rest of the toolchain (gcc, binutils, make,
# patch, dpkg-dev) and git are not needed to run the app either, and scanners flag
# them (for example gcc-14), so purge them too. Gems are already built in the build
# stage, and the Gemfile has no git gems.
RUN apt-get purge -y linux-libc-dev gcc gcc-14 cpp cpp-14 binutils-latest make patch dpkg-dev git libgcc-14-dev \
      binutils-latest-common binutils-latest-x86-64-linux-gnu cpp-14-x86-64-linux-gnu cpp-x86-64-linux-gnu

# Copy built artifacts: gems, application
COPY --from=build "${BUNDLE_PATH}" "${BUNDLE_PATH}"
COPY --from=build /rails /rails

# Java runtime for the GYR efiler app (see MefService), which downloads the efiler
# release zips from S3 at runtime. Copied from the hardened
# Temurin JRE image instead of installing a JDK from an external apt repository.
ARG JAVA_VERSION
COPY --from=java /usr/lib/jvm/temurin-$JAVA_VERSION /usr/lib/jvm/temurin-$JAVA_VERSION
ENV VITA_MIN_JAVA_HOME="/usr/lib/jvm/temurin-${JAVA_VERSION}"

# Run and own only the runtime files as a non-root user for security. This is
# the hardened base's built-in nonroot user (UID 65532), so no user-management
# packages need to be installed. The base gives nonroot the gem directory, which
# is also Bundler's config directory (BUNDLE_APP_CONFIG); hand it back to root so
# the app can't change its own gems or Bundler settings. gyr_efiler/ is where
# MefService downloads the efiler release zips on first use, so nonroot owns it too.
RUN mkdir -p gyr_efiler && \
    chown -R nonroot:nonroot db log storage tmp gyr_efiler && \
    chown root:root "${BUNDLE_PATH}"
USER 65532:65532

# Entrypoint prepares the database.
ENTRYPOINT ["/rails/bin/docker-entrypoint"]

# Start server via Thruster by default, this can be overwritten at runtime
ENV THRUSTER_HTTP_PORT=8080
EXPOSE 8080
CMD ["./bin/thrust", "./bin/rails", "server"]
