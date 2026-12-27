#!/bin/bash

# Fail loudly at the line that broke: without this, a failed seed pull below
# exits 0 (the script ends with rm -f) and the miss surfaces much later, deep
# inside an unrelated deploy, as "manifest unknown" from registry:4443.
set -e

# Onto stdout, all of it, so the failure message that
# integration_test.rb#docker_compose raises shows this script's output in the
# order it was printed.
exec 2>&1

install_dash() {
  cd /kamal && gem build dash.gemspec -o /tmp/dash.gem && gem install /tmp/dash.gem
}

# The deployer has its own gems, so BUNDLE_GEMFILE does not choose the net-ssh these
# deploys run on. NET_SSH_MAJOR (ci.yml) does: `gem install` keeps an installed version
# the gemspec allows. The bundle volume outlives a run, so drop what the last one left.
if [ -n "$NET_SSH_MAJOR" ]; then
  gem uninstall net-ssh --all --force --executables
  gem install net-ssh --version "~> ${NET_SSH_MAJOR}.0"
fi

install_dash

if [ -n "$NET_SSH_MAJOR" ]; then
  ruby -e 'gem "dash"; require "net/ssh"; abort "expected net-ssh #{ENV["NET_SSH_MAJOR"]}, loaded #{Net::SSH::Version::STRING}" unless Net::SSH::Version::MAJOR == ENV["NET_SSH_MAJOR"].to_i'
fi

# Seed the private registry with the proxy image (pulled directly from ghcr.io,
# which bypasses the hub_cache mirror) so the proxy.run.registry option stays
# exercised by the suite — see app_with_roles, which pulls its proxy from
# registry:4443 rather than the default registry.
#
# The tag must match Dash::Configuration::Proxy::Run::MINIMUM_VERSION, so read it
# from the source instead of hardcoding it here. Hardcoded, the two drift apart on
# every version bump and the failure lands deep inside an unrelated deploy as
# "manifest unknown" — a long way from the line that caused it.
minimum_version=$(grep -oE 'MINIMUM_VERSION *= *"[^"]+"' /kamal/lib/dash/configuration/proxy/run.rb | head -1 | cut -d'"' -f2)

if [ -z "$minimum_version" ]; then
  echo "setup.sh: could not read MINIMUM_VERSION from lib/dash/configuration/proxy/run.rb" >&2
  exit 1
fi

proxy_image="ghcr.io/zoolutions/dash-proxy:${minimum_version}"

docker pull "$proxy_image"
docker tag "$proxy_image" "registry:4443/${proxy_image}"
docker push "registry:4443/${proxy_image}"

# .ssh is on a shared volume that persists between runs. Clean it up as the
# churn of temporary vm IPs can eventually create conflicts.
rm -f /root/.ssh/known_hosts
