# syntax=docker/dockerfile:1

# A standalone Rigor image — Ruby 4.0 plus the published rigortype
# gem, per ADR-27. Point it at a project mounted on /src:
#
#   docker run --rm -v "$PWD:/src" ghcr.io/rigortype/rigor check
#
FROM ruby:4.0-slim

# rigortype's runtime gems are prism and rbs (both ship C
# extensions) plus language_server-protocol. build-essential is
# installed only for the gem build and purged in the same layer so
# it does not bloat the final image.
#
# Ruby 4.0 bundles rbs 3.10, which rigortype's gemspec admits, so
# installing rigortype alone keeps it. Rigor's built-in reader for
# inline `# @rbs` comments needs rbs 4.1, so a newer rbs is installed
# explicitly. The last command fails the build when the rbs that
# rigortype activates is older than that; it runs after the purge, so
# it also loads the C extension without the compiler packages.
# Build this file for 0.5.1 or later: rigortype 0.4.0 to 0.5.0 clash
# with the rbs installed here.
ARG RIGOR_VERSION
RUN set -eux; \
    apt-get update; \
    apt-get install -y --no-install-recommends build-essential; \
    gem install rigortype ${RIGOR_VERSION:+--version "$RIGOR_VERSION"} \
      || (sleep 60 && gem install rigortype ${RIGOR_VERSION:+--version "$RIGOR_VERSION"}); \
    gem install rbs --version '>= 4.1,< 5.0'; \
    apt-get purge -y --auto-remove build-essential; \
    rm -rf /var/lib/apt/lists/* /usr/local/lib/ruby/gems/*/cache; \
    ruby -e 'gem "rigortype"; require "rbs"' \
      -e 'abort "rbs #{RBS::VERSION} is active, need >= 4.1" if Gem::Version.new(RBS::VERSION) < Gem::Version.new("4.1")'

WORKDIR /src
ENTRYPOINT ["rigor"]
CMD ["check"]
