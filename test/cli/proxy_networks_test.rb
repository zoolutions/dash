require_relative "cli_test_case"

# `dash proxy networks refresh`: it has to work exactly when the configuration
# does not load, because an ASN missing from the lock is what stops it loading.
class CliProxyNetworksTest < CliTestCase
  FIXTURE = "test/fixtures/deploy_with_deny_networks.yml"
  LOCK = ".dash/deny_networks.lock.yml"

  ANSWERS = {
    64496 => { "holder" => "EXAMPLE-NET", "prefixes" => [ "198.18.0.0/15", "2001:db8::/32" ] },
    64511 => { "holder" => "OTHER-NET", "prefixes" => [ "100.64.0.0/10" ] }
  }.freeze

  setup do
    ANSWERS.each { |asn, entry| Dash::Ripestat.any_instance.stubs(:fetch).with(asn).returns(entry) }
  end

  test "first run: the config names the command, the command writes the lock, the config then loads" do
    with_test_secrets do
      error = assert_raises(Dash::ConfigurationError) { dash "config", "-c", FIXTURE }
      assert_match "dash proxy networks refresh", error.message

      Dash::Commander.any_instance.expects(:config).never
      output = dash("proxy", "networks", "refresh", "-c", FIXTURE)
      Dash::Commander.any_instance.unstub(:config)

      assert_match "AS64496 EXAMPLE-NET: 1 IPv4, 1 IPv6 prefixes", output
      assert_match "AS64511 OTHER-NET: 1 IPv4, 0 IPv6 prefixes", output
      assert_match "proxy/deny_networks/rules/0: 4 networks", output
      assert_match "proxy/deny_networks/rules/1: 1 networks", output
      assert_match "servers/api/proxy/deny_networks/rules/0: 1 networks", output
      assert File.exist?(LOCK)

      assert_nothing_raised { dash "config", "-c", FIXTURE }
    end
  end

  test "a second run with the same answers leaves the lock byte-identical" do
    with_test_secrets do
      dash "proxy", "networks", "refresh", "-c", FIXTURE
      first = File.read(LOCK)

      dash "proxy", "networks", "refresh", "-c", FIXTURE

      assert_equal first, File.read(LOCK)
    end
  end

  test "a failed lookup writes nothing" do
    Dash::Ripestat.any_instance.stubs(:fetch).with(64511).raises(Dash::Ripestat::Error, "AS64511: RIPEstat answered HTTP 503")

    with_test_secrets("deny_networks.lock.yml": "# what was there\nasns: {}\n") do
      error = assert_raises(Dash::Ripestat::Error) { dash "proxy", "networks", "refresh", "-c", FIXTURE }

      assert_match "AS64511", error.message
      assert_equal "# what was there\nasns: {}\n", File.read(LOCK)
    end
  end

  test "an answer the crawler guard refuses writes nothing" do
    Dash::Ripestat.any_instance.stubs(:fetch).with(64496).returns("holder" => "GOOGLE", "prefixes" => [ "66.249.64.0/19" ])

    with_test_secrets do
      error = assert_raises(Dash::ConfigurationError) { dash "proxy", "networks", "refresh", "-c", FIXTURE }

      assert_match "Googlebot", error.message
      assert_not File.exist?(LOCK)
    end
  end

  test "an answer covering a never_block address writes nothing" do
    Dash::Ripestat.any_instance.stubs(:fetch).with(64511).returns("holder" => "OTHER-NET", "prefixes" => [ "198.51.100.0/24" ])

    with_test_secrets do
      error = assert_raises(Dash::ConfigurationError) { dash "proxy", "networks", "refresh", "-c", FIXTURE }

      assert_match "never_block", error.message
      assert_not File.exist?(LOCK)
    end
  end

  # One lock serves every destination: a refresh keeps the ASNs it did not fetch.
  test "keeps another destination's ASNs" do
    with_test_secrets("deny_networks.lock.yml": "asns:\n  64500:\n    holder: KEPT\n    prefixes:\n    - 203.0.113.0/24\n") do
      dash "proxy", "networks", "refresh", "-c", FIXTURE

      lock = Dash::Configuration::Proxy::DenyNetworks::Lock.load
      assert_equal [ 64496, 64500, 64511 ], lock.asns.sort
      assert_equal "KEPT", lock.holder(64500)
    end
  end

  test "an unreadable lock is written again" do
    with_test_secrets("deny_networks.lock.yml": "asns: [ broken ]\n") do
      assert_match "Replacing .dash/deny_networks.lock.yml", dash("proxy", "networks", "refresh", "-c", FIXTURE)
      assert_equal [ 64496, 64511 ], Dash::Configuration::Proxy::DenyNetworks::Lock.load.asns.sort
    end
  end

  test "nothing to refresh without ASNs" do
    with_test_secrets do
      output = dash("proxy", "networks", "refresh", "-c", "test/fixtures/deploy_with_proxy.yml")

      assert_match "No ASNs in proxy/deny_networks - nothing to refresh", output
      assert_not File.exist?(LOCK)
    end
  end

  test "a rule whose asns are not numbers points at dash config" do
    with_test_secrets do
      File.write "test/fixtures/deploy_with_bad_asns.yml",
        File.read(FIXTURE).sub("asns: [ 64511 ]", "asns: [ \"AS64511\" ]")

      error = assert_raises(Dash::ConfigurationError) { dash "proxy", "networks", "refresh", "-c", "test/fixtures/deploy_with_bad_asns.yml" }
      assert_match "servers/api/proxy/deny_networks", error.message
      assert_match "dash config", error.message
    end
  end

  # Array() would let a bare number or a nil through, write the lock, and leave
  # `dash config` failing on the same key.
  test "asns that are not a list point at dash config" do
    [ "asns: 64511", "asns: ~" ].each do |asns|
      with_test_secrets do
        File.write "test/fixtures/deploy_with_bad_asns.yml", File.read(FIXTURE).sub("asns: [ 64511 ]", asns)

        error = assert_raises(Dash::ConfigurationError, asns) { dash "proxy", "networks", "refresh", "-c", "test/fixtures/deploy_with_bad_asns.yml" }
        assert_match "dash config", error.message
        assert_not File.exist?(LOCK)
      end
    end
  end

  test "an ips entry that is not an address names its path" do
    with_test_secrets do
      File.write "test/fixtures/deploy_with_bad_ips.yml", File.read(FIXTURE).sub("- 192.0.2.0/24", "- not-an-ip")

      error = assert_raises(Dash::ConfigurationError) { dash "proxy", "networks", "refresh", "-c", "test/fixtures/deploy_with_bad_ips.yml" }
      assert_match "proxy/deny_networks/rules/1", error.message
      assert_not File.exist?(LOCK)
    end
  end

  test "an unknown subcommand lists the available one" do
    assert_match "Unknown networks subcommand: list. Available: refresh", dash("proxy", "networks", "list", "-c", FIXTURE)
  end

  private
    # A fresh commander per invocation, the way each `dash` process gets one.
    def dash(*argv)
      Object.send(:remove_const, :DASH)
      Object.const_set(:DASH, Dash::Commander.new)

      stdouted { Dash::Cli::Main.start(argv) }
    end
end
