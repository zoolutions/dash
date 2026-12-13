require_relative "../diagnostics/diagnostics_test_case"

class AutoscaleObservationTest < DiagnosticsTestCase
  setup do
    configure :deploy_with_scale_schedule
    Dash::Autoscale::Pool.any_instance.stubs(:members_for).returns([
      Dash::Autoscale::Member.new(id: "m1", host: "10.0.0.22", role: "payments", state: "started"),
      Dash::Autoscale::Member.new(id: "m2", host: "10.0.0.23", role: "payments", state: "stopped")
    ])
  end

  test "counts the containers running on the baseline and the started members" do
    stub_capture "1.1.1.2", "{{.Names}}\\t{{.Status}}", "app-payments-123\tUp\napp-payments.2-123\tUp\napp-payments.3-123\tUp\n"
    stub_capture "10.0.0.22", "{{.Names}}\\t{{.Status}}", "app-payments-123\tUp\n"

    observation = Dash::Autoscale::Observation.take(payments)

    assert_equal 4, observation.current
    assert_equal [ "m1" ], observation.members.map(&:id)
    assert_equal [ "m1", "m2" ], observation.pool.map(&:id)
    assert_equal [ "10.0.0.22" ], observation.member_hosts
    assert_equal({}, observation.unreadable_baseline)
    assert_equal({}, observation.unreachable_members)
    assert_nil observation.pool_error
  end

  test "a member that does not answer is unreachable; the rest still count" do
    stub_capture "1.1.1.2", "{{.Names}}\\t{{.Status}}", "app-payments-123\tUp\n"
    stub_unreachable "10.0.0.22", "{{.Names}}\\t{{.Status}}"

    observation = Dash::Autoscale::Observation.take(payments)

    assert_equal 1, observation.current
    assert_equal [ "10.0.0.22" ], observation.unreachable_members.keys
    assert_match "ECONNREFUSED", observation.unreachable_members["10.0.0.22"]
    assert_equal({}, observation.unreadable_baseline)
  end

  test "a baseline host that does not answer is unreadable baseline, never a member to replace" do
    stub_unreachable "1.1.1.2", "{{.Names}}\\t{{.Status}}"
    stub_capture "10.0.0.22", "{{.Names}}\\t{{.Status}}", ""

    observation = Dash::Autoscale::Observation.take(payments)

    assert_equal [ "1.1.1.2" ], observation.unreadable_baseline.keys
    assert_equal({}, observation.unreachable_members)
  end

  test "a pool that cannot be read is the pool error" do
    Dash::Autoscale::Pool.any_instance.unstub(:members_for)
    Dash::Autoscale::Provider::Upcloud.any_instance.stubs(:members).raises(Dash::Autoscale::ProviderError, "down")

    observation = Dash::Autoscale::Observation.take(payments)

    assert_equal "Could not read the payments pool: down", observation.pool_error
    assert_nil observation.current
    assert_equal [], observation.members
  end

  test "a worker ladder keeps each host's live workers per container, its base, its ceiling and the workers its free memory holds" do
    configure :deploy_with_scale_workers
    Dash::Autoscale::Pool.any_instance.stubs(:members_for).returns([ Dash::Autoscale::Member.new(id: "m1", host: "10.0.0.22", role: "web", state: "started") ])
    stub_capture "1.1.1.1", "{{.Names}}\\t{{.Status}}", "app-web-123\tUp\napp-web.2-123\tUp\n"
    stub_capture "10.0.0.22", "{{.Names}}\\t{{.Status}}", ""
    stub_snapshot "1.1.1.1", { "app-web-123" => 2, "app-web.2-123" => 2 }, total_gib: 16, available_gib: 4
    stub_snapshot "10.0.0.22", {}, total_gib: 16, available_gib: 4

    observation = Dash::Autoscale::Observation.take(DASH.config.role(:web))

    # 4 CPUs × 0.5 is a base of 2; 2 containers of 500M + n × 500M, twice over, in 85% of 16G
    # fit 5; 4G free less 15% of 16G holds 3 more.
    assert_equal({ "1.1.1.1" => { live: [ 2, 2 ], base: 2, ceiling: 5, room: 3 } }, observation.workers)
  end

  test "a container whose workers could not be counted rides along as nil, for the policy to hold on" do
    configure :deploy_with_scale_workers
    Dash::Autoscale::Pool.any_instance.stubs(:members_for).returns([])
    stub_capture "1.1.1.1", "{{.Names}}\\t{{.Status}}", "app-web-123\tUp\n"
    stub_capture "1.1.1.1", "docker top", "garbled"

    assert_equal [ nil ], Dash::Autoscale::Observation.take(DASH.config.role(:web)).workers.dig("1.1.1.1", :live)
  end

  test "with a fresh dash-puma file the ladder steps from Puma's target, what the signals move, even mid-change" do
    configure :deploy_with_scale_workers
    Dash::Autoscale::Pool.any_instance.stubs(:members_for).returns([])
    stub_capture "1.1.1.1", "{{.Names}}\\t{{.Status}}", "app-web-123\tUp\napp-web.2-123\tUp\n"
    marker, separator = Dash::Commands::App::WORKER_CONTAINER_MARKER, Dash::Commands::App::BOOT_STATE_SEPARATOR
    processes = "#{marker} app-web-123\nPID COMMAND\n1 master\n2 cluster worker 1\n3 cluster worker 2\n#{marker} app-web.2-123\nPID COMMAND\n1 master\n2 cluster worker 1\n3 cluster worker 2\n"
    file = ->(booted, target) { JSON.generate(schema: 1, at: "2026-12-12T10:00:00Z", mode: "cluster", workers_target: target, booted_workers: booted, workers: []) }
    puma = "#{Time.utc(2026, 12, 12, 10).to_i}\napp-web-123\t#{file.(3, 4)}\napp-web.2-123\t#{file.(2, 2)}\n"
    stub_capture "1.1.1.1", "docker top", [ "", processes, "", "4", "", "", "", "" ].join("\n#{separator}\n") + "\n#{Dash::Commands::App::PUMA_STATS_MARKER}\n#{puma}"

    assert_equal [ 4, 2 ], Dash::Autoscale::Observation.take(DASH.config.role(:web)).workers.dig("1.1.1.1", :live)
  end

  test "a container whose workers could not be counted stays nil even with Puma's target" do
    assert_nil Dash::Autoscale::Observation.settled(workers: nil, target: 3)
    assert_equal [ 4, 2 ], [ Dash::Autoscale::Observation.settled(workers: 3, target: 4), Dash::Autoscale::Observation.settled(workers: 2, target: nil) ]
  end

  test "a single-mode file gives the ladder no target, so it reads the counted workers, as the signals do" do
    configure :deploy_with_scale_workers
    Dash::Autoscale::Pool.any_instance.stubs(:members_for).returns([])
    stub_capture "1.1.1.1", "{{.Names}}\\t{{.Status}}", "app-web-123\tUp\n"
    single = JSON.generate(JSON.parse(File.read(File.expand_path("../fixtures/puma_stats/single.json", __dir__))))
    puma = "#{Time.utc(2026, 12, 12, 10).to_i + 3}\napp-web-123\t#{single}\n"
    stub_capture "1.1.1.1", "docker top", [ "", "#{Dash::Commands::App::WORKER_CONTAINER_MARKER} app-web-123\nPID COMMAND\n1 puma\n", "", "4", "", "", "", "" ]
      .join("\n#{Dash::Commands::App::BOOT_STATE_SEPARATOR}\n") + "\n#{Dash::Commands::App::PUMA_STATS_MARKER}\n#{puma}"

    assert_equal [ 0 ], Dash::Autoscale::Observation.take(DASH.config.role(:web)).workers.dig("1.1.1.1", :live)
  end

  test "a host whose CPUs or memory could not be read has no base or ceiling, so the policy holds instead of sizing it to min" do
    configure :deploy_with_scale_workers
    Dash::Autoscale::Pool.any_instance.stubs(:members_for).returns([])
    stub_capture "1.1.1.1", "{{.Names}}\\t{{.Status}}", "app-web-123\tUp\n"
    marker = Dash::Commands::App::WORKER_CONTAINER_MARKER
    stub_capture "1.1.1.1", "docker top", [ "", "#{marker} app-web-123\nPID COMMAND\n1 master\n2 cluster worker 1", "", "", "", "", "", "" ].join("\n#{Dash::Commands::App::BOOT_STATE_SEPARATOR}\n")

    assert_equal({ live: [ 1 ], base: nil, ceiling: nil, room: nil }, Dash::Autoscale::Observation.take(DASH.config.role(:web)).workers["1.1.1.1"])
  end

  test "a role that is no worker ladder carries no workers" do
    stub_capture "1.1.1.2", "{{.Names}}\\t{{.Status}}", "app-payments-123\tUp\n"
    stub_capture "10.0.0.22", "{{.Names}}\\t{{.Status}}", ""

    assert_nil Dash::Autoscale::Observation.take(payments).workers
  end

  private
    GIB_KB = 1024 * 1024

    # A #worker_snapshot capture: no recorded count, each container's processes, the host's stats (4 CPUs).
    def stub_snapshot(host, counts, total_gib:, available_gib:)
      marker = Dash::Commands::App::WORKER_CONTAINER_MARKER
      output = counts.map { |name, count| "#{marker} #{name}\nPID COMMAND\n1 master\n#{(1..count).map { |n| "#{n + 1} cluster worker #{n}" }.join("\n")}" }.join("\n")
      meminfo = "MemTotal: #{total_gib * GIB_KB} kB\nMemAvailable: #{available_gib * GIB_KB} kB"

      stub_capture host, "docker top", [ "", output, "0.1 0.1 0.1 1/1 1", "4", meminfo, "", "", "1.0 1.0" ].join("\n#{Dash::Commands::App::BOOT_STATE_SEPARATOR}\n")
    end

    def payments
      DASH.config.role(:payments)
    end
end
