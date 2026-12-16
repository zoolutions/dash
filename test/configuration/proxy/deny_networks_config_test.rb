require "test_helper"

# proxy/deny_networks: host-scoped deny rules from ASNs and CIDRs, resolved
# through .dash/deny_networks.lock.yml into dash-proxy's --deny-rules-file.
# Edge disposition, beside deny_ips.
class ConfigurationProxyDenyNetworksConfigTest < ActiveSupport::TestCase
  LOCK = <<~YAML
    asns:
      64496:
        holder: EXAMPLE-NET
        prefixes:
        - 192.0.2.0/24
  YAML

  setup do
    @deploy = {
      service: "app", image: "dhh/app", registry: { "username" => "dhh", "password" => "secret" },
      builder: { "arch" => "amd64" }, servers: [ "1.1.1.1" ]
    }
  end

  # --- Shape ---------------------------------------------------------------

  test "deny_networks must be a hash" do
    assert_config_error "proxy/deny_networks: should be a hash", "deny_networks" => [ "203.0.113.0/24" ]
  end

  test "an unknown deny_networks key is an error" do
    assert_config_error "proxy/deny_networks: unknown key: rule", "deny_networks" => { "rule" => [] }
  end

  # An ignored misspelling of hosts would widen the rule to every host.
  test "an unknown rule key is an error" do
    assert_config_error "proxy/deny_networks/rules/0: unknown key: hostz",
      "deny_networks" => { "rules" => [ { "hostz" => [ "shop.example.com" ], "ips" => [ "203.0.113.0/24" ] } ] }
  end

  test "rules must be an array of hashes" do
    assert_config_error "proxy/deny_networks/rules: should be an array", "deny_networks" => { "rules" => { "ips" => [] } }
    assert_config_error "proxy/deny_networks/rules/0: should be a hash", "deny_networks" => { "rules" => [ "203.0.113.0/24" ] }
  end

  test "asns are positive integers" do
    [ "64496", 0, -1, 4_294_967_296, "AS64496" ].each do |asn|
      assert_config_error "proxy/deny_networks/rules/0/asns", "deny_networks" => { "rules" => [ { "asns" => [ asn ] } ] }
    end
  end

  test "ips are addresses or CIDRs, never a default route" do
    [ "not-an-ip", "203.0.113.0/24%eth0", "::ffff:203.0.113.7", "0.0.0.0/0", "::/0" ].each do |entry|
      assert_config_error "proxy/deny_networks/rules/0/ips", "deny_networks" => { "rules" => [ { "ips" => [ entry ] } ] }
    end
  end

  test "never_block entries are addresses or CIDRs, never a default route" do
    [ "not-an-ip", "0.0.0.0/0" ].each do |entry|
      assert_config_error "proxy/deny_networks/never_block",
        "deny_networks" => { "never_block" => [ entry ], "rules" => [ { "ips" => [ "203.0.113.0/24" ] } ] }
    end
  end

  test "crawler_guard is a boolean" do
    assert_config_error "proxy/deny_networks/rules/0/crawler_guard: should be a boolean",
      "deny_networks" => { "rules" => [ { "ips" => [ "203.0.113.0/24" ], "crawler_guard" => "no" } ] }
  end

  test "a rule needs asns or ips" do
    assert_config_error "proxy/deny_networks/rules/0: needs asns or ips",
      "deny_networks" => { "rules" => [ { "hosts" => [ "shop.example.com" ] } ] }
  end

  # dash-proxy refuses `"hosts": []` rather than widening the rule to every host.
  test "hosts, when present, is not empty" do
    assert_config_error "proxy/deny_networks/rules/0/hosts: cannot be empty",
      "deny_networks" => { "rules" => [ { "hosts" => [], "ips" => [ "203.0.113.0/24" ] } ] }
  end

  test "a rule host is a plain lowercase name of two or more labels" do
    [ "*.example.com", "shop.example.com:443", "Shop.example.com", "localhost", "shop..example.com", "-shop.example.com", "shop_1.example.com",
      "shop.123", "shop.1-2", "#{"a" * 63}.#{"b" * 63}.#{"c" * 63}.#{"d" * 63}.com" ].each do |host|
      assert_config_error "proxy/deny_networks/rules/0/hosts",
        "deny_networks" => { "rules" => [ { "hosts" => [ host ], "ips" => [ "203.0.113.0/24" ] } ] }
    end
  end

  # A typo would protect nothing.
  test "a rule host the service does not serve is an error when its hosts are all literal" do
    assert_config_error "'shop.exmaple.com' is not in hosts",
      "hosts" => [ "shop.example.com" ], "deny_networks" => { "rules" => [ { "hosts" => [ "shop.exmaple.com" ], "ips" => [ "203.0.113.0/24" ] } ] }
  end

  test "a rule host is not checked against hosts the service learns at runtime" do
    assert_loads "hosts" => [ "shop.example.com" ], "ssl" => true, "ssl_domains" => { "source" => "https://app.example.com/domains" },
      "deny_networks" => { "rules" => [ { "hosts" => [ "tenant.example.org" ], "ips" => [ "203.0.113.0/24" ] } ] }
    assert_loads "hosts" => [ "*.example.com" ],
      "deny_networks" => { "rules" => [ { "hosts" => [ "tenant.example.org" ], "ips" => [ "203.0.113.0/24" ] } ] }
    assert_loads "deny_networks" => { "rules" => [ { "hosts" => [ "tenant.example.org" ], "ips" => [ "203.0.113.0/24" ] } ] }
  end

  # A role's block replaces the root's hosts but inherits the root's rules; the
  # app as a whole still serves the root's hosts (and the load balancer deploys them).
  test "a rule host served by another block of the app loads" do
    assert Dash::Configuration.new(@deploy.merge(
      proxy: { "hosts" => [ "shop.example.com" ], "deny_networks" => { "rules" => [ { "hosts" => [ "shop.example.com" ], "ips" => [ "203.0.113.0/24" ] } ] } },
      servers: {
        "web" => { "hosts" => [ "1.1.1.1" ] },
        "api" => { "hosts" => [ "1.1.1.2" ], "proxy" => { "hosts" => [ "api.example.com" ] } }
      }))
  end

  test "a rule host no block serves names the block" do
    error = assert_raises(Dash::ConfigurationError) do
      Dash::Configuration.new(@deploy.merge(
        proxy: { "hosts" => [ "shop.example.com" ] },
        servers: {
          "web" => { "hosts" => [ "1.1.1.1" ] },
          "api" => { "hosts" => [ "1.1.1.2" ], "proxy" => { "hosts" => [ "api.example.com" ],
            "deny_networks" => { "rules" => [ { "hosts" => [ "admin.example.com" ], "ips" => [ "203.0.113.0/24" ] } ] } } }
        }))
    end

    assert_match "servers/api/proxy/deny_networks/rules/0/hosts: 'admin.example.com' is not in hosts", error.message
  end

  test "deny_networks counts as a client-address rule for trusted_proxies" do
    assert_loads "client_ip" => { "trusted_proxies" => [ "10.0.0.0/8" ] },
      "deny_networks" => { "rules" => [ { "ips" => [ "203.0.113.0/24" ] } ] }
  end

  test "a root healthcheck path is rejected alongside deny_networks" do
    assert_config_error "path cannot be '/'",
      "healthcheck" => { "path" => "/" }, "deny_networks" => { "rules" => [ { "ips" => [ "203.0.113.0/24" ] } ] }
  end

  test "deny_networks behind a proxy without trusted_proxies warns" do
    out = stderred do
      configuration "forward_headers" => true, "deny_networks" => { "rules" => [ { "ips" => [ "203.0.113.0/24" ] } ] }
    end

    assert_match "deny_networks is set with forward_headers", out
  end

  test "an accessory's proxy cannot set deny_networks" do
    error = assert_raises(Dash::ConfigurationError) do
      Dash::Configuration.new @deploy.merge(accessories: {
        "mysql" => { "image" => "mysql:8", "host" => "1.1.1.1",
                     "proxy" => { "host" => "db.example.com", "deny_networks" => { "rules" => [ { "ips" => [ "203.0.113.0/24" ] } ] } } }
      })
    end

    assert_match "accessories/mysql/proxy/deny_networks", error.message
  end

  # --- Resolution at load ------------------------------------------------------

  test "an ASN missing from the lock fails the load and names the command" do
    with_test_secrets do
      error = assert_raises(Dash::ConfigurationError) do
        configuration "deny_networks" => { "rules" => [ { "asns" => [ 64496 ] } ] }
      end

      assert_match "AS64496", error.message
      assert_match "dash proxy networks refresh", error.message
    end
  end

  test "a role's rules are resolved at load" do
    with_test_secrets do
      error = assert_raises(Dash::ConfigurationError) do
        Dash::Configuration.new @deploy.merge(servers: {
          "web" => { "hosts" => [ "1.1.1.1" ] },
          "api" => { "hosts" => [ "1.1.1.2" ], "proxy" => { "deny_networks" => { "rules" => [ { "asns" => [ 64496 ] } ] } } }
        })
      end

      assert_match "servers/api/proxy/deny_networks", error.message
    end
  end

  test "a role's rules see the root never_block" do
    error = assert_raises(Dash::ConfigurationError) do
      Dash::Configuration.new @deploy.merge(
        proxy: { "deny_networks" => { "never_block" => [ "203.0.113.10" ] } },
        servers: {
          "web" => { "hosts" => [ "1.1.1.1" ] },
          "api" => { "hosts" => [ "1.1.1.2" ], "proxy" => { "deny_networks" => { "rules" => [ { "ips" => [ "203.0.113.0/24" ] } ] } } }
        })
    end

    assert_match "never_block", error.message
  end

  # Guard mutation from the plan's verification gates.
  test "66.249.66.0/24 in a rule fails the load with Googlebot named; crawler_guard: false loads" do
    error = assert_raises(Dash::ConfigurationError) do
      configuration "deny_networks" => { "rules" => [ { "ips" => [ "66.249.66.0/24" ] } ] }
    end
    assert_match "Googlebot", error.message

    assert_loads "deny_networks" => { "rules" => [ { "ips" => [ "66.249.66.0/24" ], "crawler_guard" => false } ] }
  end

  # Only ASNs need the lock, so a broken lock cannot stop an ips-only config,
  # whose refresh would find nothing to rewrite.
  test "rules without ASNs never read the lock" do
    with_test_secrets("deny_networks.lock.yml": "<<<<<<< HEAD\n") do
      assert configuration("deny_networks" => { "rules" => [ { "ips" => [ "203.0.113.0/24" ] } ] })
    end
  end

  # --- The flag ----------------------------------------------------------------

  test "no rules, no flag" do
    assert_not deploy_options({}).key?(:"deny-rules-file")
    assert_not deploy_options("deny_networks" => { "never_block" => [ "198.51.100.10" ] }).key?(:"deny-rules-file")
  end

  test "rules become --deny-rules-file naming the role's digest-named file in the proxy container" do
    with_test_secrets("deny_networks.lock.yml": LOCK) do
      config = configuration("deny_networks" => { "rules" => [ { "hosts" => [ "shop.example.com" ], "asns" => [ 64496 ] } ] })
      proxy = config.role(:web).proxy
      digest = Digest::SHA256.hexdigest(proxy.deny_networks.to_json)[0, 12]

      assert_equal "/home/dash-proxy/.apps-config/app/deny_rules/web/#{digest}.json", proxy.deploy_options[:"deny-rules-file"]
      assert_equal ".dash/proxy/apps-config/app/deny_rules/web/#{digest}.json", proxy.deny_rules_host_path
      assert_includes proxy.deploy_command_args(targets: [ "1.1.1.1" ]), "--deny-rules-file=\"/home/dash-proxy/.apps-config/app/deny_rules/web/#{digest}.json\""
      assert_equal({ "rules" => [ { "hosts" => [ "shop.example.com" ], "networks" => [ "192.0.2.0/24" ] } ] }, JSON.parse(proxy.deny_networks.to_json))
    end
  end

  test "the load balancer's file is named for the load balancer" do
    config = configuration("loadbalancer" => "lb.example.com", "deny_networks" => { "rules" => [ { "ips" => [ "203.0.113.0/24" ] } ] })
    loadbalancer = Dash::Configuration::Loadbalancer.new(config: config, proxy_config: config.proxy.proxy_config, secrets: config.secrets)

    assert_match %r{\A/home/dash-proxy/\.apps-config/app/deny_rules/loadbalancer/\h{12}\.json\z}, loadbalancer.deploy_options[:"deny-rules-file"]
    assert_not config.role(:web).proxy.deploy_options.key?(:"deny-rules-file")
  end

  test "a role's own rules are rejected behind a load balancer, which deploys the root block's" do
    error = assert_raises(Dash::ConfigurationError) do
      Dash::Configuration.new @deploy.merge(
        proxy: { "loadbalancer" => "lb.example.com" },
        servers: {
          "web" => { "hosts" => [ "1.1.1.1" ] },
          "api" => { "hosts" => [ "1.1.1.2" ], "proxy" => { "deny_networks" => { "rules" => [ { "ips" => [ "203.0.113.0/24" ] } ] } } }
        })
    end

    assert_match "servers/api/proxy/deny_networks has no effect with a load balancer", error.message
  end

  test "root rules load behind a load balancer" do
    assert configuration("loadbalancer" => "lb.example.com", "deny_networks" => { "rules" => [ { "ips" => [ "203.0.113.0/24" ] } ] })
  end

  test "a destination names its own directory" do
    config = Dash::Configuration.new(@deploy.merge(proxy: { "deny_networks" => { "rules" => [ { "ips" => [ "203.0.113.0/24" ] } ] } }), destination: "staging")

    assert_match %r{/app-staging/deny_rules/web/}, config.role(:web).proxy.deploy_options[:"deny-rules-file"]
  end

  test "a changed rule changes the file name" do
    first = deploy_options("deny_networks" => { "rules" => [ { "ips" => [ "203.0.113.0/24" ] } ] })[:"deny-rules-file"]
    second = deploy_options("deny_networks" => { "rules" => [ { "ips" => [ "203.0.114.0/24" ] } ] })[:"deny-rules-file"]

    assert_not_equal first, second
  end

  private
    def configuration(proxy_config)
      Dash::Configuration.new @deploy.merge(proxy: proxy_config)
    end

    def deploy_options(proxy_config)
      configuration(proxy_config).role(:web).proxy.deploy_options
    end

    def assert_loads(proxy_config)
      assert configuration(proxy_config)
    end

    def assert_config_error(message, proxy_config)
      error = assert_raises(Dash::ConfigurationError) { configuration(proxy_config) }
      assert_match message, error.message
    end
end
