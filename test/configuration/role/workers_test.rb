require "test_helper"

class ConfigurationRoleWorkersTest < ActiveSupport::TestCase
  GIB = 1024**3
  MIB = 1024**2

  setup do
    @deploy = {
      service: "app", image: "dhh/app", registry: { "username" => "dhh", "password" => "secret" },
      builder: { "arch" => "amd64" },
      servers: {
        "web" => { "hosts" => [ "1.1.1.1", "1.1.1.2" ] },
        "jobs" => { "hosts" => [ "1.1.1.3" ], "cmd" => "bin/jobs", "healthcheck" => false }
      }
    }
  end

  test "a role without workers has none, which is today's behaviour" do
    assert_nil role(:web).workers
  end

  test "defaults" do
    workers = workers_with({})

    assert_equal "WEB_CONCURRENCY", workers.env
    assert_equal 1, workers.per_cpu
    assert_nil workers.memory
    assert_equal 0, workers.base_memory
    assert_equal 0.15, workers.headroom
    assert workers.overlap?
    assert_equal 1, workers.min
    assert_nil workers.max
    assert_equal "TTIN", workers.signal_up
    assert_equal "TTOU", workers.signal_down
    assert workers.signals?
    assert_equal "cluster worker", workers.process_pattern
    assert_equal "auto", workers.master
  end

  test "reads every key" do
    workers = workers_with("env" => "PUMA_WORKERS", "per_cpu" => 1.5, "memory" => "900M", "base_memory" => "1G",
      "headroom" => "20%", "overlap" => false, "min" => 2, "max" => 8, "signals" => { "up" => "USR1", "down" => "SIGUSR2" },
      "process_pattern" => "worker", "master" => "child")

    assert_equal "PUMA_WORKERS", workers.env
    assert_equal 1.5, workers.per_cpu
    assert_equal 900 * MIB, workers.memory
    assert_equal GIB, workers.base_memory
    assert_equal 0.2, workers.headroom
    assert_not workers.overlap?
    assert_equal [ 2, 8 ], [ workers.min, workers.max ]
    assert_equal [ "USR1", "USR2" ], [ workers.signal_up, workers.signal_down ]
    assert_equal "worker", workers.process_pattern
    assert_equal "child", workers.master
  end

  test "byte sizes take K, M, G and T, with or without B, and plain numbers as bytes" do
    assert_equal 512 * 1024, workers_with("memory" => "512K").memory
    assert_equal 900 * MIB, workers_with("memory" => "900MB").memory
    assert_equal (1.5 * GIB).to_i, workers_with("memory" => "1.5g").memory
    assert_equal 1024**4, workers_with("memory" => "1T").memory
    assert_equal 1_000_000, workers_with("memory" => 1_000_000).memory
  end

  test "headroom takes a percentage string or a number of percent" do
    assert_equal 0.1, workers_with("headroom" => 10).headroom
    assert_equal 0, workers_with("headroom" => "0%").headroom
  end

  test "signals: false means reboot-only" do
    workers = workers_with("signals" => false)

    assert_not workers.signals?
    assert_nil workers.signal_up
  end

  test "master defaults to auto whatever cmd starts with, since the image's CMD may wrap it" do
    assert_equal "auto", workers_with({}).master

    @deploy[:servers]["web"]["cmd"] = "./bin/thrust ./bin/rails server"
    assert_equal "auto", workers_with({}).master

    @deploy[:servers]["web"]["cmd"] = "bundle exec puma"
    assert_equal "auto", workers_with({}).master
  end

  test "an explicit master is kept" do
    @deploy[:servers]["web"]["cmd"] = "./bin/thrust ./bin/rails server"
    assert_equal "pid1", workers_with("master" => "pid1").master
    assert_equal "child", workers_with("master" => "child").master
    assert_equal "auto", workers_with("master" => "auto").master
  end

  test "every signal docker can send has its Linux number, for the SigCgt check inside the container" do
    numbers = Dash::Configuration::Role::Workers::LINUX_SIGNAL_NUMBERS

    assert_equal Dash::Configuration::Role::Drain::SIGNALS.sort, numbers.keys.sort
    assert_equal [ 10, 21, 22 ], numbers.values_at("USR1", "TTIN", "TTOU")
    assert numbers.values.all? { |number| number.between?(1, 31) }
  end

  test "docker-init, which docker run --init makes PID 1, is a supervisor" do
    assert_includes Dash::Configuration::Role::Workers::SUPERVISORS, "docker-init"
  end

  test "the CPU count is the online CPUs times per_cpu, rounded down" do
    assert_equal 4, workers_with({}).count_for(cpus: 4, mem_total: 16 * GIB, replicas: 1)
    assert_equal 3, workers_with("per_cpu" => 1.5).count_for(cpus: 2, mem_total: 16 * GIB, replicas: 1)
  end

  test "memory caps the count at what fits old and new containers together" do
    workers = workers_with("memory" => "900M", "base_memory" => "700M", "headroom" => "15%")

    # usable 3.4 GiB, halved for the overlap = 1740.8 MiB; minus 700M base = 1040.8 MiB → 1 worker
    assert_equal 1, workers.fit(mem_total: 4 * GIB, replicas: 1)
    assert_equal 1, workers.count_for(cpus: 4, mem_total: 4 * GIB, replicas: 1)

    # usable 13.6 GiB, halved = 6963.2 MiB; minus 700M = 6263.2 MiB → 6 workers, capped by 8 CPUs
    assert_equal 6, workers.count_for(cpus: 8, mem_total: 16 * GIB, replicas: 1)
  end

  test "without the overlap the whole usable memory is the budget" do
    workers = workers_with("memory" => "900M", "base_memory" => "700M", "overlap" => false)

    # usable 3481.6 MiB minus 700M = 2781.6 MiB → 3 workers
    assert_equal 3, workers.fit(mem_total: 4 * GIB, replicas: 1)
    assert_equal 2, workers.count_for(cpus: 2, mem_total: 4 * GIB, replicas: 1)
  end

  test "replicas split the memory between their containers" do
    workers = workers_with("memory" => "500M", "base_memory" => "500M", "overlap" => false, "headroom" => 0)

    # 8 GiB for two containers: 4096 MiB each, minus 500M base → 7 workers
    assert_equal 7, workers.fit(mem_total: 8 * GIB, replicas: 2)
    assert_equal 15, workers.fit(mem_total: 8 * GIB, replicas: 1)
  end

  test "the count stays within min and max" do
    workers = workers_with("memory" => "900M", "base_memory" => "700M", "min" => 2, "max" => 3)

    assert_equal 2, workers.count_for(cpus: 4, mem_total: 4 * GIB, replicas: 1)
    assert_equal 3, workers.count_for(cpus: 16, mem_total: 64 * GIB, replicas: 1)
  end

  test "a fit below zero is zero, and the count is still min" do
    workers = workers_with("memory" => "900M", "base_memory" => "4G")

    assert_equal 0, workers.fit(mem_total: 4 * GIB, replicas: 1)
    assert_equal 1, workers.count_for(cpus: 4, mem_total: 4 * GIB, replicas: 1)
  end

  test "without a memory budget only the CPUs count, and unknown CPUs mean min" do
    workers = workers_with("max" => 6)

    assert_nil workers.fit(mem_total: 4 * GIB, replicas: 1)
    assert_equal 6, workers.count_for(cpus: 12, mem_total: nil, replicas: 1)
    assert_equal 1, workers.count_for(cpus: nil, mem_total: 4 * GIB, replicas: 1)
  end

  test "need is base plus workers, per replica, doubled for the overlap" do
    workers = workers_with("memory" => "900M", "base_memory" => "700M")

    assert_equal 2 * (700 + 2 * 900) * MIB, workers.need(2, replicas: 1)
    assert_equal 2 * (700 + 2 * 900) * MIB, workers.need(2, replicas: 2, overlap: false)
  end

  test "boot_memory defaults to memory, and is nil without a budget" do
    assert_equal 900 * MIB, workers_with("memory" => "900M").boot_memory
    assert_nil workers_with({}).boot_memory
  end

  test "with boot_memory the overlap fits one container at memory beside a fresh one at boot size" do
    workers = capped_workers

    # usable 6800 MiB − 2 × 560 base = 5680 MiB over 1320 + 480 a worker → 3; halving would give 2
    assert_equal 3, workers.fit(mem_total: 8000 * MIB, replicas: 1)
    assert_equal 3, workers.count_for(cpus: 4, mem_total: 8000 * MIB, replicas: 1)
    assert_equal (3 * 1320 + 560 + 3 * 480 + 560) * MIB, workers.need(3, replicas: 1)

    # usable 3060 MiB − 1120 = 1940 MiB over 1800 → 1
    assert_equal 1, workers.count_for(cpus: 2, mem_total: 3600 * MIB, replicas: 1)
  end

  test "with boot_memory and replicas, each container pair shares the usable memory" do
    workers = capped_workers

    # 6800 / 2 = 3400 − 1120 = 2280 over 1800 → 1
    assert_equal 1, workers.fit(mem_total: 8000 * MIB, replicas: 2)
    assert_equal 2 * (2 * 560 + 1320 + 480) * MIB, workers.need(1, replicas: 2)
  end

  test "a fit not at_boot counts the container beside at memory too, as without boot_memory" do
    # 6800 / 2 = 3400 − 560 = 2840 over 1320 → 2
    assert_equal 2, capped_workers.fit(mem_total: 8000 * MIB, replicas: 1, at_boot: false)
  end

  test "fit_beside fits new containers beside running ones that grow to memory" do
    # 6800 − (560 + 3 × 1320) − 560 = 1720 over 1320 → 1
    assert_equal 1, capped_workers.fit_beside(mem_total: 8000 * MIB, live_counts: [ 3 ], replicas: 1)
    # 6800 − (560 + 1320) − 560 = 4360 over 1320 → 3
    assert_equal 3, capped_workers.fit_beside(mem_total: 8000 * MIB, live_counts: [ 1 ], replicas: 1)
    # two new containers beside two at 1: 6800 − 2 × 1880 − 2 × 560 = 1920 over 2 × 1320 → 0
    assert_equal 0, capped_workers.fit_beside(mem_total: 8000 * MIB, live_counts: [ 1, 1 ], replicas: 2)
    assert_nil workers_with({}).fit_beside(mem_total: 8000 * MIB, live_counts: [ 3 ], replicas: 1)
  end

  test "count_within takes the CPUs and a fit, within min and max" do
    assert_equal 1, capped_workers.count_within(cpus: 4, fit: 1)
    assert_equal 3, capped_workers.count_within(cpus: 4, fit: nil)
    assert_equal 1, capped_workers.count_within(cpus: nil, fit: 5)
  end

  test "without the overlap boot_memory changes neither the fit nor the need" do
    workers = workers_with("memory" => "1320M", "boot_memory" => "480M", "base_memory" => "560M", "headroom" => "15%", "overlap" => false)

    assert_equal 4, workers.fit(mem_total: 8000 * MIB, replicas: 1)
    assert_equal (560 + 3 * 1320) * MIB, workers.need(3, replicas: 1)
  end

  test "boot_need is one fresh container per replica at boot size" do
    assert_equal 2 * (560 + 3 * 480) * MIB, capped_workers.boot_need(3, replicas: 2)
    assert_equal (700 + 2 * 900) * MIB, workers_with("memory" => "900M", "base_memory" => "700M").boot_need(2, replicas: 1)
  end

  test "clamp keeps a count within min and max" do
    workers = workers_with("min" => 2, "max" => 4)

    assert_equal 2, workers.clamp(1)
    assert_equal 4, workers.clamp(9)
    assert_equal 3, workers.clamp(3)
  end

  test "to_s summarises the bounds, the variable and the budget" do
    assert_equal "workers 2–8 in WEB_CONCURRENCY, 900M each", workers_with("memory" => "900M", "min" => 2, "max" => 8).to_s
    assert_equal "workers 1+ in WEB_CONCURRENCY", workers_with({}).to_s
    assert_equal "workers 1–3 in WEB_CONCURRENCY, 1320M each, 480M at boot", capped_workers.to_s
  end

  test "invalid values are configuration errors naming the key" do
    {
      { "memory" => "lots" } => "servers/web/workers/memory: lots is not a size",
      { "memory" => "0M" } => "servers/web/workers/memory: must be more than 0",
      { "memory" => 0 } => "servers/web/workers/memory: must be more than 0",
      { "base_memory" => "-1M" } => "servers/web/workers/base_memory: -1M is not a size",
      { "memory" => "900M", "boot_memory" => "1G" } => "servers/web/workers/boot_memory: cannot be more than memory (900M)",
      { "memory" => "900M", "boot_memory" => "0M" } => "servers/web/workers/boot_memory: must be more than 0",
      { "memory" => "900M", "boot_memory" => 0 } => "servers/web/workers/boot_memory: must be more than 0",
      { "memory" => "900M", "boot_memory" => "-1M" } => "servers/web/workers/boot_memory: -1M is not a size",
      { "boot_memory" => "400M" } => "servers/web/workers/boot_memory: needs memory",
      { "headroom" => "100%" } => "servers/web/workers/headroom: must be from 0% to under 100%",
      { "per_cpu" => 0 } => "servers/web/workers/per_cpu: must be more than 0",
      { "per_cpu" => "two" } => "servers/web/workers/per_cpu: must be more than 0",
      { "per_cpu" => Float::INFINITY } => "servers/web/workers/per_cpu: must be more than 0",
      { "min" => 0 } => "servers/web/workers/min: must be at least 1",
      { "min" => 3, "max" => 2 } => "servers/web/workers: min (3) cannot be greater than max (2)",
      { "env" => "WEB CONCURRENCY" } => "servers/web/workers/env: WEB CONCURRENCY is not an environment variable name",
      { "signals" => { "up" => "NOPE" } } => "servers/web/workers/signals/up: NOPE is not a signal docker can send",
      { "signals" => { "up" => "KILL" } } => "servers/web/workers/signals/up: KILL cannot be caught, so no app server scales on it",
      { "signals" => { "down" => "SIGSTOP" } } => "servers/web/workers/signals/down: SIGSTOP cannot be caught, so no app server scales on it",
      { "signals" => true } => "servers/web/workers/signals: should be a hash with up and down, or false",
      { "master" => "bogus" } => "servers/web/workers/master: must be pid1, child or auto",
      { "process_pattern" => "" } => "servers/web/workers/process_pattern: must not be empty",
      { "overlap" => "yes" } => "servers/web/workers/overlap: should be a boolean"
    }.each do |config, message|
      error = assert_raises(Dash::ConfigurationError, config.inspect) { workers_with(config) }
      assert_equal message, error.message
    end
  end

  test "an unknown key is a configuration error" do
    error = assert_raises(Dash::ConfigurationError) { workers_with("threads" => 5) }
    assert_equal "servers/web/workers: unknown key: threads", error.message
  end

  test "workers must be a hash" do
    @deploy[:servers]["web"]["workers"] = 3
    error = assert_raises(Dash::ConfigurationError) { role(:web) }
    assert_equal "servers/web/workers: should be a hash", error.message
  end

  test "a hand-set value in env wins and is reported" do
    @deploy[:servers]["web"]["workers"] = {}
    @deploy[:servers]["web"]["env"] = { "clear" => { "WEB_CONCURRENCY" => 5 } }

    assert_equal "5", role(:web).hand_set_workers("1.1.1.1")
  end

  test "a hand-set secret wins too, with its value unknown" do
    @deploy[:servers]["web"]["workers"] = {}
    @deploy[:env] = { "secret" => [ "WEB_CONCURRENCY:PROD_CONCURRENCY" ] }

    assert_equal :secret, role(:web).hand_set_workers("1.1.1.1")
  end

  test "a role whose env does not set the variable has no hand-set value" do
    @deploy[:servers]["web"]["workers"] = {}

    assert_nil role(:web).hand_set_workers("1.1.1.1")
  end

  private
    # Workers capped at 1200 MB (plus 10% jitter) that weigh 480 MB in a fresh container.
    def capped_workers
      workers_with("memory" => "1320M", "boot_memory" => "480M", "base_memory" => "560M", "headroom" => "15%", "max" => 3)
    end

    def workers_with(config)
      @deploy[:servers]["web"]["workers"] = config
      role(:web).workers
    end

    def role(name)
      Dash::Configuration.new(@deploy).role(name)
    end
end
