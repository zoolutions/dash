require "test_helper"

# proxy/deny_source: deny rules the application publishes and dash-proxy polls
# (--deny-source / --deny-interval). Edge disposition, beside deny_ips and
# deny_networks - behind a loadbalancer the per-host proxies only ever see the
# LB as their peer.
class ConfigurationProxyDenySourceTest < ActiveSupport::TestCase
  setup do
    @deploy = {
      service: "app", image: "dhh/app", registry: { "username" => "dhh", "password" => "secret" },
      builder: { "arch" => "amd64" }, servers: [ "1.1.1.1" ]
    }
  end

  test "deny_source flags in deploy_options" do
    options = deploy_options "deny_source" => { "source" => "/internal/proxy/deny", "interval" => 300 }

    assert_equal "/internal/proxy/deny", options[:"deny-source"]
    assert_equal "300s", options[:"deny-interval"]
  end

  test "deny_source flags absent when not configured" do
    options = deploy_options({})

    assert_not options.key?(:"deny-source")
    assert_not options.key?(:"deny-interval")
  end

  test "deny_source with source only leaves the interval to the proxy default" do
    options = deploy_options "deny_source" => { "source" => "https://app.example.com/internal/proxy/deny" }

    assert_equal "https://app.example.com/internal/proxy/deny", options[:"deny-source"]
    assert_not options.key?(:"deny-interval")
  end

  test "deny_source reaches the proxy as flags" do
    args = configuration("deny_source" => { "source" => "/internal/proxy/deny", "interval" => 60 })
      .proxy.deploy_command_args(targets: [ "1.1.1.1" ])

    assert_includes args, "--deny-source=\"/internal/proxy/deny\""
    assert_includes args, "--deny-interval=\"60s\""
  end

  # The proxy refuses a client that matches either list, so both may be set.
  test "deny_source composes with deny_ips and deny_networks" do
    options = deploy_options \
      "deny_source" => { "source" => "/internal/proxy/deny" },
      "deny_ips" => [ "198.51.100.7" ],
      "deny_networks" => { "rules" => [ { "ips" => [ "203.0.113.0/24" ] } ] }

    assert_equal "/internal/proxy/deny", options[:"deny-source"]
    assert_equal [ "198.51.100.7" ], options[:"deny-ip"]
    assert options[:"deny-rules-file"].present?
  end

  test "deploy_options strips deny_source when load balancing" do
    options = deploy_options \
      "loadbalancer" => "lb.example.com",
      "deny_source" => { "source" => "/internal/proxy/deny", "interval" => 300 }

    assert_not options.key?(:"deny-source")
    assert_not options.key?(:"deny-interval")
  end

  test "the load balancer polls the deny source" do
    config = configuration "loadbalancer" => "lb.example.com",
      "deny_source" => { "source" => "/internal/proxy/deny", "interval" => 300 }
    options = Dash::Configuration::Loadbalancer.new(config: config, proxy_config: config.proxy.proxy_config, secrets: config.secrets).deploy_options

    assert_equal "/internal/proxy/deny", options[:"deny-source"]
    assert_equal "300s", options[:"deny-interval"]
  end

  # The load balancer deploys the root block's edge options, so a role's own
  # source would never be polled - the same guard deny_networks has.
  test "a role's own deny_source is rejected behind a load balancer" do
    error = assert_raises(Dash::ConfigurationError) do
      Dash::Configuration.new @deploy.merge(
        proxy: { "loadbalancer" => "lb.example.com" },
        servers: {
          "web" => { "hosts" => [ "1.1.1.1" ] },
          "api" => { "hosts" => [ "1.1.1.2" ], "proxy" => { "deny_source" => { "source" => "/internal/proxy/deny" } } }
        })
    end

    assert_match "servers/api/proxy/deny_source has no effect with a load balancer", error.message
  end

  test "a role's own deny_source is fine without a load balancer" do
    config = Dash::Configuration.new @deploy.merge(
      proxy: { "loadbalancer" => false },
      servers: {
        "web" => { "hosts" => [ "1.1.1.1" ] },
        "api" => { "hosts" => [ "1.1.1.2" ], "proxy" => { "deny_source" => { "source" => "/internal/proxy/deny" } } }
      })

    assert_equal "/internal/proxy/deny", config.role(:api).proxy.deploy_options[:"deny-source"]
  end

  test "deny_source without source" do
    assert_equal "proxy/deny_source: Missing source setting (required when deny_source is set)",
      assert_raises(Dash::ConfigurationError) { configuration "deny_source" => { "interval" => 300 } }.message
    assert_raises(Dash::ConfigurationError) { configuration "deny_source" => {} }
  end

  test "deny_source source must be a path or http url" do
    [ "example.com/deny", "ftp://example.com/deny", "deny", "http://:8080/deny", "https:///deny", "http://user@/deny", "https://[", "http://[::1/deny", "http://[not-ipv6]/deny", "http://app:port/deny" ].each do |source|
      error = assert_raises(Dash::ConfigurationError, "expected #{source.inspect} to be rejected") do
        configuration "deny_source" => { "source" => source }
      end

      assert_equal "proxy/deny_source: source must be a path starting with '/' or an http(s) URL", error.message
    end
  end

  # dash-proxy rejects an interval below MinDenyInterval (10s) after the SSH
  # round trip; catch it at config time instead.
  test "deny_source interval must be an integer of at least 10 seconds" do
    [ 0, -300, "300", 1.5, 9 ].each do |interval|
      error = assert_raises(Dash::ConfigurationError, "expected interval #{interval.inspect} to be rejected") do
        configuration "deny_source" => { "source" => "/internal/proxy/deny", "interval" => interval }
      end

      assert_match "interval", error.message
    end
  end

  # Go's url.Parse takes these; Ruby's URI.parse does not, so the check must not use it.
  test "deny_source accepts an IDN host and a non-ASCII path" do
    [ "https://münchen.example/deny", "https://app.example.com/spärr" ].each do |source|
      assert_equal source, deploy_options("deny_source" => { "source" => source })[:"deny-source"]
    end
  end

  test "deny_source accepts an IPv6 literal, a port and userinfo" do
    [ "http://[::1]:8080/deny", "http://[2001:db8::1]/deny", "http://app.internal:3000/deny", "https://user:pass@app.example.com/deny", "https://user:p@ss@app.example.com/deny" ].each do |source|
      assert_equal source, deploy_options("deny_source" => { "source" => source })[:"deny-source"]
    end
  end

  test "deny_source interval accepts the proxy minimum" do
    assert_equal "10s", deploy_options("deny_source" => { "source" => "/internal/proxy/deny", "interval" => 10 })[:"deny-interval"]
  end

  test "deny_source rejects unknown keys" do
    error = assert_raises(Dash::ConfigurationError) do
      configuration "deny_source" => { "source" => "/internal/proxy/deny", "intervall" => 300 }
    end

    assert_match "intervall", error.message
  end

  test "deny_source must be a hash" do
    assert_raises(Dash::ConfigurationError) { configuration "deny_source" => "/internal/proxy/deny" }
  end

  # Like deny_ips: the polled rules key on the client address.
  test "deny_source counts as a client-address rule for trusted_proxies" do
    assert configuration("client_ip" => { "trusted_proxies" => [ "10.0.0.0/8" ] },
      "deny_source" => { "source" => "/internal/proxy/deny" })
  end

  test "a root healthcheck path is rejected alongside deny_source" do
    error = assert_raises(Dash::ConfigurationError) do
      configuration "healthcheck" => { "path" => "/" }, "deny_source" => { "source" => "/internal/proxy/deny" }
    end

    assert_match "path cannot be '/'", error.message
  end

  test "deny_source behind a proxy without trusted_proxies warns" do
    out = stderred do
      configuration "forward_headers" => true, "deny_source" => { "source" => "/internal/proxy/deny" }
    end

    assert_match "deny_source is set with forward_headers", out
  end

  private
    def configuration(proxy_config)
      Dash::Configuration.new @deploy.merge(proxy: proxy_config)
    end

    def deploy_options(proxy_config)
      configuration(proxy_config).proxy.deploy_options
    end
end
