require "test_helper"

class ConfigurationProxyDenyNetworksTest < ActiveSupport::TestCase
  DenyNetworks = Dash::Configuration::Proxy::DenyNetworks
  Lock = DenyNetworks::Lock

  setup do
    @lock = Lock.new(
      64496 => { "holder" => "EXAMPLE-NET", "prefixes" => [ "192.0.2.0/24", "2001:db8::/32" ] },
      64511 => { "holder" => "OTHER-NET", "prefixes" => [ "198.51.100.0/25" ] },
      32934 => { "holder" => "FACEBOOK", "prefixes" => [ "173.252.64.0/18" ] }
    )
  end

  test "a rule's ASNs and ips become one collapsed network list" do
    rules = resolve("rules" => [ { "hosts" => [ "shop.example.com" ], "asns" => [ 64496, 64511 ], "ips" => [ "198.51.100.128/25", "203.0.113.0/24" ] } ])

    assert_equal [ { "hosts" => [ "shop.example.com" ], "networks" => [ "192.0.2.0/24", "198.51.100.0/24", "203.0.113.0/24", "2001:db8::/32" ] } ], rules
  end

  test "a rule without hosts covers every host, so the document leaves the key out" do
    assert_equal [ { "networks" => [ "203.0.113.0/24" ] } ], resolve("rules" => [ { "ips" => [ "203.0.113.0/24" ] } ])
  end

  test "to_json is the document dash-proxy reads" do
    deny_networks = DenyNetworks.new({ "rules" => [ { "hosts" => [ "shop.example.com" ], "ips" => [ "203.0.113.0/24" ] } ] }, lock: @lock)

    assert_equal({ "rules" => [ { "hosts" => [ "shop.example.com" ], "networks" => [ "203.0.113.0/24" ] } ] }, JSON.parse(deny_networks.to_json))
  end

  test "the digest is the first 12 hex characters of the document's SHA-256" do
    deny_networks = DenyNetworks.new({ "rules" => [ { "ips" => [ "203.0.113.0/24" ] } ] }, lock: @lock)

    assert_equal Digest::SHA256.hexdigest(deny_networks.to_json)[0, 12], deny_networks.digest
    assert_match(/\A\h{12}\z/, deny_networks.digest)
  end

  test "asns lists every ASN named, once and ascending" do
    deny_networks = DenyNetworks.new({ "rules" => [ { "asns" => [ 64511, 64496 ] }, { "asns" => [ 64496 ] } ] }, lock: @lock)

    assert_equal [ 64496, 64511 ], deny_networks.asns
  end

  test "any? is false without rules" do
    assert_not DenyNetworks.new({ "never_block" => [ "198.51.100.10" ] }, lock: @lock).any?
    assert DenyNetworks.new({ "rules" => [ { "ips" => [ "203.0.113.0/24" ] } ] }, lock: @lock).any?
  end

  test "an ASN missing from the lock names it and the command" do
    error = assert_raises(Dash::ConfigurationError) { resolve("rules" => [ { "asns" => [ 64500 ] } ]) }

    assert_match "AS64500", error.message
    assert_match "dash proxy networks refresh", error.message
  end

  test "a rule covering a Googlebot address fails, naming the rule, the network and the crawler" do
    error = assert_raises(Dash::ConfigurationError) do
      resolve("rules" => [ { "ips" => [ "203.0.113.0/24" ] }, { "ips" => [ "66.249.66.0/24" ] } ])
    end

    assert_match "proxy/deny_networks/rules/1", error.message
    assert_match "66.249.66.0/24", error.message
    assert_match "66.249.66.1", error.message
    assert_match "Googlebot", error.message
    assert_match "crawler_guard: false", error.message
  end

  test "every built-in crawler address trips the guard" do
    DenyNetworks::CRAWLERS.each do |address, crawler|
      error = assert_raises(Dash::ConfigurationError, "expected #{address} to be guarded") do
        resolve("rules" => [ { "ips" => [ address ] } ])
      end

      assert_match crawler, error.message
    end
  end

  test "an ASN whose locked prefixes cover a crawler trips the guard" do
    error = assert_raises(Dash::ConfigurationError) { resolve("rules" => [ { "asns" => [ 32934 ] } ]) }

    assert_match "Meta's crawler", error.message
  end

  test "crawler_guard: false lets that rule cover a crawler" do
    assert_equal [ { "networks" => [ "66.249.66.0/24" ] } ], resolve("rules" => [ { "ips" => [ "66.249.66.0/24" ], "crawler_guard" => false } ])
  end

  test "crawler_guard: false on one rule leaves the guard on the others" do
    assert_raises(Dash::ConfigurationError) do
      resolve("rules" => [ { "ips" => [ "66.249.66.0/24" ], "crawler_guard" => false }, { "ips" => [ "157.55.39.0/24" ] } ])
    end
  end

  test "never_block always applies, crawler_guard: false or not" do
    error = assert_raises(Dash::ConfigurationError) do
      resolve("never_block" => [ "198.51.100.10" ], "rules" => [ { "asns" => [ 64511 ], "crawler_guard" => false } ])
    end

    assert_match "proxy/deny_networks/rules/0", error.message
    assert_match "198.51.100.10", error.message
    assert_match "never_block", error.message
  end

  # A never_block range is protected wherever any part of it would be refused.
  test "a never_block range trips the guard on any overlap" do
    assert_raises(Dash::ConfigurationError) do
      resolve("never_block" => [ "203.0.113.0/24" ], "rules" => [ { "ips" => [ "203.0.113.7" ] } ])
    end

    assert_raises(Dash::ConfigurationError) do
      resolve("never_block" => [ "203.0.113.7" ], "rules" => [ { "ips" => [ "203.0.0.0/16" ] } ])
    end
  end

  test "a never_block address outside every rule passes" do
    assert_equal [ { "networks" => [ "203.0.113.0/24" ] } ], resolve("never_block" => [ "198.51.100.10", "2001:db8::1" ], "rules" => [ { "ips" => [ "203.0.113.0/24" ] } ])
  end

  # dash-proxy rejects a prefix of length 0; two halves of the address space
  # would collapse into one.
  test "networks that collapse to a default route fail" do
    error = assert_raises(Dash::ConfigurationError) do
      resolve("rules" => [ { "ips" => [ "0.0.0.0/1", "128.0.0.0/1" ], "crawler_guard" => false } ])
    end

    assert_match "0.0.0.0/0", error.message
  end

  # dash-proxy's MaxDenyRulesNetworks, MaxDenyRulesHosts and
  # MaxDenyRulesDocumentSize: over any of them the deploy fails mid-boot.
  test "more networks than dash-proxy accepts fail the load" do
    stub_const(DenyNetworks, :MAX_NETWORKS, 3) do
      error = assert_raises(Dash::ConfigurationError) do
        resolve("rules" => [ { "ips" => [ "192.0.2.0/24", "198.51.100.0/24" ] }, { "ips" => [ "203.0.113.0/24", "192.0.2.0/24" ] } ])
      end

      assert_match "proxy/deny_networks: 4 networks across the rules", error.message
      assert_match "at most 3", error.message
    end
  end

  test "more hosts than dash-proxy accepts fail the load" do
    stub_const(DenyNetworks, :MAX_HOSTS, 1) do
      error = assert_raises(Dash::ConfigurationError) do
        resolve("rules" => [ { "hosts" => [ "a.example.com" ], "ips" => [ "192.0.2.0/24" ] }, { "hosts" => [ "b.example.com" ], "ips" => [ "192.0.2.0/24" ] } ])
      end

      assert_match "2 hosts across the rules", error.message
    end
  end

  test "a document larger than dash-proxy accepts fails the load" do
    stub_const(DenyNetworks, :MAX_DOCUMENT_BYTES, 20) do
      error = assert_raises(Dash::ConfigurationError) { resolve("rules" => [ { "ips" => [ "192.0.2.0/24" ] } ]) }

      assert_match "bytes", error.message
    end
  end

  test "an entry that is not an address names the rule" do
    error = assert_raises(Dash::ConfigurationError) { resolve("rules" => [ { "ips" => [ "203.0.113.0/24" ] }, { "ips" => [ "not-an-ip" ] } ]) }

    assert_match "proxy/deny_networks/rules/1", error.message
    assert_match "not-an-ip", error.message
  end

  test "a hand-edited lock prefix that is not a network names the rule" do
    lock = Lock.new(64496 => { "holder" => "X", "prefixes" => [ "garbage" ] })
    error = assert_raises(Dash::ConfigurationError) { DenyNetworks.new({ "rules" => [ { "asns" => [ 64496 ] } ] }, lock: lock).rules }

    assert_match "proxy/deny_networks/rules/0", error.message
  end

  test "a never_block entry that is not an address names never_block" do
    error = assert_raises(Dash::ConfigurationError) { resolve("never_block" => [ "not-an-ip" ], "rules" => [ { "ips" => [ "203.0.113.0/24" ] } ]) }

    assert_match "proxy/deny_networks/never_block", error.message
  end

  test "the context names the block" do
    error = assert_raises(Dash::ConfigurationError) do
      DenyNetworks.new({ "rules" => [ { "asns" => [ 64500 ] } ] }, lock: @lock, context: "servers/web/proxy/deny_networks").rules
    end

    assert_match "servers/web/proxy/deny_networks", error.message
  end

  private
    def stub_const(owner, name, value)
      original = owner.const_get(name)
      owner.send(:remove_const, name)
      owner.const_set(name, value)
      yield
    ensure
      owner.send(:remove_const, name)
      owner.const_set(name, original)
    end

    def resolve(config)
      DenyNetworks.new(config, lock: @lock).rules
    end
end
