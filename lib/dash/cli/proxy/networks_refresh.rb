# `dash proxy networks refresh`: fetch the announced prefixes of every ASN that
# proxy/deny_networks names and write them to .dash/deny_networks.lock.yml.
#
# Runs exactly when the configuration cannot load - an ASN missing from the lock
# fails every command until this writes it - so it reads the raw, unvalidated
# deploy.yml and never touches DASH.config. No SSH and no deploy lock. Every
# failure (a lookup, an ASN with no prefix, the crawler guard) raises before the
# lock is written, so the file is either the whole new answer or what it was.
class Dash::Cli::Proxy::NetworksRefresh
  DenyNetworks = Dash::Configuration::Proxy::DenyNetworks

  def initialize(config_file:, destination: nil, fetcher: Dash::Ripestat.new, out: $stdout)
    @config_file = config_file
    @destination = destination
    @fetcher = fetcher
    @out = out
  end

  def run
    blocks.each { |context, block| check_shape!(context, block) }
    asns = blocks.flat_map { |_context, block| DenyNetworks.new(block, lock: nil).asns }.uniq.sort

    if asns.empty?
      @out.puts "No ASNs in proxy/deny_networks - nothing to refresh"
      return
    end

    fetched = asns.to_h { |asn| [ asn, @fetcher.fetch(asn) ] }
    fetched.each { |asn, entry| @out.puts summary(asn, entry) }

    lock = existing_lock.merge(fetched)

    blocks.each do |context, block|
      DenyNetworks.new(block, lock: lock, context: context).rules.each_with_index do |rule, index|
        @out.puts "#{context}/rules/#{index}: #{rule["networks"].size} networks"
      end
    end

    lock.write
    @out.puts "Wrote #{DenyNetworks::Lock.path}"
  end

  private
    # The configuration is not validated here (it may not load), so only what
    # this command reads is checked; `dash config` reports everything else.
    def check_shape!(context, block)
      rules = block["rules"]

      unless rules.nil? || (rules.is_a?(Array) && rules.all? { |rule| rule.is_a?(Hash) && asns?(rule) })
        raise Dash::ConfigurationError, "#{context}: rules must be a list of rules whose asns are numbers - run `dash config` for the details"
      end
    end

    # Absent, or a list of numbers: what the validator accepts.
    def asns?(rule)
      !rule.key?("asns") || (rule["asns"].is_a?(Array) && rule["asns"].all?(Integer))
    end

    # An unreadable lock is what this command is for: write it again from scratch.
    def existing_lock
      DenyNetworks::Lock.load
    rescue Dash::ConfigurationError => e
      @out.puts "Replacing #{DenyNetworks::Lock.path}: #{e.message}"
      DenyNetworks::Lock.new
    end

    # [context, deny_networks] for the root block and every role that sets its
    # own, each as the role sees it: the root's block deep-merged with the role's.
    def blocks
      @blocks ||= begin
        root = raw_config[:proxy].is_a?(Hash) ? raw_config[:proxy] : {}
        found = []
        found << [ "proxy/deny_networks", root["deny_networks"] ] if root["deny_networks"].is_a?(Hash)

        roles.each do |name, role|
          role_proxy = role.is_a?(Hash) && role["proxy"].is_a?(Hash) ? role["proxy"] : nil
          next unless role_proxy&.key?("deny_networks")

          merged = root.deep_merge(role_proxy)["deny_networks"]
          found << [ "servers/#{name}/proxy/deny_networks", merged ] if merged.is_a?(Hash)
        end

        found
      end
    end

    def roles
      servers = raw_config[:servers]
      servers.is_a?(Hash) ? servers : {}
    end

    def raw_config
      @raw_config ||= Dash::Configuration.load_raw_config(config_file: @config_file, destination: @destination)
    end

    def summary(asn, entry)
      ipv4, ipv6 = entry["prefixes"].partition { |prefix| IPAddr.new(prefix).ipv4? }.map(&:size)
      "AS#{asn} #{entry["holder"]}: #{ipv4} IPv4, #{ipv6} IPv6 prefixes"
    end
end
