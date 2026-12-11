require_relative "cli_test_case"

class CliScaleWorkersTest < CliTestCase
  SEPARATOR = Dash::Commands::App::BOOT_STATE_SEPARATOR
  MARKER = Dash::Commands::App::WORKER_CONTAINER_MARKER
  GIB_KB = 1024 * 1024

  setup do
    Object.any_instance.stubs(:sleep)
    SSHKit::Backend::Abstract.any_instance.stubs(:capture_with_info).returns("123")
    stub_readiness_wait "no-healthcheck:running"
    stub_readiness_confirm "no-healthcheck:running"
    stub_run_capture
  end

  test "workers signals the master up once per missing worker, then waits for the count" do
    stub_running "1.1.1.1" => [ "app-web-123" ]
    stub_processes "1.1.1.1", { "app-web-123" => 2 }
    stub_wait "app-web-123", reached: 4

    run_command("workers", "web", "4").tap do |output|
      assert_equal 2, output.scan("docker kill --signal=TTIN app-web-123").size, output
      assert_no_match(/TTOU/, output)
      assert_no_match(/docker run/, output)
      assert_match "app-web-123 on 1.1.1.1: 2 → 4 workers", output
      assert_match "web now runs 4 workers per container on 1 host", output
    end
  end

  test "workers signals down once per surplus worker" do
    stub_running "1.1.1.1" => [ "app-web-123" ]
    stub_processes "1.1.1.1", { "app-web-123" => 3 }
    stub_wait "app-web-123", reached: 1

    run_command("workers", "web", "1").tap do |output|
      assert_equal 2, output.scan("docker kill --signal=TTOU app-web-123").size, output
      assert_no_match(/TTIN/, output)
    end
  end

  test "workers sends nothing to a container already at the count" do
    stub_running "1.1.1.1" => [ "app-web-123" ]
    stub_processes "1.1.1.1", { "app-web-123" => 3 }

    run_command("workers", "web", "3").tap do |output|
      assert_no_match(/docker kill/, output)
      assert_no_match(/docker run/, output)
      assert_match "web now runs 3 workers per container", output
    end
  end

  test "workers passes its timeout to the wait on the host" do
    stub_running "1.1.1.1" => [ "app-web-123" ]
    stub_processes "1.1.1.1", { "app-web-123" => 2 }
    stub_wait "app-web-123", reached: 3

    captures = recorded_captures { run_command("workers", "web", "3", "--timeout", "45") }

    assert captures.any? { |capture| capture.include?("docker top app-web-123") && capture.include?("-ge 45 ]") }, captures.inspect
  end

  test "a container that does not reach the count in time has its host re-booted with the count" do
    stub_running "1.1.1.1" => [ "app-web-123" ]
    stub_processes "1.1.1.1", { "app-web-123" => 2 }
    stub_wait "app-web-123", reached: 2
    stub_web_boot_state

    run_command("workers", "web", "4").tap do |output|
      assert_match "app-web-123 on 1.1.1.1 runs 2 workers 30s after 2 TTIN, not 4", output
      assert_match "Re-booting web on 1.1.1.1: it did not answer its signals", output
      assert_match %r{docker rename app-web-123 app-web-123_replaced_\h{16}}, output
      assert_match %r{docker run --detach .*--name app-web-123 .*--env WEB_CONCURRENCY="4" .*dhh/app:123}, output
      assert_match "(requested; 8 CPUs, 16.0 GiB, fit 6)", output
    end
  end

  test "a container whose workers cannot be counted has its host re-booted" do
    stub_running "1.1.1.1" => [ "app-web-123" ]
    stub_processes "1.1.1.1", { "app-web-123" => 0 }
    stub_web_boot_state

    run_command("workers", "web", "3").tap do |output|
      assert_match "No process of app-web-123 on 1.1.1.1 matches \"cluster worker\", so its workers cannot be counted", output
      assert_no_match(/docker kill/, output)
      assert_match '--env WEB_CONCURRENCY="3"', output
    end
  end

  test "a signal that cannot be delivered has its host re-booted" do
    stub_running "1.1.1.1" => [ "app-web-123" ]
    stub_processes "1.1.1.1", { "app-web-123" => 2 }
    stub_web_boot_state
    SSHKit::Backend::Abstract.any_instance.stubs(:execute).with { |*args| !args.join(" ").include?("docker kill --signal=TTIN") }
    SSHKit::Backend::Abstract.any_instance.stubs(:execute)
      .with { |*args| args.join(" ").include?("docker kill --signal=TTIN") }
      .raises(SSHKit::Command::Failed.new("No such container: app-web-123"))

    run_command("workers", "web", "3").tap do |output|
      assert_match "Could not send TTIN to app-web-123 on 1.1.1.1: No such container: app-web-123", output
      assert_match '--env WEB_CONCURRENCY="3"', output
    end
  end

  test "signals: false re-boots every replica at the running version without signalling" do
    stub_running "1.1.1.2" => [ "app-jobs-abc", "app-jobs.2-abc" ]
    SSHKit::Backend::Abstract.any_instance.stubs(:capture_with_info)
      .with { |*args| args.join(" ").include?(SEPARATOR) }
      .returns([ "c1", "abc", "app-jobs-abc\napp-jobs.2-abc", "c2", "", "", "4", "", "", "", "" ].join("\n#{SEPARATOR}\n"))

    run_command("workers", "jobs", "3").tap do |output|
      assert_match "Re-booting jobs on 1.1.1.2: signals: false", output
      assert_no_match(/docker kill/, output)
      assert_no_match(/docker exec/, output)
      assert_match %r{--name app-jobs-abc .*--env JOB_CONCURRENCY="3" .*dhh/app:abc bin/thrust bin/jobs}, output
      assert_match %r{--name app-jobs.2-abc .*--env JOB_CONCURRENCY="3" }, output
    end
  end

  test "workers runs its hooks with the role, the hosts and the count" do
    stub_running "1.1.1.1" => [ "app-web-123" ]
    stub_processes "1.1.1.1", { "app-web-123" => 3 }
    Dash::Cli::Scale.any_instance.stubs(:run_hook)
    Dash::Cli::Scale.any_instance.expects(:run_hook).with("pre-scale-workers", role: "web", hosts: "1.1.1.1", workers: "3")
    Dash::Cli::Scale.any_instance.expects(:run_hook).with("post-scale-workers", role: "web", hosts: "1.1.1.1", workers: "3")

    run_command("workers", "web", "3")
  end

  test "workers takes the deploy lock" do
    stub_running "1.1.1.1" => [ "app-web-123" ]
    stub_processes "1.1.1.1", { "app-web-123" => 3 }

    assert_match "Acquiring the deploy lock", run_command("workers", "web", "3")
  end

  test "workers refuses a count outside the bounds" do
    error = assert_raises(ArgumentError) { run_command("workers", "web", "9") }
    assert_equal "web runs 1 to 8 workers per container, not 9", error.message

    assert_raises(ArgumentError) { run_command("workers", "web", "0") }
  end

  test "workers refuses a role without a workers block" do
    error = assert_raises(ArgumentError) { run_command("workers", "plain", "2") }
    assert_match "plain has no workers: block", error.message
  end

  test "workers refuses a role with nothing running" do
    stub_running "1.1.1.1" => []

    error = assert_raises(Dash::Cli::BootError) { run_command("workers", "web", "2") }
    assert_match "Nothing of web runs on 1.1.1.1", error.message
  end

  test "a new replica from scale set runs as many workers as its siblings" do
    stub_running "1.1.1.2" => [ "app-jobs-abc" ]
    stub_processes "1.1.1.2", { "app-jobs-abc" => 3 }, pattern: "job worker"

    run_command("set", "jobs", "2").tap do |output|
      assert_match %r{--name app-jobs.2-abc .*--env JOB_CONCURRENCY="3" }, output
      assert_match "Scaling out jobs on 1.1.1.2 with 3 workers in JOB_CONCURRENCY (running 3;", output
    end
  end

  test "status shows each replica's live workers and what a deploy would boot per host" do
    SSHKit::Backend::Abstract.any_instance.stubs(:capture_with_info)
      .with { |*args| args.join(" ").include?("{{.Names}}\\t{{.Status}}") }
      .returns("app-web-123\tUp 2 hours\n")
    stub_processes "1.1.1.1", { "app-web-123" => 3 }

    run_command("status", "web").tap do |output|
      assert_match "123                  Up 2 hours  3 workers", output
      assert_match "WEB_CONCURRENCY: a deploy boots 3 (computed 4, 4 CPUs)", output
    end

    json = JSON.parse(run_command("status", "web", "--json"))["roles"].first
    assert_equal 3, json["hosts"]["1.1.1.1"].first["workers"]
    assert_equal({ "target" => 3, "computed" => 4, "fit" => nil, "cpus" => 4, "memory_bytes" => nil }, json["workers"]["hosts"]["1.1.1.1"])
    assert_equal [ "WEB_CONCURRENCY", 1, 8 ], json["workers"].values_at("env", "min", "max")
  end

  test "status of a role without workers has no workers in its shape" do
    SSHKit::Backend::Abstract.any_instance.stubs(:capture_with_info)
      .with { |*args| args.join(" ").include?("{{.Names}}\\t{{.Status}}") }
      .returns("app-plain-123\tUp 2 hours\n")

    json = JSON.parse(run_command("status", "plain", "--json"))["roles"].first
    assert_not json.key?("workers")
    assert_not json["hosts"]["1.1.1.3"].first.key?("workers")
  end

  private
    def run_command(*command, config: :with_workers)
      stdouted { Dash::Cli::Scale.start([ *command, "-c", "test/fixtures/deploy_#{config}.yml" ]) }
    end

    def stub_running(names_by_host)
      names_by_host.each do |host, names|
        SSHKit::Backend::Abstract.any_instance.stubs(:capture_with_info)
          .with { |*args| SSHKit::Backend.current.host.to_s == host && args.join(" ").include?("--format \"{{.Names}}\"") }
          .returns(names.join("\n") + "\n")
      end
    end

    # The #worker_processes capture (alone, or as a #worker_snapshot's first section).
    def stub_processes(host, counts, pattern: "cluster worker")
      output = counts.map do |name, count|
        "#{MARKER} #{name}\nPID COMMAND\n1 master\n#{(1..count).map { |n| "#{n + 1} #{pattern} #{n}" }.join("\n")}"
      end.join("\n")

      SSHKit::Backend::Abstract.any_instance.stubs(:capture_with_info)
        .with { |*args| SSHKit::Backend.current.host.to_s == host && args.join(" ").include?("docker top \"$name\"") }
        .returns(output + "\n#{SEPARATOR}\n0.1 0.1 0.1 1/1 1\n#{SEPARATOR}\n4\n#{SEPARATOR}\n\n#{SEPARATOR}\n\n#{SEPARATOR}\n\n#{SEPARATOR}\n1.0 1.0")
    end

    def stub_wait(container, reached:)
      SSHKit::Backend::Abstract.any_instance.stubs(:capture_with_info)
        .with { |*args| args.join(" ").include?("docker top #{container} -o pid,args") }
        .returns("#{reached}\n")
    end

    # web's boot state when it re-boots at the version it runs: slot 1's container already
    # holds the version, so it clashes and is renamed out of the way.
    def stub_web_boot_state
      meminfo = "MemTotal: #{16 * GIB_KB} kB\nMemAvailable: #{12 * GIB_KB} kB"
      processes = "#{MARKER} app-web-123\nPID COMMAND\n1 puma\n2 cluster worker 0"
      segments = [ "c1", "123", "app-web-123", processes, "0.1 0.1 0.1 1/1 1", "8", meminfo, "", "", "1.0 1.0" ]

      SSHKit::Backend::Abstract.any_instance.stubs(:capture_with_info)
        .with { |*args| args.join(" ").include?(SEPARATOR) && args.join(" ").include?("'name=^app-web-123$'") }
        .returns(segments.join("\n#{SEPARATOR}\n"))
    end
end
