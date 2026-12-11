require "test_helper"

class CliAppWorkerPlanTest < ActiveSupport::TestCase
  GIB = 1024**3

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

  private
    def plan(cpus:, total:, recorded: nil, available: total, requested: nil)
      Dash::Cli::App::WorkerPlan.new(@web, "1.1.1.1", replicas: 1, recorded: recorded, requested: requested,
        stats: { cpus: cpus, memory: { total_bytes: total, available_bytes: available } })
    end
end
