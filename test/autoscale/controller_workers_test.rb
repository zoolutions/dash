require_relative "../diagnostics/diagnostics_test_case"
require_relative "controller_fakes"

# web as a worker ladder: workers 1-6 per container, replicas 1-2 on 1 to 3 hosts, a proxy
# signal held between 25 and 50ms (up after 30s, down after 10m), container step 2,
# cooldown up 60 / down 600.
class AutoscaleControllerWorkersTest < DiagnosticsTestCase
  include AutoscaleControllerFakes

  NOW = Time.utc(2026, 10, 17, 12, 0)

  setup do
    configure :deploy_with_scale_workers
    @store = FakeStore.new
    Dash::Autoscale::StateStore.stubs(:new).returns(@store)
    @cli = FakeCli.new(Pathname.new(File.expand_path("../fixtures/deploy_with_scale_workers.yml", __dir__)))
    @reader = FakeReader.new
    Dash::Autoscale::Pool.any_instance.stubs(:members_for).returns([])
  end

  test "sustained load raises the workers of the hosts below their ceiling, and adds no container" do
    observe current: 2, workers: { "1.1.1.1" => host([ 2, 2 ], ceiling: 5) }
    @reader.value = 80

    controller = start
    tick(controller, NOW)
    decisions = tick(controller, NOW + 30)

    assert_equal [ [ "web", { "1.1.1.1" => 3 }, [] ] ], @cli.worker_steps
    assert_empty @cli.scale_sets
    assert_equal "scale_out_workers", decisions.first.action
    assert_equal (NOW + 30).iso8601, @store.state.dig("roles", "web", "last_scale_out_at")
    assert_equal({ "1.1.1.1" => 3 }, @store.decisions.last.dig("inputs", "workers_targets"))
  end

  test "with every host at its ceiling it adds containers, and the cooldown from the worker step holds it first" do
    observe current: 2, workers: { "1.1.1.1" => host([ 5, 5 ], ceiling: 5) }
    @store.files["state"] = { "roles" => { "web" => { "last_scale_out_at" => (NOW - 10).iso8601, "above_since" => (NOW - 60).iso8601 } } }
    @reader.value = 80

    controller = start
    assert_equal [ "cooldown" ], tick(controller, NOW).first.reasons

    tick(controller, NOW + 60)
    assert_equal [ [ "web", 4 ] ], @cli.scale_sets
    assert_empty @cli.worker_steps
  end

  test "a quiet role at its container floor gives workers back, and forgets the record of a host back at base" do
    observe current: 1, workers: { "1.1.1.1" => host([ 3 ], base: 2) }
    @reader.value = 5

    controller = start
    tick(controller, NOW)
    tick(controller, NOW + 600)

    assert_equal [ [ "web", { "1.1.1.1" => 2 }, [ "1.1.1.1" ] ] ], @cli.worker_steps
    assert_equal (NOW + 600).iso8601, @store.state.dig("roles", "web", "last_scale_in_at")
  end

  test "a worker step that fails is the role's action_failed hold, counted in containers, naming what it tried" do
    observe current: 2, workers: { "1.1.1.1" => host([ 2, 2 ], ceiling: 5) }
    @cli.on_scale_workers = ->(*) { raise Dash::Cli::BootError, "web did not reach 3 workers per container on 1.1.1.1" }
    @reader.value = 80

    controller = start
    tick(controller, NOW)
    decision = tick(controller, NOW + 30).first

    assert_equal [ "hold", 2, 2, [ "action_failed" ] ], [ decision.action, decision.from, decision.to, decision.reasons ]
    assert_equal({ action: "scale_out_workers", to: 3, workers: { "1.1.1.1" => 3 } }, decision.inputs[:attempted])
    assert_match "did not reach 3 workers", decision.error
    assert_equal (NOW + 30).iso8601, @store.state.dig("roles", "web", "last_scale_out_at"),
      "signals may have gone out, so the cooldown starts: the next tick must not step again from a half-changed count"
  end

  test "after a failed worker step the next tick holds for cooldown/up instead of stepping again" do
    observe current: 2, workers: { "1.1.1.1" => host([ 2, 2 ], ceiling: 5) }
    @cli.on_scale_workers = ->(*) { raise Dash::Cli::BootError, "web did not reach 3 workers per container on 1.1.1.1" }
    @reader.value = 80

    controller = start
    tick(controller, NOW)
    tick(controller, NOW + 30)
    observe current: 2, workers: { "1.1.1.1" => host([ 3, 2 ], ceiling: 5) }
    @cli.on_scale_workers = nil

    assert_equal [ "cooldown" ], tick(controller, NOW + 40).first.reasons
    assert_equal 1, @cli.worker_steps.size
  end

  test "a failed worker step down starts cooldown/down: a slow worker exit is never sent a second TTOU" do
    observe current: 1, workers: { "1.1.1.1" => host([ 3 ], base: 2) }
    @cli.on_scale_workers = ->(*) { raise Dash::Cli::BootError, "web did not reach 2 workers per container on 1.1.1.1" }
    @reader.value = 5

    controller = start
    tick(controller, NOW)
    assert_equal [ "action_failed" ], tick(controller, NOW + 600).first.reasons
    @cli.on_scale_workers = nil

    decision = tick(controller, NOW + 610).first
    assert_equal [ "hold", [ "cooldown" ] ], [ decision.action, decision.reasons ]
    assert_equal NOW + 1200, decision.eligible_at
    assert_equal 1, @cli.worker_steps.size
  end

  test "a worker step that could not take the deploy lock sent nothing, so it starts no cooldown" do
    observe current: 2, workers: { "1.1.1.1" => host([ 2, 2 ], ceiling: 5) }
    @cli.on_scale_workers = ->(*) { raise Dash::Cli::LockError, "Deploy lock held" }
    @reader.value = 80

    controller = start
    tick(controller, NOW)
    decision = tick(controller, NOW + 30).first

    assert_equal [ "lock_busy" ], decision.reasons
    assert_nil @store.state.dig("roles", "web", "last_scale_out_at")
  end

  test "the metrics carry each host's workers per container and keep the containers in containers" do
    observe current: 2, workers: { "1.1.1.1" => host([ 3, 3 ], ceiling: 5), "10.0.0.22" => host([ nil ]) }
    @reader.value = 80

    controller = start
    tick(controller, NOW)
    tick(controller, NOW + 30)

    assert_match %(dash_autoscale_workers{role="web",host="1.1.1.1"} 3), controller.metrics.render
    assert_no_match %(host="10.0.0.22"), controller.metrics.render
    assert_match %(dash_autoscale_containers{role="web",state="running"} 2), controller.metrics.render
  end

  private
    def start(now: NOW)
      Dash::Autoscale::Controller.new(cli: @cli, clock: -> { now }, reader: @reader).tap(&:start)
    end

    def tick(controller, now)
      controller.instance_variable_set(:@clock, -> { now })
      controller.tick
    end

    def observe(current:, workers:)
      Dash::Autoscale::Observation.stubs(:take).returns(Dash::Autoscale::Observation.new(role: DASH.config.role(:web), current: current, workers: workers))
    end

    def host(live, base: 2, ceiling: 5, room: nil)
      { live: live, base: base, ceiling: ceiling, room: room }
    end
end
