# proxy/deny_networks resolved into the document dash-proxy reads with
# --deny-rules-file: each rule's ASNs become their locked prefixes, joined with
# its literal ips and collapsed, and nothing is resolved without the guard.
#
# Built from a plain hash and a Lock rather than from a Configuration, because
# `dash proxy networks refresh` has to run exactly this on prefixes it has just
# fetched, before it writes them - when the configuration itself cannot load.
class Dash::Configuration::Proxy::DenyNetworks
  # Addresses a deny rule must not cover unless the rule says so, each checked on
  # 2026-12-15: Googlebot's from Google's googlebot.json, Bingbot's from Bing's
  # bingbot.json, Meta's announced by AS32934, which is how Meta documents its
  # crawler addresses. No Applebot address: Apple's list could not be fetched to
  # confirm one.
  CRAWLERS = [
    [ "66.249.66.1", "Googlebot" ],
    [ "2001:4860:4801:10::1", "Googlebot" ],
    [ "157.55.39.1", "Bingbot" ],
    [ "40.77.167.1", "Bingbot" ],
    [ "173.252.127.1", "Meta's crawler" ],
    [ "57.141.0.1", "Meta's crawler" ]
  ].freeze

  CRAWLER_RANGES = CRAWLERS.map { |address, crawler| [ address, crawler, IPAddr.new(address) ] }.freeze

  # dash-proxy's MaxDenyRulesNetworks, MaxDenyRulesHosts and
  # MaxDenyRulesDocumentSize, summed across the rules of one document. Checked
  # here so a list that outgrew them fails `dash config`, not a deploy mid-boot.
  MAX_NETWORKS = 100_000
  MAX_HOSTS = 100_000
  MAX_DOCUMENT_BYTES = 10 << 20

  attr_reader :config, :context

  # `lock` is a Lock, or a callable that loads one: only a rule that names an
  # ASN reads the lock, so a broken lock cannot stop an ips-only config.
  def initialize(config, lock:, context: "proxy/deny_networks")
    @config = config || {}
    @lock = lock
    @context = context
  end

  def lock
    @lock = @lock.call if @lock.respond_to?(:call)
    @lock
  end

  # Every ASN the rules name, ascending.
  def asns
    rule_configs.flat_map { |rule| Array(rule["asns"]) }.uniq.sort
  end

  # [{ "hosts" => [...], "networks" => [...] }], `hosts` left out of a rule that
  # names none, so it covers every host the service serves. Raises when an ASN
  # is not in the lock or a rule would refuse a crawler or a never_block address.
  def rules
    @rules ||= rule_configs.each_with_index.map { |rule, index| resolve(rule, index) }.tap { |rules| check_limits!(rules) }
  end

  def any?
    rules.any?
  end

  def to_json(*)
    JSON.generate("rules" => rules)
  end

  # Names the uploaded file, so a deploy that skipped the upload names a file
  # that is not there and fails, rather than re-applying an earlier deploy's rules.
  def digest
    Digest::SHA256.hexdigest(to_json)[0, 12]
  end

  private
    def rule_configs
      Array(config["rules"])
    end

    def resolve(rule, index)
      networks = collapse(Array(rule["asns"]).flat_map { |asn| locked_prefixes(asn) } + Array(rule["ips"]), index)

      networks.each do |network|
        range = IPAddr.new(network)

        if range.prefix.zero?
          raise Dash::ConfigurationError, "#{context}/rules/#{index}: its networks collapse to #{network}, which refuses every address"
        end

        guard! range, network, index, crawler_guard: rule["crawler_guard"] != false
      end

      { "hosts" => rule["hosts"], "networks" => networks }.compact
    end

    # IPAddr's message does not always name the entry, so find it.
    def collapse(entries, index)
      Cidrs.collapse(entries)
    rescue IPAddr::Error
      invalid = entries.find { |entry| !network?(entry) }
      raise Dash::ConfigurationError, "#{context}/rules/#{index}: '#{invalid}' is not an address or a network"
    end

    def network?(entry)
      IPAddr.new(entry.to_s)
      true
    rescue IPAddr::Error
      false
    end

    def check_limits!(rules)
      networks = rules.sum { |rule| rule["networks"].size }
      hosts = rules.sum { |rule| Array(rule["hosts"]).size }

      limit! "#{networks} networks", MAX_NETWORKS if networks > MAX_NETWORKS
      limit! "#{hosts} hosts", MAX_HOSTS if hosts > MAX_HOSTS

      if (bytes = JSON.generate("rules" => rules).bytesize) > MAX_DOCUMENT_BYTES
        raise Dash::ConfigurationError, "#{context}: the rules document is #{bytes} bytes - dash-proxy accepts at most #{MAX_DOCUMENT_BYTES}"
      end
    end

    def limit!(count, maximum)
      raise Dash::ConfigurationError, "#{context}: #{count} across the rules - dash-proxy accepts at most #{maximum} in one document. " \
        "Merge rules that share their ASNs and leave out hosts where a rule can cover every host"
    end

    def locked_prefixes(asn)
      lock.prefixes(asn) or
        raise Dash::ConfigurationError, "#{context}: AS#{asn} is not in #{Lock.path} - run `dash proxy networks refresh` to fetch its prefixes"
    end

    def guard!(range, network, index, crawler_guard:)
      never_block.each do |entry, protected_range|
        if overlap?(range, protected_range)
          raise Dash::ConfigurationError, "#{context}/rules/#{index}: #{network} covers #{entry}, which never_block protects"
        end
      end

      return unless crawler_guard

      CRAWLER_RANGES.each do |address, crawler, crawler_range|
        if range.include?(crawler_range)
          raise Dash::ConfigurationError, "#{context}/rules/#{index}: #{network} contains #{address}, a #{crawler} address - " \
            "remove it, or set crawler_guard: false on this rule to refuse it anyway"
        end
      end
    end

    # Parsed once: the guard runs for every network of every rule.
    def never_block
      @never_block ||= Array(config["never_block"]).map do |entry|
        raise Dash::ConfigurationError, "#{context}/never_block: '#{entry}' is not an address or a network" unless network?(entry)

        [ entry, IPAddr.new(entry.to_s) ]
      end
    end

    def overlap?(one, other)
      one.family == other.family && (one.include?(other) || other.include?(one))
    end
end
