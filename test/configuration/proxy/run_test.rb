require "test_helper"

class ConfigurationProxyRunTest < ActiveSupport::TestCase
  setup do
    ENV["RAILS_MASTER_KEY"] = "456"
    ENV["VERSION"] = "missing"
  end

  test "run objects with identical config are equal" do
    deploy = base_deploy.deep_merge(proxy: { "run" => { "log_max_size" => "50m" } })
    config = Dash::Configuration.new(deploy)

    run_a = Dash::Configuration::Proxy::Run.new(config, run_config: { "log_max_size" => "50m" })
    run_b = Dash::Configuration::Proxy::Run.new(config, run_config: { "log_max_size" => "50m" })

    assert_equal run_a, run_b
    assert_equal run_a.hash, run_b.hash
    assert_equal 1, [ run_a, run_b ].uniq.size
  end

  test "run objects with different config are not equal" do
    deploy = base_deploy.deep_merge(proxy: { "run" => { "log_max_size" => "50m" } })
    config = Dash::Configuration.new(deploy)

    run_a = Dash::Configuration::Proxy::Run.new(config, run_config: { "log_max_size" => "50m" })
    run_b = Dash::Configuration::Proxy::Run.new(config, run_config: { "log_max_size" => "100m" })

    assert_not_equal run_a, run_b
    assert_equal 2, [ run_a, run_b ].uniq.size
  end

  test "no conflict when global proxy run config is inherited by role proxy" do
    deploy = base_deploy.deep_merge(
      servers: {
        "web" => { "hosts" => [ "1.1.1.1" ] },
        "worker" => {
          "hosts" => [ "1.1.1.1" ],
          "cmd" => "bin/jobs",
          "proxy" => {
            "hosts" => [ "worker.example.com" ],
            "app_port" => 8080
          }
        }
      },
      proxy: {
        "hosts" => [ "example.com" ],
        "run" => {
          "log_max_size" => "",
          "options" => { "log-driver" => "journald" }
        }
      }
    )

    # Should not raise Dash::ConfigurationError
    config = Dash::Configuration.new(deploy)
    assert config
  end

  test "config_digest is stable for identical configs" do
    config = Dash::Configuration.new(base_deploy)

    run_a = Dash::Configuration::Proxy::Run.new(config, run_config: { "log_max_size" => "50m" })
    run_b = Dash::Configuration::Proxy::Run.new(config, run_config: { "log_max_size" => "50m" })

    assert_equal run_a.config_digest, run_b.config_digest
  end

  test "config_digest changes when version, ports or options change" do
    config = Dash::Configuration.new(base_deploy)
    base = Dash::Configuration::Proxy::Run.new(config, run_config: {})

    assert_not_equal base.config_digest,
      Dash::Configuration::Proxy::Run.new(config, run_config: { "version" => "v9.9.9" }).config_digest
    assert_not_equal base.config_digest,
      Dash::Configuration::Proxy::Run.new(config, run_config: { "http_port" => 8080 }).config_digest
    assert_not_equal base.config_digest,
      Dash::Configuration::Proxy::Run.new(config, run_config: { "options" => { "cpus" => 2 } }).config_digest
  end

  test "digest is deterministic and input-sensitive" do
    assert_equal Dash::Configuration::Proxy::Run.digest("a", "b"), Dash::Configuration::Proxy::Run.digest("a", "b")
    assert_not_equal Dash::Configuration::Proxy::Run.digest("a"), Dash::Configuration::Proxy::Run.digest("b")
  end

  test "run command re-verifies restored targets" do
    config = Dash::Configuration.new(base_deploy)
    run = Dash::Configuration::Proxy::Run.new(config, run_config: {})

    assert_equal "dash-proxy run --recheck-targets-on-restore", run.run_command
  end

  test "port_holder defaults to false with kamal network and published ports" do
    config = Dash::Configuration.new(base_deploy)
    run = Dash::Configuration::Proxy::Run.new(config, run_config: {})

    assert_not run.port_holder?
    assert_equal [ "--network", "dash" ], run.network_args
    assert_match "--publish 80:80", run.docker_options_args.join(" ")
    assert_no_match(/--reuse-port/, run.run_command)
  end

  test "port_holder moves ports to the holder and joins its namespace" do
    config = Dash::Configuration.new(base_deploy)
    run = Dash::Configuration::Proxy::Run.new(config, run_config: { "port_holder" => true })

    assert run.port_holder?
    assert_equal "dash-proxy-net", run.holder_container_name
    assert_equal [ "--network", "container:dash-proxy-net" ], run.network_args
    assert_no_match(/--publish/, run.docker_options_args.join(" "))
    assert_match "--publish 80:80 --publish 443:443", run.holder_docker_args.join(" ")
    assert_match "--reuse-port", run.run_command
  end

  test "http3 also publishes UDP on the HTTPS port" do
    run = run_config("http3" => true)

    assert_equal "--publish 80:80 --publish 443:443 --publish 443:443/udp", run.publish_args
  end

  test "http3 publishes UDP once per bind IP" do
    run = run_config("http3" => true, "bind_ips" => [ "0.0.0.0", "127.0.0.1" ])

    assert_equal "--publish 0.0.0.0:80:80 --publish 0.0.0.0:443:443 --publish 0.0.0.0:443:443/udp " \
      "--publish 127.0.0.1:80:80 --publish 127.0.0.1:443:443 --publish 127.0.0.1:443:443/udp", run.publish_args
  end

  test "http3 publishes UDP from a custom https_port" do
    assert_match "--publish 8443:443/udp", run_config("http3" => true, "https_port" => 8443).publish_args
  end

  test "no UDP publish without http3" do
    assert_no_match(%r{/udp}, run_config({}).publish_args)
    assert_no_match(%r{/udp}, run_config("http3" => false).publish_args)
  end

  test "http3 under port_holder publishes UDP from the holder only" do
    run = run_config("http3" => true, "port_holder" => true)

    assert_match "--publish 443:443/udp", run.holder_docker_args.join(" ")
    assert_no_match(/--publish/, run.docker_options_args.join(" "))
  end

  # flags passes `true` as the bare `--http3`, and any other value as
  # `--http3 "<value>"`, which dash-proxy's run command reads as the bare flag
  # plus an ignored argument - so even "false" turns HTTP/3 on there.
  test "http3 passed through flags publishes UDP too" do
    [ true, "true", "false" ].each do |value|
      run = run_config("flags" => { "http3" => value })

      assert run.http3?, value.inspect
      assert_match "--publish 443:443/udp", run.publish_args
    end
  end

  test "port_bindings name what the publish args publish, the way docker inspect reports them" do
    assert_equal [ [ "443/tcp", "", "443" ], [ "80/tcp", "", "80" ] ], run_config({}).port_bindings
    assert_equal [ [ "443/tcp", "", "8443" ], [ "443/udp", "", "8443" ], [ "80/tcp", "", "80" ] ],
      run_config("http3" => true, "https_port" => 8443).port_bindings
    assert_equal [ [ "443/tcp", "::1", "443" ], [ "80/tcp", "::1", "80" ] ], run_config("bind_ips" => [ "::1" ]).port_bindings
    assert_equal [], run_config("publish" => false).port_bindings
  end

  # Docker canonicalises the host IP it reports ("0:0:0:0:0:0:0:1" -> "::1",
  # "FE80::1" -> "fe80::1"); compared verbatim, every reboot would rebuild.
  test "port_bindings canonicalise the bind IPs the way docker reports them" do
    assert_equal [ [ "443/tcp", "::1", "443" ], [ "443/tcp", "fe80::1", "443" ], [ "80/tcp", "::1", "80" ], [ "80/tcp", "fe80::1", "80" ] ],
      run_config("bind_ips" => [ "0:0:0:0:0:0:0:1", "[FE80::1]" ]).port_bindings
  end

  # The holder's ports were never part of the digest, so under port_holder a
  # port change (http3's UDP publish included) never even triggered a reboot.
  test "config_digest under port_holder changes with the ports the holder publishes" do
    holder = run_config("port_holder" => true)

    assert_not_equal holder.config_digest, run_config("port_holder" => true, "https_port" => 8443).config_digest
    assert_not_equal holder.config_digest, run_config("port_holder" => true, "bind_ips" => [ "127.0.0.1" ]).config_digest
    assert_not_equal holder.config_digest, run_config("port_holder" => true, "http_port" => 8080).config_digest
    assert_not_equal holder.config_digest, run_config("port_holder" => true, "http3" => true).config_digest
  end

  test "an advertised HTTP/3 port is flagged only when http3 is on and https_port is not 443" do
    assert run_config("http3" => true, "https_port" => 8443).http3_advertises_unpublished_port?
    assert_not run_config("http3" => true).http3_advertises_unpublished_port?
    assert_not run_config("https_port" => 8443).http3_advertises_unpublished_port?
  end

  test "config_digest changes when port_holder flips" do
    config = Dash::Configuration.new(base_deploy)

    assert_not_equal \
      Dash::Configuration::Proxy::Run.new(config, run_config: {}).config_digest,
      Dash::Configuration::Proxy::Run.new(config, run_config: { "port_holder" => true }).config_digest
  end

  private
    def run_config(run)
      Dash::Configuration::Proxy::Run.new(Dash::Configuration.new(base_deploy), run_config: run)
    end

    def base_deploy
      {
        service: "app", image: "dhh/app",
        registry: { "username" => "dhh", "password" => "secret" },
        builder: { "arch" => "amd64" },
        servers: [ "1.1.1.1" ]
      }
    end
end
