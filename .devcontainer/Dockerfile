# The test image Takt runs this gem's Linux jobs in, on any machine of the
# fleet (takt.yml, https://takt.now/images/). Tools only: the checkout is
# mounted at run time, and gems install into the /usr/local/bundle volume on
# the first job (takt.yml prepare), so a Gemfile.lock bump never rebuilds this
# image. Never the production image: that is the root Dockerfile, which this
# file must not borrow from or change.
#
# test/takt_devcontainer_test.rb pins it: the Ruby the production image runs,
# tzdata (ActiveSupport::TimeZone), a Docker CLI, UTF-8, and no architecture
# named, so the same file builds on linux/arm64 and linux/amd64.
ARG RUBY_VERSION=3.4

FROM docker.io/library/ruby:${RUBY_VERSION}-slim

# Build tools for native gems; git for bin/ scripts and git-sourced gems;
# openssh-client and docker-cli for the commands the gem shells out to.
RUN apt-get update -qq && \
    apt-get install --no-install-recommends -y \
      build-essential \
      ca-certificates \
      docker-cli \
      git \
      libyaml-dev \
      openssh-client \
      pkg-config \
      tzdata && \
    rm -rf /var/lib/apt/lists/*

ENV LANG=C.UTF-8
VOLUME ["/usr/local/bundle"]
