require "test_helper"

class ConfigurationProxyDenyNetworksLockTest < ActiveSupport::TestCase
  Lock = Dash::Configuration::Proxy::DenyNetworks::Lock

  test "a missing lock file is an empty lock" do
    with_test_secrets do
      lock = Lock.load

      assert_not lock.include?(64496)
      assert_empty lock.asns
    end
  end

  test "reads holder and prefixes by ASN" do
    with_test_secrets("deny_networks.lock.yml": <<~YAML) do
      asns:
        64496:
          holder: EXAMPLE-NET
          prefixes:
          - 192.0.2.0/24
    YAML
      lock = Lock.load

      assert lock.include?(64496)
      assert_equal "EXAMPLE-NET", lock.holder(64496)
      assert_equal [ "192.0.2.0/24" ], lock.prefixes(64496)
      assert_nil lock.prefixes(64511)
    end
  end

  test "writes a header, sorted keys and no timestamp" do
    with_test_secrets do
      Lock.new(
        64511 => { "holder" => "OTHER-NET", "prefixes" => [ "2001:db8::/32" ] },
        64496 => { "holder" => "EXAMPLE-NET", "prefixes" => [ "198.51.100.0/24", "192.0.2.0/24" ] }
      ).write

      assert_equal <<~YAML, File.read(".dash/deny_networks.lock.yml")
        # Written by `dash proxy networks refresh` - commit it, and run the command again to update it.
        # The announced prefixes of every ASN that proxy/deny_networks names, collapsed. Do not edit by hand.
        asns:
          64496:
            holder: EXAMPLE-NET
            prefixes:
            - 192.0.2.0/24
            - 198.51.100.0/24
          64511:
            holder: OTHER-NET
            prefixes:
            - 2001:db8::/32
      YAML
    end
  end

  test "the same answer writes a byte-identical file" do
    with_test_secrets do
      entries = { 64496 => { "holder" => "EXAMPLE-NET", "prefixes" => [ "192.0.2.0/24" ] } }

      Lock.new(entries).write
      first = File.read(".dash/deny_networks.lock.yml")
      Lock.load.merge(entries).write

      assert_equal first, File.read(".dash/deny_networks.lock.yml")
    end
  end

  # Refresh takes no deploy lock, so a reader must see the old file or the new
  # one, never a truncated one.
  test "write replaces the file by rename, leaving no temporary file behind" do
    with_test_secrets do
      entries = { 64496 => { "holder" => "EXAMPLE-NET", "prefixes" => [ "192.0.2.0/24" ] } }
      File.expects(:rename).with { |from, to| from.start_with?(".dash/") && to == ".dash/deny_networks.lock.yml" }.once.returns(0)

      Lock.new(entries).write
    end
  end

  test "write leaves nothing but the lock in .dash" do
    with_test_secrets do
      Lock.new(64496 => { "holder" => "X", "prefixes" => [ "192.0.2.0/24" ] }).write

      assert_equal [ ".dash/deny_networks.lock.yml" ], Dir.glob(".dash/*deny_networks*", File::FNM_DOTMATCH)
    end
  end

  # Another destination's ASNs stay: one lock file serves every destination.
  test "merge replaces the refreshed ASNs and keeps the others" do
    lock = Lock.new(
      64496 => { "holder" => "OLD", "prefixes" => [ "192.0.2.0/24" ] },
      64511 => { "holder" => "KEPT", "prefixes" => [ "2001:db8::/32" ] }
    ).merge(64496 => { "holder" => "NEW", "prefixes" => [ "198.51.100.0/24" ] })

    assert_equal "NEW", lock.holder(64496)
    assert_equal [ "198.51.100.0/24" ], lock.prefixes(64496)
    assert_equal "KEPT", lock.holder(64511)
  end

  test "a lock that is not the expected shape names the file" do
    with_test_secrets("deny_networks.lock.yml": "asns: [ 1, 2 ]\n") do
      error = assert_raises(Dash::ConfigurationError) { Lock.load }

      assert_match ".dash/deny_networks.lock.yml", error.message
      assert_match "dash proxy networks refresh", error.message
    end
  end

  test "a lock that is not YAML names the file" do
    with_test_secrets("deny_networks.lock.yml": "asns: [\n") do
      error = assert_raises(Dash::ConfigurationError) { Lock.load }

      assert_match ".dash/deny_networks.lock.yml cannot be read", error.message
    end
  end

  # Refresh never writes these, so the lock was edited by hand: an empty list
  # would reach dash-proxy as "networks cannot be empty" mid-boot, and a mapped
  # or zoned prefix would slip past the crawler guard.
  test "an entry whose prefixes are empty, not networks, IPv4-mapped or zoned names the ASN" do
    [ "[]", "[ not-a-prefix ]", "[ \"::ffff:66.249.66.0/120\" ]", "[ \"fe80::1%eth0\" ]" ].each do |prefixes|
      with_test_secrets("deny_networks.lock.yml": "asns:\n  64496:\n    holder: X\n    prefixes: #{prefixes}\n") do
        error = assert_raises(Dash::ConfigurationError, prefixes) { Lock.load }

        assert_match "AS64496", error.message
        assert_match "dash proxy networks refresh", error.message
      end
    end
  end

  test "a quoted ASN key says the key must be a number" do
    with_test_secrets("deny_networks.lock.yml": "asns:\n  '64496':\n    holder: X\n    prefixes: [ 192.0.2.0/24 ]\n") do
      error = assert_raises(Dash::ConfigurationError) { Lock.load }

      assert_match "'64496' is not an AS number", error.message
    end
  end

  test "an entry without a prefix list names the ASN" do
    with_test_secrets("deny_networks.lock.yml": "asns:\n  64496:\n    holder: X\n") do
      error = assert_raises(Dash::ConfigurationError) { Lock.load }

      assert_match "AS64496", error.message
    end
  end
end
