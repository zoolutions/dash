# The directory a registration's deny rules document is uploaded into, and the
# cleanup of the documents earlier deploys left there. `proxy` is the
# configuration the deploy is built from: a role's proxy, or the load balancer.
class Dash::Commands::DenyRules < Dash::Commands::Base
  attr_reader :proxy

  def initialize(config, proxy:)
    super(config)
    @proxy = proxy
  end

  def ensure_directory
    make_directory proxy.deny_rules_host_directory
  end

  # Each registration has its own directory, so no other role's file can match.
  def remove_stale
    [ :find, proxy.deny_rules_host_directory, "-maxdepth", "1", "-type", "f", "-name", "'*.json'",
      "!", "-name", proxy.deny_rules_filename, "-delete" ]
  end
end
