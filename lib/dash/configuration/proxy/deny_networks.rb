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

  attr_reader :config, :lock, :context

  def initialize(config, lock:, context: "proxy/deny_networks")
    @config = config || {}
    @lock = lock
    @context = context
  end

  # Every ASN the rules name, ascending.
  def asns
    rule_configs.flat_map { |rule| Array(rule["asns"]) }.uniq.sort
  end

  # [{ "hosts" => [...], "networks" => [...] }], `hosts` left out of a rule that
  # names none, so it covers every host the service serves. Raises when an ASN
  # is not in the lock or a rule would refuse a crawler or a never_block address.
  def rules
    @rules ||= rule_configs.each_with_index.map { |rule, index| resolve(rule, index) }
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
      networks = Cidrs.collapse(Array(rule["asns"]).flat_map { |asn| locked_prefixes(asn) } + Array(rule["ips"]))

      networks.each do |network|
        if IPAddr.new(network).prefix.zero?
          raise Dash::ConfigurationError, "#{context}/rules/#{index}: its networks collapse to #{network}, which refuses every address"
        end

        guard! network, index, crawler_guard: rule["crawler_guard"] != false
      end

      { "hosts" => rule["hosts"], "networks" => networks }.compact
    end

    def locked_prefixes(asn)
      lock.prefixes(asn) or
        raise Dash::ConfigurationError, "#{context}: AS#{asn} is not in #{Lock.path} - run `dash proxy networks refresh` to fetch its prefixes"
    end

    def guard!(network, index, crawler_guard:)
      range = IPAddr.new(network)

      Array(config["never_block"]).each do |entry|
        if overlap?(range, IPAddr.new(entry.to_s))
          raise Dash::ConfigurationError, "#{context}/rules/#{index}: #{network} covers #{entry}, which never_block protects"
        end
      end

      return unless crawler_guard

      CRAWLERS.each do |address, crawler|
        if range.include?(IPAddr.new(address))
          raise Dash::ConfigurationError, "#{context}/rules/#{index}: #{network} contains #{address}, a #{crawler} address - " \
            "remove it, or set crawler_guard: false on this rule to refuse it anyway"
        end
      end
    end

    def overlap?(one, other)
      one.family == other.family && (one.include?(other) || other.include?(one))
    end
end
