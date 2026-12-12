require "test_helper"

# A role with both `workers:` (signals on) and a `scale/signal` is a worker ladder: the
# autoscaler raises workers per container before it adds containers.
class ConfigurationRoleWorkersLadderTest < ActiveSupport::TestCase
  setup do
    @workers = { "memory" => "900M", "max" => 6 }
    @scale = { "min" => 1, "max" => 3, "signal" => { "source" => "proxy" }, "up" => { "above" => 50 }, "down" => { "below" => 25 } }
    @env = nil
  end

  test "workers with signals and a scale signal make a ladder" do
    assert role.workers_ladder?
  end

  test "signals: false, no scale signal, or no workers is no ladder" do
    @workers["signals"] = false
    assert_not role.workers_ladder?

    @workers.delete("signals")
    @scale = { "min" => 1, "max" => 3, "schedule" => [ { "cron" => "0 9 * * *", "for" => "1h", "min" => 2 } ] }
    assert_not role.workers_ladder?

    @workers = nil
    assert_not role.workers_ladder?
  end

  test "workers/step defaults to 1 and must be a positive integer" do
    assert_equal 1, role.workers.step

    @workers["step"] = 2
    assert_equal 2, role.workers.step

    [ 0, -1, 1.5, "2" ].each do |step|
      @workers["step"] = step
      error = assert_raises(Dash::ConfigurationError) { role }
      assert_equal "servers/web/workers/step: must be a whole number of at least 1", error.message
    end
  end

  test "a ladder needs workers/max" do
    @workers.delete("max")

    error = assert_raises(Dash::ConfigurationError) { role }
    assert_equal "servers/web/workers/max: is required when scale/signal drives workers", error.message
  end

  test "a role without a ladder needs no max" do
    @workers.merge!("signals" => false).delete("max")

    assert_nil role.workers.max
  end

  test "a ladder role must not set its workers env by hand" do
    @env = { "clear" => { "WEB_CONCURRENCY" => "4" } }

    error = assert_raises(Dash::ConfigurationError) { role }
    assert_equal "servers/web/env: remove WEB_CONCURRENCY from env; workers: sizes it", error.message
  end

  test "nor through a secret, nor in the root env" do
    @env = { "secret" => [ "WEB_CONCURRENCY" ] }
    assert_raises(Dash::ConfigurationError) { role }

    @env = nil
    error = assert_raises(Dash::ConfigurationError) { role(root_env: { "clear" => { "WEB_CONCURRENCY" => "2" } }) }
    assert_equal "servers/web/env: remove WEB_CONCURRENCY from env; workers: sizes it", error.message
  end

  test "nor on a role whose hosts all come from the pool" do
    api = { "hosts" => [], "proxy" => true, "workers" => @workers, "scale" => @scale }

    error = assert_raises(Dash::ConfigurationError) { role(root_env: { "clear" => { "WEB_CONCURRENCY" => "2" } }, api:) }
    assert_equal "servers/api/env: remove WEB_CONCURRENCY from env; workers: sizes it", error.message

    error = assert_raises(Dash::ConfigurationError) { role(api: api.merge("env" => { "clear" => { "WEB_CONCURRENCY" => "2" } })) }
    assert_equal "servers/api/env: remove WEB_CONCURRENCY from env; workers: sizes it", error.message

    assert role(api:)
  end

  private
    def role(root_env: nil, api: nil)
      web = { "hosts" => [ "1.1.1.1" ], "scale" => @scale }
      web["workers"] = @workers if @workers
      web["env"] = @env if @env

      deploy = { service: "app", image: "dhh/app", registry: { "username" => "dhh", "password" => "secret" }, builder: { "arch" => "amd64" },
        servers: { "web" => web }, proxy: { "host" => "app.example.com" },
        autoscale: { "provider" => { "upcloud" => { "username" => "u", "password" => "p" } } } }
      deploy[:env] = root_env if root_env
      deploy.merge!(allow_empty_roles: true, servers: { "web" => { "hosts" => [ "1.1.1.1" ] }, "api" => api }) if api

      Dash::Configuration.new(deploy).role(:web)
    end
end
