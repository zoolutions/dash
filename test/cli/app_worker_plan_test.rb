require "test_helper"

class CliAppWorkerPlanTest < ActiveSupport::TestCase
  GIB = 1024**3
  MIB = 1024**2

  setup do
    @config = Dash::Configuration.create_from(config_file: Pathname.new(File.expand_path("../fixtures/deploy_with_workers.yml", __dir__)))
    @web = @config.role(:web)
  end

  test "with nothing running the count is computed from the host" do
    plan = plan(cpus: 8, total: 16 * GIB)

    assert_equal 6, plan.count
    assert_equal 6, plan.env_count
    assert_equal "6 workers in WEB_CONCURRENCY (computed; 8 CPUs, 16.0 GiB, fit 6)", plan.to_s
  end

  test "a count dash scale workers recorded is kept, within the bounds and the fit" do
    assert_equal 3, plan(recorded: 3, cpus: 8, total: 16 * GIB).count
    assert_equal 6, plan(recorded: 9, cpus: 16, total: 16 * GIB).count
    assert_equal "3 workers in WEB_CONCURRENCY (set by dash scale workers; 8 CPUs, 16.0 GiB, fit 6)", plan(recorded: 3, cpus: 8, total: 16 * GIB).to_s
  end

  test "without a recorded count the host is sized afresh, whatever runs now" do
    # Adopting `workers:` on a role that ran 2, or a deploy catching a worker mid-restart:
    # neither is a choice to keep.
    assert_equal 6, plan(recorded: nil, cpus: 8, total: 16 * GIB).count
  end

  test "a requested count wins over a recorded one" do
    assert_equal 2, plan(recorded: 5, cpus: 8, total: 16 * GIB, requested: 2).count
  end

  test "a hand-set env value wins and is not set again" do
    @config.role(:web).stubs(:hand_set_workers).returns("5")
    plan = plan(recorded: 3, cpus: 8, total: 16 * GIB)

    assert_equal 5, plan.count
    assert_nil plan.env_count
    assert_match "(set in env;", plan.to_s
  end

  test "a hand-set secret leaves the count unknown and unchecked" do
    @config.role(:web).stubs(:hand_set_workers).returns(:secret)
    plan = plan(recorded: 3, cpus: 8, total: 16 * GIB, available: 0)

    assert_nil plan.count
    assert_nil plan.memory_shortfall
    assert_not plan.memory_unreadable?
    assert_match "? workers in WEB_CONCURRENCY (set in env by a secret;", plan.to_s
  end

  test "memory_shortfall names the need and what is free" do
    plan = plan(cpus: 2, total: 4 * GIB, available: 2 * GIB, requested: 2)

    assert_equal "web on 1.1.1.1 needs 2.4 GiB for 1 container of 2 workers (700 MiB base + 2 × 900 MiB), " \
      "but 1.4 GiB is free: 2.0 GiB available less 15% headroom (614 MiB of 4.0 GiB)", plan.memory_shortfall
  end

  test "with boot_memory the preflight checks the new container at its boot size" do
    web = boot_memory_role

    # 8000 MiB less 320 MiB of other use less an old container of 3 × 835 + 400 MiB
    beside_fresh = Dash::Cli::App::WorkerPlan.new(web, "1.1.1.1", replicas: 1, stats: capped_host(available: 4775 * MIB))
    assert_equal 3, beside_fresh.count
    assert_nil beside_fresh.memory_shortfall

    # ... and beside an old container at its cap, 3 × 1320 + 560 MiB
    beside_capped = Dash::Cli::App::WorkerPlan.new(web, "1.1.1.1", replicas: 1, stats: capped_host(available: 3160 * MIB))
    assert_equal "web on 1.1.1.1 needs 2.0 GiB for 1 container of 3 workers (560 MiB base + 3 × 480 MiB at boot), " \
      "but 1.9 GiB is free: 3.1 GiB available less 15% headroom (1.2 GiB of 7.8 GiB)", beside_capped.memory_shortfall
  end

  test "containers that start beside ones that stay are checked at memory, since nothing leaves" do
    plan = Dash::Cli::App::WorkerPlan.new(boot_memory_role, "1.1.1.1", replicas: 2, new_replicas: 1, replacing: false,
      stats: capped_host(available: 4775 * MIB), requested: 3)

    assert_equal "web on 1.1.1.1 needs 4.4 GiB for 1 container of 3 workers (560 MiB base + 3 × 1.3 GiB), " \
      "but 3.5 GiB is free: 4.7 GiB available less 15% headroom (1.2 GiB of 7.8 GiB)", plan.memory_shortfall
  end

  test "a captured plan (a replica joining, a rollout target) does not replace what runs" do
    # Containers that could not be counted, so the preflight figure alone is in play.
    snapshot = Dash::Cli::App::WorkerPlan::Snapshot.new(recorded: 3, counts: nil, stats: capped_host(available: 4775 * MIB))
    Dash::Cli::App::WorkerPlan.stubs(:snapshot).returns(snapshot)

    plan = Dash::Cli::App::WorkerPlan.capture(nil, boot_memory_role, "1.1.1.1", replicas: 1, new_replicas: 1)

    assert_not plan.replacing?
    assert_match "(560 MiB base + 3 × 1.3 GiB)", plan.memory_shortfall
  end

  test "a rollout target, which runs beside the live version at steady state, is sized with both at memory" do
    # Beside a live container of 1 worker, 3 would fit; both versions at 2 × memory hold 2.
    snapshot = Dash::Cli::App::WorkerPlan::Snapshot.new(recorded: nil, counts: { "app-web-1" => 1 }, stats: capped_host(available: 4775 * MIB))
    Dash::Cli::App::WorkerPlan.stubs(:snapshot).returns(snapshot)

    plan = Dash::Cli::App::WorkerPlan.capture(nil, boot_memory_role, "1.1.1.1", replicas: 1, new_replicas: 1, rollout: true)

    assert_equal 2, plan.fit
    assert_equal 2, plan.count
    assert_nil plan.memory_shortfall
  end

  test "a rollout target beside a live version with more workers fits beside it at memory" do
    # The live container runs the 3 its deploy fit, and grows to 3 × 1320 + 560 MiB.
    snapshot = Dash::Cli::App::WorkerPlan::Snapshot.new(recorded: 3, counts: { "app-web-1" => 3 }, stats: capped_host(available: 4775 * MIB))
    Dash::Cli::App::WorkerPlan.stubs(:snapshot).returns(snapshot)

    plan = Dash::Cli::App::WorkerPlan.capture(nil, boot_memory_role, "1.1.1.1", replicas: 1, new_replicas: 1, rollout: true)

    assert_equal 1, plan.fit
    assert_equal 1, plan.count
    assert_nil plan.memory_shortfall
  end

  test "without boot_memory a rollout target is sized as it always was, whatever the live containers run" do
    # 16 GiB, 8 CPUs: the overlap fit is 6; beside a live container at 8, 5 would fit.
    snapshot = Dash::Cli::App::WorkerPlan::Snapshot.new(recorded: nil, counts: { "app-web-1" => 8 },
      stats: { cpus: 8, memory: { total_bytes: 16 * GIB, available_bytes: 12 * GIB } })
    Dash::Cli::App::WorkerPlan.stubs(:snapshot).returns(snapshot)

    assert_equal 6, Dash::Cli::App::WorkerPlan.capture(nil, @web, "1.1.1.1", replicas: 1, new_replicas: 1, rollout: true).fit
  end

  test "with boot_memory and overlap: false a rollout target is sized as one container, as without boot_memory" do
    role = boot_memory_role
    role.workers.stubs(:overlap?).returns(false)
    snapshot = Dash::Cli::App::WorkerPlan::Snapshot.new(recorded: nil, counts: { "app-web-1" => 3 }, stats: capped_host(available: 4775 * MIB))
    Dash::Cli::App::WorkerPlan.stubs(:snapshot).returns(snapshot)

    # (6800 − 560) / 1320 → 4
    assert_equal 4, Dash::Cli::App::WorkerPlan.capture(nil, role, "1.1.1.1", replicas: 1, new_replicas: 1, rollout: true).fit
  end

  test "with boot_memory a joining replica fits beside its siblings at the workers they run" do
    role = boot_memory_role
    role.workers.stubs(:max).returns(nil)
    # The sibling runs the 7 its deploy at 1 replica fit on 16 GiB / 8 CPUs, still near boot size.
    snapshot = Dash::Cli::App::WorkerPlan::Snapshot.new(recorded: nil, counts: { "app-web-1" => 7 },
      stats: { cpus: 8, memory: { total_bytes: 16 * GIB, available_bytes: 9659 * MIB } })
    Dash::Cli::App::WorkerPlan.stubs(:snapshot).returns(snapshot)

    plan = Dash::Cli::App::WorkerPlan.capture(nil, role, "1.1.1.1", replicas: 2, new_replicas: 1)

    # The fit at 2 replicas is 3; beside 560 + 7 × 1320 MiB, (13926 − 9800 − 560) / 1320 → 2.
    assert_equal 2, plan.fit
    assert_equal 2, plan.count
  end

  test "without boot_memory a joining replica is sized as it always was, whatever its siblings run" do
    # Beside a sibling at 12 workers, 1 would fit; main sizes the join at the fit for 2 replicas.
    snapshot = Dash::Cli::App::WorkerPlan::Snapshot.new(recorded: nil, counts: { "app-web-1" => 12 },
      stats: { cpus: 8, memory: { total_bytes: 16 * GIB, available_bytes: 12 * GIB } })
    Dash::Cli::App::WorkerPlan.stubs(:snapshot).returns(snapshot)

    # 13926 / 2 / 2 − 700 → 3 workers at 900M.
    assert_equal 3, Dash::Cli::App::WorkerPlan.capture(nil, @web, "1.1.1.1", replicas: 2, new_replicas: 1).fit
  end

  test "with boot_memory a joining replica whose siblings could not be counted warns that it was sized without them" do
    snapshot = Dash::Cli::App::WorkerPlan::Snapshot.new(recorded: nil, counts: nil, stats: capped_host(available: 4775 * MIB))
    Dash::Cli::App::WorkerPlan.stubs(:snapshot).returns(snapshot)

    plan = Dash::Cli::App::WorkerPlan.capture(nil, boot_memory_role, "1.1.1.1", replicas: 2, new_replicas: 1)

    assert_includes plan.check_memory!, "Could not count the workers of web's running containers on 1.1.1.1, " \
      "so the new one was sized without them, as if they ran its count"
  end

  test "a joining replica without boot_memory, or beside counted siblings, has no such warning" do
    uncounted = Dash::Cli::App::WorkerPlan::Snapshot.new(recorded: nil, counts: nil, stats: { cpus: 8, memory: { total_bytes: 16 * GIB, available_bytes: 12 * GIB } })
    Dash::Cli::App::WorkerPlan.stubs(:snapshot).returns(uncounted)
    assert_empty Dash::Cli::App::WorkerPlan.capture(nil, @web, "1.1.1.1", replicas: 2, new_replicas: 1).check_memory!

    counted = Dash::Cli::App::WorkerPlan::Snapshot.new(recorded: nil, counts: { "app-web-1" => 1 }, stats: capped_host(available: 4775 * MIB))
    Dash::Cli::App::WorkerPlan.stubs(:snapshot).returns(counted)
    assert_empty Dash::Cli::App::WorkerPlan.capture(nil, boot_memory_role, "1.1.1.1", replicas: 2, new_replicas: 1).check_memory!
  end

  test "a hand-set count was sized by no fit, so uncounted siblings give no sizing warning" do
    role = boot_memory_role
    role.stubs(:hand_set_workers).returns("2")
    snapshot = Dash::Cli::App::WorkerPlan::Snapshot.new(recorded: nil, counts: nil, stats: capped_host(available: 4775 * MIB))
    Dash::Cli::App::WorkerPlan.stubs(:snapshot).returns(snapshot)

    assert_empty Dash::Cli::App::WorkerPlan.capture(nil, role, "1.1.1.1", replicas: 2, new_replicas: 1).check_memory!
  end

  test "the sizing warning names every new container" do
    snapshot = Dash::Cli::App::WorkerPlan::Snapshot.new(recorded: nil, counts: nil, stats: capped_host(available: 7000 * MIB))
    Dash::Cli::App::WorkerPlan.stubs(:snapshot).returns(snapshot)

    assert_includes Dash::Cli::App::WorkerPlan.capture(nil, boot_memory_role, "1.1.1.1", replicas: 3, new_replicas: 2).check_memory!,
      "Could not count the workers of web's running containers on 1.1.1.1, so the 2 new ones were sized without them, as if they ran their count"
  end

  test "a rollout target whose live containers could not be counted fits both at memory" do
    snapshot = Dash::Cli::App::WorkerPlan::Snapshot.new(recorded: nil, counts: nil, stats: capped_host(available: 4775 * MIB))
    Dash::Cli::App::WorkerPlan.stubs(:snapshot).returns(snapshot)

    assert_equal 2, Dash::Cli::App::WorkerPlan.capture(nil, boot_memory_role, "1.1.1.1", replicas: 1, new_replicas: 1, rollout: true).fit
  end

  test "growth_shortfall counts only the added workers against what is free" do
    plan = plan(cpus: 2, total: 4 * GIB, available: 2 * GIB)

    assert_equal "web on 1.1.1.1 needs 1.8 GiB for 2 more workers (2 × 900 MiB), but 1.4 GiB is free: " \
      "2.0 GiB available less 15% headroom (614 MiB of 4.0 GiB)", plan.growth_shortfall(2)
    assert_nil plan.growth_shortfall(1)
    assert_nil plan.growth_shortfall(0)
  end

  test "no shortfall when the new containers fit" do
    assert_nil plan(recorded: 1, cpus: 2, total: 4 * GIB, available: 3 * GIB).memory_shortfall
  end

  test "unreadable memory is reported as such, never as a shortfall" do
    plan = Dash::Cli::App::WorkerPlan.new(@web, "1.1.1.1", replicas: 1, recorded: 2, stats: { cpus: 2, memory: nil })

    assert_nil plan.memory_shortfall
    assert plan.memory_unreadable?
    assert_equal "2 workers in WEB_CONCURRENCY (set by dash scale workers; 2 CPUs)", plan.to_s
  end

  test "a role without a memory budget has nothing to check" do
    plan = Dash::Cli::App::WorkerPlan.new(@config.role(:jobs), "1.1.1.2", replicas: 2, stats: { cpus: 4, memory: nil })

    assert_equal 4, plan.count
    assert_nil plan.memory_shortfall
    assert_not plan.memory_unreadable?
  end

  test "a fresh cluster file gives the booted workers as live and Puma's target as what signals move" do
    snapshot = snapshot_with(puma: { "app-web-1" => reading(booted: 2, target: 3), "app-web-2" => reading(booted: 3, target: 3, age: 31),
      "app-web-3" => reading(booted: 1, target: 1, mode: "single") })

    assert_equal [ 2, 3 ], [ snapshot.live("app-web-1"), snapshot.signalled("app-web-1") ]
    assert_equal [ 4, 4 ], [ snapshot.live("app-web-2"), snapshot.signalled("app-web-2") ], "a stale file counts as none"
    assert_equal [ 0, 0 ], [ snapshot.live("app-web-3"), snapshot.signalled("app-web-3") ], "a single-mode server has no workers to signal"
    assert_equal [ 5, 5 ], [ snapshot.live("app-web-4"), snapshot.signalled("app-web-4") ]
    assert_nil snapshot.live("app-web-5")
  end

  test "containers that could not be listed have no live count, whatever the files say" do
    snapshot = Dash::Cli::App::WorkerPlan::Snapshot.new(recorded: nil, counts: nil, stats: {}, puma: { "app-web-1" => reading(booted: 2, target: 3) })

    assert_nil snapshot.live("app-web-1")
    assert_nil snapshot.signalled("app-web-1")
  end

  test "a snapshot without dash-puma readings counts process titles" do
    snapshot = Dash::Cli::App::WorkerPlan::Snapshot.new(recorded: nil, counts: { "app-web-1" => 2 }, stats: {})

    assert_equal({}, snapshot.puma)
    assert_equal 2, snapshot.live("app-web-1")
  end

  private
    def boot_memory_role
      Dash::Configuration.create_from(config_file: Pathname.new(File.expand_path("../fixtures/deploy_with_boot_memory.yml", __dir__))).role(:web)
    end

    # 4 CPUs and 8000 MiB.
    def capped_host(available:)
      { cpus: 4, memory: { total_bytes: 8000 * MIB, available_bytes: available } }
    end

    def snapshot_with(puma:)
      Dash::Cli::App::WorkerPlan::Snapshot.new(recorded: nil, counts: { "app-web-1" => 4, "app-web-2" => 4, "app-web-3" => 0, "app-web-4" => 5 }, stats: {}, puma: puma)
    end

    def reading(booted:, target:, mode: "cluster", age: 1)
      json = JSON.generate(schema: 1, at: "2026-12-12T10:00:00Z", mode: mode, workers_target: target, booted_workers: booted, workers: [])
      Dash::PumaStats::Reading.new(stats: Dash::PumaStats.parse(json, now: Time.utc(2026, 12, 12, 10).to_i + age), error: nil)
    end

    def plan(cpus:, total:, recorded: nil, available: total, requested: nil)
      Dash::Cli::App::WorkerPlan.new(@web, "1.1.1.1", replicas: 1, recorded: recorded, requested: requested,
        stats: { cpus: cpus, memory: { total_bytes: total, available_bytes: available } })
    end
end
