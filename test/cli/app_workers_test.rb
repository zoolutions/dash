require_relative "cli_test_case"

class CliAppWorkersTest < CliTestCase
  SEPARATOR = Dash::Commands::App::BOOT_STATE_SEPARATOR
  MARKER = Dash::Commands::App::WORKER_CONTAINER_MARKER
  KIB = 1024
  GIB_KB = 1024 * 1024

  setup do
    Object.any_instance.stubs(:sleep)
    SSHKit::Backend::Abstract.any_instance.stubs(:capture_with_info).returns("123")
    stub_readiness_wait "no-healthcheck:running"
    stub_readiness_confirm "no-healthcheck:running"
    stub_run_capture
  end

  test "boot computes the count from the host's CPUs and memory when nothing runs" do
    stub_web_boot_state running: false, cpus: 8, total_gib: 16

    run_command("boot").tap do |output|
      assert_match "Booting web on 1.1.1.1 with 6 workers in WEB_CONCURRENCY (computed; 8 CPUs, 16.0 GiB, fit 6)", output
      assert_match %r{docker run --detach .* --env WEB_CONCURRENCY="6" .* dhh/app:latest}, output
    end
  end

  test "boot keeps the count dash scale workers recorded on the host" do
    stub_web_boot_state running: true, workers: 2, recorded: 3, cpus: 8, total_gib: 16

    run_command("boot").tap do |output|
      assert_match "(set by dash scale workers; 8 CPUs, 16.0 GiB, fit 6)", output
      assert_match '--env WEB_CONCURRENCY="3"', output
    end
  end

  test "boot sizes the host afresh when nothing was recorded, whatever runs now" do
    # A role adopting workers: whose container ran 2 from a WEB_CONCURRENCY now gone from env.
    stub_web_boot_state running: true, workers: 2, cpus: 8, total_gib: 16

    run_command("boot").tap do |output|
      assert_match "with 6 workers in WEB_CONCURRENCY (computed;", output
      assert_match '--env WEB_CONCURRENCY="6"', output
    end
  end

  test "boot clamps a recorded count to what the host fits" do
    stub_web_boot_state running: true, workers: 8, recorded: 8, cpus: 8, total_gib: 16

    assert_match '--env WEB_CONCURRENCY="6"', run_command("boot")
  end

  test "boot records the worker count on the host's timing entry" do
    stub_web_boot_state running: true, workers: 3, recorded: 3, cpus: 8, total_gib: 16

    run_command("boot")

    assert DASH.timings.lines.any? { |line| line.match?(/web 1\.1\.1\.1 .*\(healthy after \d+\.\ds, 3 workers\)\z/) }, DASH.timings.lines.inspect
  end

  test "boot refuses a host that cannot hold the new container, before docker run, and names the numbers" do
    Thread.report_on_exception = false
    stub_web_boot_state running: true, workers: 1, recorded: 1, cpus: 2, total_gib: 4, available_gib: 1

    error = assert_raises(SSHKit::Runner::ExecuteError) { run_command("boot", raise_errors: true) }

    assert_match "web on 1.1.1.1 needs 1.6 GiB for 1 container of 1 worker (700 MiB base + 1 × 900 MiB), " \
      "but 410 MiB is free: 1.0 GiB available less 15% headroom (614 MiB of 4.0 GiB). " \
      "Lower web's workers, free memory on 1.1.1.1, or set boot/memory_check: warn", error.message
  ensure
    Thread.report_on_exception = true
  end

  test "a refused host starts nothing" do
    Thread.report_on_exception = false
    stub_web_boot_state running: true, workers: 1, recorded: 1, cpus: 2, total_gib: 4, available_gib: 1

    output = run_command("boot", allow_execute_error: true)

    assert_no_match(/docker run/, output)
    assert_no_match(/xargs docker stop/, output)
  ensure
    Thread.report_on_exception = true
  end

  test "a primary refused by its preflight closes the barrier, so the other roles do not boot" do
    Thread.report_on_exception = false
    stub_web_boot_state running: true, workers: 1, recorded: 1, cpus: 2, total_gib: 4, available_gib: 1

    output = run_command("boot", host: nil, allow_execute_error: true)

    assert_match "First web container is unhealthy, not booting jobs on 1.1.1.2", output
    assert_match "First web container is unhealthy, not booting plain on 1.1.1.3", output
    assert_no_match(/docker run/, output)
  ensure
    Thread.report_on_exception = true
  end

  test "a role booting after the primary on the same host checks memory again once the primary is up" do
    Thread.report_on_exception = false
    meminfo = ->(available_gib) { "MemTotal: #{8 * GIB_KB} kB\nMemAvailable: #{available_gib * GIB_KB} kB" }
    state = ->(available_gib) { [ "", "", "", "", "", "0.1 0.1 0.1 1/1 1", "2", meminfo.(available_gib), "", "", "1.0 1.0" ].join("\n#{SEPARATOR}\n") }
    SSHKit::Backend::Abstract.any_instance.stubs(:capture_with_info)
      .with { |*args| args.join(" ").include?(SEPARATOR) && args.join(" ").include?("role=web") }.returns(state.(6))
    SSHKit::Backend::Abstract.any_instance.stubs(:capture_with_info)
      .with { |*args| args.join(" ").include?(SEPARATOR) && args.join(" ").include?("role=jobs") }.returns(state.(6))
    # Read again after the barrier: web's new container has taken the memory.
    SSHKit::Backend::Abstract.any_instance.stubs(:capture_with_info)
      .with { |*args| args.join(" ").start_with?("cat .dash/apps/app/workers/jobs") }.returns([ "", "", "0.1 0.1 0.1 1/1 1", "2", meminfo.(1), "", "", "1.0 1.0" ].join("\n#{SEPARATOR}\n"))

    error = assert_raises(SSHKit::Runner::ExecuteError) { run_command("boot", config: :with_workers_shared_host, raise_errors: true) }

    assert_match "jobs on 1.1.1.1 needs 1000 MiB for 1 container of 2 workers", error.message
    assert_match "is free: 1.0 GiB available", error.message
  ensure
    Thread.report_on_exception = true
  end

  test "a second memory reading that comes back empty keeps the first plan's count" do
    meminfo = "MemTotal: #{8 * GIB_KB} kB\nMemAvailable: #{6 * GIB_KB} kB"
    state = [ "", "", "", "", "", "0.1 0.1 0.1 1/1 1", "2", meminfo, "", "", "1.0 1.0" ].join("\n#{SEPARATOR}\n")
    SSHKit::Backend::Abstract.any_instance.stubs(:capture_with_info).with { |*args| args.join(" ").include?(SEPARATOR) }.returns(state)
    SSHKit::Backend::Abstract.any_instance.stubs(:capture_with_info)
      .with { |*args| args.join(" ").start_with?("cat .dash/apps/app/workers/jobs") }.returns("")

    run_command("boot", config: :with_workers_shared_host).tap do |output|
      assert_match "Could not read the memory of 1.1.1.1 again, so jobs's workers were checked against the first reading only", output
      assert_match '--env JOB_CONCURRENCY="2"', output
    end
  end

  test "a host whose CPUs cannot be read boots min workers, and says so" do
    stub_web_boot_state running: false, cpus: nil, total_gib: 16

    assert_match "Could not read the CPUs of 1.1.1.1, so web boots its min of 1 worker", run_command("boot")
  end

  test "boot/memory_check: warn boots anyway and says why" do
    stub_web_boot_state running: true, workers: 1, recorded: 1, cpus: 2, total_gib: 4, available_gib: 1

    run_command("boot", config: :with_workers_warn).tap do |output|
      assert_match "web on 1.1.1.1 needs 1.6 GiB", output
      assert_match "booting anyway (boot/memory_check: warn)", output
      assert_match '--env WEB_CONCURRENCY="1"', output
    end
  end

  test "an unreadable memory reading warns and boots" do
    stub_web_boot_state running: true, workers: 2, recorded: 2, cpus: nil, total_gib: nil

    run_command("boot").tap do |output|
      assert_match "Could not read the memory of 1.1.1.1, so web's workers were not checked against it", output
      assert_match '--env WEB_CONCURRENCY="2"', output
    end
  end

  test "a count set by hand in env wins, is not set twice, and is warned about" do
    stub_web_boot_state running: true, workers: 3, cpus: 8, total_gib: 16

    run_command("boot", config: :with_workers_hand_set).tap do |output|
      assert_match "WEB_CONCURRENCY is set in the env of web on 1.1.1.1, which wins over the count dash computes", output
      assert_match "(set in env;", output
      assert_equal 1, output.scan("WEB_CONCURRENCY=").size, output
      assert_match '--env WEB_CONCURRENCY="5"', output
    end
  end

  test "the worker state comes back in the boot's one round trip" do
    stub_web_boot_state running: true, workers: 3, cpus: 8, total_gib: 16

    captures = recorded_captures { run_command("boot") }
    state = captures.find { |capture| capture.include?(SEPARATOR) }

    assert_match "docker top \"$name\" -o pid,args", state
    assert_match "/proc/meminfo", state
  end

  test "a rollout target runs the recorded worker count" do
    SSHKit::Backend::Abstract.any_instance.stubs(:capture_with_info)
      .with { |*args| args.join(" ").include?("-latest$'") && args.last == { raise_on_non_zero_exit: false } }
      .returns("")
    SSHKit::Backend::Abstract.any_instance.stubs(:capture_with_info)
      .with { |*args| args.join(" ").include?("docker top \"$name\"") }
      .returns("2\n#{SEPARATOR}\n#{MARKER} app-web-123\nPID COMMAND\n1 puma\n2 puma: cluster worker 0\n3 puma: cluster worker 1\n#{SEPARATOR}\n\n#{SEPARATOR}\n8\n#{SEPARATOR}\nMemTotal: #{16 * GIB_KB} kB\nMemAvailable: #{12 * GIB_KB} kB\n#{SEPARATOR}\n\n#{SEPARATOR}\n\n#{SEPARATOR}\n1.0")

    stdouted { Dash::Cli::App.start([ "rollout", "deploy", "-c", "test/fixtures/deploy_with_workers.yml", "--hosts", "1.1.1.1" ]) }.tap do |output|
      assert_match "Booting the web rollout target on 1.1.1.1 with 2 workers in WEB_CONCURRENCY (set by dash scale workers;", output
      assert_match '--env WEB_CONCURRENCY="2"', output
    end
  end

  test "a rollout target without a recorded count is sized like a deploy of the role" do
    SSHKit::Backend::Abstract.any_instance.stubs(:capture_with_info)
      .with { |*args| args.join(" ").include?("-latest$'") && args.last == { raise_on_non_zero_exit: false } }
      .returns("")
    SSHKit::Backend::Abstract.any_instance.stubs(:capture_with_info)
      .with { |*args| args.join(" ").include?("docker top \"$name\"") }
      .returns("\n#{SEPARATOR}\n#{MARKER} app-web-123\nPID COMMAND\n1 puma\n2 puma: cluster worker 0\n#{SEPARATOR}\n\n#{SEPARATOR}\n8\n#{SEPARATOR}\nMemTotal: #{16 * GIB_KB} kB\nMemAvailable: #{12 * GIB_KB} kB\n#{SEPARATOR}\n\n#{SEPARATOR}\n\n#{SEPARATOR}\n1.0")

    stdouted { Dash::Cli::App.start([ "rollout", "deploy", "-c", "test/fixtures/deploy_with_workers.yml", "--hosts", "1.1.1.1" ]) }.tap do |output|
      # The old and new containers side by side are the overlap fit already counts.
      assert_match "with 6 workers in WEB_CONCURRENCY (computed; 8 CPUs, 16.0 GiB, fit 6)", output
    end
  end

  test "with boot_memory a rollout target is sized for both versions at memory, since neither leaves" do
    SSHKit::Backend::Abstract.any_instance.stubs(:capture_with_info)
      .with { |*args| args.join(" ").include?("-latest$'") && args.last == { raise_on_non_zero_exit: false } }
      .returns("")
    SSHKit::Backend::Abstract.any_instance.stubs(:capture_with_info)
      .with { |*args| args.join(" ").include?("docker top \"$name\"") }
      .returns("\n#{SEPARATOR}\n#{MARKER} app-web-123\nPID COMMAND\n1 puma\n2 puma: cluster worker 0\n#{SEPARATOR}\n\n#{SEPARATOR}\n4\n#{SEPARATOR}\nMemTotal: #{8000 * 1024} kB\nMemAvailable: #{4775 * 1024} kB\n#{SEPARATOR}\n\n#{SEPARATOR}\n\n#{SEPARATOR}\n1.0")

    stdouted { Dash::Cli::App.start([ "rollout", "deploy", "-c", "test/fixtures/deploy_with_boot_memory.yml", "--hosts", "1.1.1.1" ]) }.tap do |output|
      # A deploy fits 3 (one container at the cap beside a fresh one); a rollout target stays.
      assert_match "with 2 workers in WEB_CONCURRENCY (computed; 4 CPUs, 7.8 GiB, fit 2)", output
      assert_match '--env WEB_CONCURRENCY="2"', output
    end
  end

  test "a role without workers boots exactly as before" do
    SSHKit::Backend::Abstract.any_instance.stubs(:capture_with_info)
      .with { |*args| args.join(" ").include?(SEPARATOR) }
      .returns("\n#{SEPARATOR}\n123\n#{SEPARATOR}\napp-plain-123\n")

    captures = recorded_captures do
      run_command("boot", host: "1.1.1.3").tap do |output|
        assert_no_match(/CONCURRENCY/, output)
        assert_no_match(/workers in/, output)
      end
    end

    state = captures.find { |capture| capture.include?(SEPARATOR) }
    assert_no_match(/docker top/, state)
    assert_no_match(/meminfo/, state)
  end

  private
    def run_command(*command, config: :with_workers, host: "1.1.1.1", allow_execute_error: false, raise_errors: false)
      stdouted do
        Dash::Cli::App.start([ *command, "-c", "test/fixtures/deploy_#{config}.yml", *([ "--hosts", host ] if host) ])
      rescue SSHKit::Runner::ExecuteError => e
        raise e if raise_errors || !allow_execute_error
      end
    end

    # web's boot state: slot 1's clash and running version, the running containers, then
    # the recorded count, each container's processes and the host's stats - Commands::App#boot_states for a role with
    # workers and no replicas.
    def stub_web_boot_state(running:, cpus:, total_gib:, workers: 0, recorded: nil, available_gib: total_gib)
      names = running ? "app-web-123" : ""
      processes = running ? "#{MARKER} app-web-123\nPID COMMAND\n1 puma 7.2.4 (tcp://0.0.0.0:3000) [app]\n#{(1..workers).map { |n| "#{n + 1} puma: cluster worker #{n}: 1 [app]" }.join("\n")}" : ""
      meminfo = total_gib ? "MemTotal: #{total_gib * GIB_KB} kB\nMemAvailable: #{available_gib * GIB_KB} kB" : ""
      stats = [ "0.10 0.10 0.10 1/100 1000", cpus.to_s, meminfo, "", "", "100.0 200.0" ]
      segments = [ "", running ? "123" : "", names, recorded.to_s, processes, *stats ]

      SSHKit::Backend::Abstract.any_instance.stubs(:capture_with_info)
        .with { |*args| args.join(" ").include?(SEPARATOR) }
        .returns(segments.join("\n#{SEPARATOR}\n"))
    end
end
