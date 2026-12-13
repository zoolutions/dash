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
      assert_equal 2, signals_sent(output, "TTIN", "app-web-123"), output
      assert_no_match(/docker kill/, output)
      assert_no_match(/TTOU/, output)
      assert_no_match(/docker run/, output)
      assert_match "app-web-123 on 1.1.1.1: 2 → 4 workers", output
      assert_match "web now runs 4 workers per container on 1 host", output
    end
  end

  test "with dash-puma, workers signals the difference from Puma's target, not from the processes still running" do
    stub_running "1.1.1.1" => [ "app-web-123" ]
    stub_processes "1.1.1.1", { "app-web-123" => 4 }, puma: { "app-web-123" => [ 3, 3 ] }
    stub_wait "app-web-123", reached: 4

    run_command("workers", "web", "4").tap do |output|
      assert_equal 1, signals_sent(output, "TTIN", "app-web-123"), "a worker shutting down is a process, not one of Puma's: #{output}"
      assert_match "app-web-123 on 1.1.1.1: 3 → 4 workers", output
    end
  end

  test "with dash-puma, a container already targeting the count sends nothing and waits for its booting worker" do
    stub_running "1.1.1.1" => [ "app-web-123" ]
    stub_processes "1.1.1.1", { "app-web-123" => 3 }, puma: { "app-web-123" => [ 2, 3 ] }
    stub_wait "app-web-123", reached: 2, target: 3
    stub_web_boot_state

    run_command("workers", "web", "3").tap do |output|
      assert_equal 0, signals_sent(output, "TTIN", "app-web-123"), output
      assert_equal 0, signals_sent(output, "TTOU", "app-web-123"), output
      assert_match "app-web-123 on 1.1.1.1 has 2 of 3 workers booted 30s later\n", output
    end
  end

  test "with dash-puma, a zero target beside booted workers is still countable and signalled up" do
    stub_running "1.1.1.1" => [ "app-web-123" ]
    stub_processes "1.1.1.1", { "app-web-123" => 2 }, puma: { "app-web-123" => [ 2, 0 ] }
    stub_wait "app-web-123", reached: 2

    run_command("workers", "web", "2").tap do |output|
      assert_equal 2, signals_sent(output, "TTIN", "app-web-123"), output
      assert_no_match "cannot be counted", output
    end
  end

  test "workers signals down once per surplus worker" do
    stub_running "1.1.1.1" => [ "app-web-123" ]
    stub_processes "1.1.1.1", { "app-web-123" => 3 }
    stub_wait "app-web-123", reached: 1

    run_command("workers", "web", "1").tap do |output|
      assert_equal 2, signals_sent(output, "TTOU", "app-web-123"), output
      assert_no_match(/docker kill/, output)
      assert_no_match(/TTIN/, output)
    end
  end

  test "workers sends nothing to a container already at the count" do
    stub_running "1.1.1.1" => [ "app-web-123" ]
    stub_processes "1.1.1.1", { "app-web-123" => 3 }

    run_command("workers", "web", "3").tap do |output|
      assert_no_match(/docker kill|docker exec app-web/, output)
      assert_no_match(/docker run/, output)
      assert_match "web now runs 3 workers per container", output
    end
  end

  test "workers counts the live workers again right before it signals, after the pre-hook" do
    stub_running "1.1.1.1" => [ "app-web-123" ]
    stub_processes "1.1.1.1", { "app-web-123" => 2 }
    stub_wait "app-web-123", reached: 4
    events = []
    Dash::Cli::Scale.any_instance.stubs(:run_hook).with { |hook, **| events << hook; true }
    SSHKit::Backend::Abstract.any_instance.stubs(:capture_with_info)
      .with { |*args| events << :count if args.join(" ").include?("docker top \"$name\""); false }

    run_command("workers", "web", "4")

    assert_equal [ :count, "pre-scale-workers", :count, "post-scale-workers" ], events.grep_v(/connect/), events.inspect
  end

  test "workers asks only the hosts in scope what runs" do
    stub_running "1.1.1.1" => [ "app-web-123" ]
    stub_processes "1.1.1.1", { "app-web-123" => 3 }

    round_trips = recorded_commands_and_captures do
      stdouted { Dash::Cli::Scale.start([ "workers", "web", "3", "-c", "test/fixtures/deploy_with_workers_two_hosts.yml", "--hosts", "1.1.1.1" ]) }
    end

    assert_empty round_trips.select { |host, _| host == "1.1.1.4" }, round_trips.inspect
  end

  test "a host whose containers cannot be listed refuses before any hook" do
    stub_running "1.1.1.1" => [ "app-web-123" ]
    SSHKit::Backend::Abstract.any_instance.stubs(:capture_with_info)
      .with { |*args| args.join(" ").include?("docker top \"$name\"") }
      .returns([ "", "--unreadable--", "0.1 0.1 0.1 1/1 1", "4", "", "", "", "1.0 1.0" ].join("\n#{SEPARATOR}\n"))
    Dash::Cli::Scale.any_instance.stubs(:run_hook)
    Dash::Cli::Scale.any_instance.expects(:run_hook).with { |hook, **| hook == "pre-scale-workers" }.never

    error = assert_raises(Dash::Cli::BootError) { run_command("workers", "web", "3") }
    assert_equal "Could not list the containers of web on 1.1.1.1, so their workers cannot be counted", error.message
  end

  test "signals: false checks the re-booted containers fit before any hook" do
    stub_running "1.1.1.2" => [ "app-jobs-abc" ]
    Dash::Configuration::Role::Workers.any_instance.stubs(:memory).returns(900 * 1024**2)
    stub_processes "1.1.1.2", { "app-jobs-abc" => 2 }, pattern: "job worker", total_gib: 4, available_gib: 1
    Dash::Cli::Scale.any_instance.stubs(:run_hook)
    Dash::Cli::Scale.any_instance.expects(:run_hook).with { |hook, **| hook == "pre-scale-workers" }.never

    error = assert_raises(Dash::Cli::BootError) { run_command("workers", "jobs", "2") }
    assert_match "jobs on 1.1.1.2 needs 1.8 GiB for 1 container of 2 workers", error.message
  end

  test "workers refuses a negative timeout" do
    error = assert_raises(ArgumentError) { run_command("workers", "web", "3", "--timeout", "-1") }
    assert_equal "--timeout must be 0 or more seconds, not -1", error.message
  end

  test "workers auto refuses a role whose env sets the variable by hand" do
    error = assert_raises(ArgumentError) { run_command("workers", "web", "auto", config: :with_workers_hand_set) }
    assert_match "WEB_CONCURRENCY is set in the env of web on 1.1.1.1", error.message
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
      assert_no_match(/docker kill|docker exec app-web/, output)
      assert_match '--env WEB_CONCURRENCY="3"', output
    end
  end

  test "a signal that cannot be delivered has its host re-booted" do
    stub_running "1.1.1.1" => [ "app-web-123" ]
    stub_processes "1.1.1.1", { "app-web-123" => 2 }
    stub_web_boot_state
    SSHKit::Backend::Abstract.any_instance.stubs(:execute).with { |*args| !args.join(" ").include?("kill -s TTIN") }
    SSHKit::Backend::Abstract.any_instance.stubs(:execute)
      .with { |*args| args.join(" ").include?("kill -s TTIN") }
      .raises(SSHKit::Command::Failed.new("No such container: app-web-123"))

    run_command("workers", "web", "3").tap do |output|
      assert_match "Could not send TTIN to app-web-123 on 1.1.1.1: No such container: app-web-123\n", output
      assert_no_match "set workers/master: pid1", output
      assert_match '--env WEB_CONCURRENCY="3"', output
    end
  end

  {
    "docker" => "OCI runtime exec failed: exec failed: unable to start container process: exec: \"sh\": executable file not found in $PATH: unknown",
    "crun" => "OCI runtime exec failed: exec failed: executable file `sh` not found in $PATH: No such file or directory: OCI runtime attempted to invoke a command that was not found"
  }.each do |runtime, message|
    test "an image without sh is pointed at master: pid1 (#{runtime})" do
      stub_running "1.1.1.1" => [ "app-web-123" ]
      stub_processes "1.1.1.1", { "app-web-123" => 2 }
      stub_web_boot_state
      SSHKit::Backend::Abstract.any_instance.stubs(:execute).with { |*args| !args.join(" ").include?("kill -s TTIN") }
      SSHKit::Backend::Abstract.any_instance.stubs(:execute)
        .with { |*args| args.join(" ").include?("kill -s TTIN") }
        .raises(SSHKit::Command::Failed.new(message))

      run_command("workers", "web", "3").tap do |output|
        assert_match "#{message}; the image has no sh, so set workers/master: pid1", output
        assert_match '--env WEB_CONCURRENCY="3"', output
      end
    end
  end

  test "signals: false re-boots every replica at the running version without signalling" do
    stub_running "1.1.1.2" => [ "app-jobs-abc", "app-jobs.2-abc" ]
    SSHKit::Backend::Abstract.any_instance.stubs(:capture_with_info)
      .with { |*args| args.join(" ").include?(SEPARATOR) }
      .returns([ "c1", "abc", "app-jobs-abc\napp-jobs.2-abc", "c2", "", "", "", "4", "", "", "", "" ].join("\n#{SEPARATOR}\n"))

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

  test "workers records the count on each host it changed, for the next deploy" do
    stub_running "1.1.1.1" => [ "app-web-123" ]
    stub_processes "1.1.1.1", { "app-web-123" => 2 }
    stub_wait "app-web-123", reached: 4

    assert_match "mkdir -p .dash/apps/app/workers && echo 4 > .dash/apps/app/workers/web", run_command("workers", "web", "4")
  end

  test "a host re-booted with the count records it too" do
    stub_running "1.1.1.1" => [ "app-web-123" ]
    stub_processes "1.1.1.1", { "app-web-123" => 0 }
    stub_web_boot_state

    run_command("workers", "web", "3").tap do |output|
      assert_match '--env WEB_CONCURRENCY="3"', output
      assert_match "echo 3 > .dash/apps/app/workers/web", output
      # Recorded once the new container is up, before the old one stops.
      assert_operator output.index("echo 3 > .dash/apps/app/workers/web"), :<, output.index("docker stop"), output
    end
  end

  test "a record that cannot be written warns, and the old container still stops" do
    stub_running "1.1.1.1" => [ "app-web-123" ]
    stub_processes "1.1.1.1", { "app-web-123" => 0 }
    stub_web_boot_state
    SSHKit::Backend::Abstract.any_instance.stubs(:execute).with { |*args| !args.join(" ").include?("workers/web") }
    SSHKit::Backend::Abstract.any_instance.stubs(:execute)
      .with { |*args| args.join(" ").include?("echo 3 > .dash/apps/app/workers/web") }
      .raises(SSHKit::Command::Failed.new("No space left on device"))
    SSHKit::Backend::Abstract.any_instance.expects(:execute).with(:rm, "-f", ".dash/apps/app/workers/web")
    stopped = []
    SSHKit::Backend::Abstract.any_instance.stubs(:execute).with { |*args| stopped << args.join(" ") if args.join(" ").include?("docker stop"); false }

    output = run_command("workers", "web", "3")

    assert_match "Could not record 3 workers for web on 1.1.1.1 (No space left on device), so the next deploy sizes it afresh", output
    assert stopped.any?, "the old container was not stopped"
  end

  test "a signalled host whose record cannot be written warns, and the post hook still runs" do
    stub_running "1.1.1.1" => [ "app-web-123" ]
    stub_processes "1.1.1.1", { "app-web-123" => 2 }
    stub_wait "app-web-123", reached: 4
    SSHKit::Backend::Abstract.any_instance.stubs(:execute).with { |*args| !args.join(" ").include?("workers/web") }
    SSHKit::Backend::Abstract.any_instance.stubs(:execute)
      .with { |*args| args.join(" ").include?("echo 4 > .dash/apps/app/workers/web") }
      .raises(SSHKit::Command::Failed.new("No space left on device"))
    SSHKit::Backend::Abstract.any_instance.expects(:execute).with(:rm, "-f", ".dash/apps/app/workers/web")
    Dash::Cli::Scale.any_instance.stubs(:run_hook)
    Dash::Cli::Scale.any_instance.expects(:run_hook).with("post-scale-workers", role: "web", hosts: "1.1.1.1", workers: "4")

    output = run_command("workers", "web", "4")

    assert_match "Could not record 4 workers for web on 1.1.1.1 (No space left on device), so the next deploy sizes it afresh", output
    assert_no_match "docker run --detach", output
  end

  test "a record that can be neither written nor removed says the earlier one stays" do
    stub_running "1.1.1.1" => [ "app-web-123" ]
    stub_processes "1.1.1.1", { "app-web-123" => 2 }, recorded: 2
    stub_wait "app-web-123", reached: 4
    SSHKit::Backend::Abstract.any_instance.stubs(:execute).with { |*args| !args.join(" ").include?("workers/web") }
    SSHKit::Backend::Abstract.any_instance.stubs(:execute)
      .with { |*args| args.join(" ").include?("workers/web") }
      .raises(SSHKit::Command::Failed.new("Permission denied"))

    assert_match "Could not record 4 workers for web on 1.1.1.1 (Permission denied), nor remove the count recorded before, so the next deploy may boot that one",
      run_command("workers", "web", "4")
  end

  test "a host that did not reach the count records nothing before its re-boot" do
    stub_running "1.1.1.1" => [ "app-web-123" ]
    stub_processes "1.1.1.1", { "app-web-123" => 2 }
    stub_wait "app-web-123", reached: 2
    stub_web_boot_state

    output = run_command("workers", "web", "4")
    assert_operator output.index("echo 4 > .dash/apps/app/workers/web"), :>, output.index("docker run --detach")
  end

  test "workers auto forgets the recorded count, so the next deploy sizes each host afresh" do
    run_command("workers", "web", "auto").tap do |output|
      assert_match "rm -f .dash/apps/app/workers/web", output
      assert_no_match(/docker kill|docker exec app-web|docker run/, output)
      assert_match "web's next deploy sizes the workers of 1.1.1.1 from its CPUs and memory", output
    end
  end

  test "workers refuses a role whose env sets the variable by hand, before anything runs" do
    Dash::Cli::Scale.any_instance.expects(:run_hook).never

    error = assert_raises(ArgumentError) { run_command("workers", "web", "3", config: :with_workers_hand_set) }
    assert_equal "WEB_CONCURRENCY is set in the env of web on 1.1.1.1, which wins over dash scale workers: remove it from env first", error.message
  end

  test "workers refuses a hand-set secret on a role that re-boots too" do
    Dash::Configuration::Role.any_instance.stubs(:hand_set_workers).returns(:secret)

    error = assert_raises(ArgumentError) { run_command("workers", "jobs", "2") }
    assert_match "JOB_CONCURRENCY is set in the env of jobs on 1.1.1.2", error.message
  end

  test "more workers than the host has free refuse before any signal or hook" do
    stub_running "1.1.1.1" => [ "app-web-123" ]
    stub_processes "1.1.1.1", { "app-web-123" => 2 }, total_gib: 4, available_gib: 2
    Dash::Cli::Scale.any_instance.stubs(:run_hook)
    Dash::Cli::Scale.any_instance.expects(:run_hook).with { |hook, **| hook == "pre-scale-workers" }.never

    error = assert_raises(Dash::Cli::BootError) { run_command("workers", "web", "4") }
    assert_equal "web on 1.1.1.1 needs 1.8 GiB for 2 more workers (2 × 900 MiB), but 1.4 GiB is free: " \
      "2.0 GiB available less 15% headroom (614 MiB of 4.0 GiB). Lower the count, free memory on 1.1.1.1, or set boot/memory_check: warn", error.message
  end

  test "the memory check counts the workers the signals add from Puma's target, as the signals do" do
    stub_running "1.1.1.1" => [ "app-web-123" ]
    stub_processes "1.1.1.1", { "app-web-123" => 3 }, total_gib: 4, available_gib: 2, puma: { "app-web-123" => [ 1, 2 ] }

    error = assert_raises(Dash::Cli::BootError) { run_command("workers", "web", "4") }
    assert_match "needs 1.8 GiB for 2 more workers", error.message
  end

  test "fewer workers need no memory" do
    stub_running "1.1.1.1" => [ "app-web-123" ]
    stub_processes "1.1.1.1", { "app-web-123" => 3 }, total_gib: 4, available_gib: 0
    stub_wait "app-web-123", reached: 1

    assert_match "web now runs 1 worker per container", run_command("workers", "web", "1")
  end

  test "boot/memory_check: warn signals anyway" do
    stub_running "1.1.1.1" => [ "app-web-123" ]
    stub_processes "1.1.1.1", { "app-web-123" => 2 }, total_gib: 4, available_gib: 2
    stub_wait "app-web-123", reached: 4

    run_command("workers", "web", "4", config: :with_workers_warn).tap do |output|
      assert_match "needs 1.8 GiB for 2 more workers", output
      assert_match "signalling anyway (boot/memory_check: warn)", output
      assert_equal 2, signals_sent(output, "TTIN")
      assert_no_match(/docker kill/, output)
    end
  end

  test "an auto master that ignores the signal is pointed at master: child for a supervisor it does not know" do
    stub_running "1.1.1.1" => [ "app-web-123" ]
    stub_processes "1.1.1.1", { "app-web-123" => 2 }
    stub_wait "app-web-123", reached: 2
    stub_web_boot_state

    assert_match "if the app server is the direct child of a PID 1 other than thrust, thruster, tini, dumb-init or docker-init, set workers/master: child", run_command("workers", "web", "4")
  end

  test "a PID 1 master is signalled with docker kill, and one that ignores the signal is pointed at master: auto" do
    Dash::Configuration::Role::Workers.any_instance.stubs(:master).returns("pid1")
    stub_running "1.1.1.1" => [ "app-web-123" ]
    stub_processes "1.1.1.1", { "app-web-123" => 2 }
    stub_wait "app-web-123", reached: 2
    stub_web_boot_state

    run_command("workers", "web", "4").tap do |output|
      assert_equal 2, output.scan("docker kill --signal=TTIN app-web-123").size, output
      assert_no_match(/docker exec app-web/, output)
      assert_match "if PID 1 is a supervisor (the image's CMD runs Thruster or tini), set workers/master: auto", output
    end
  end

  test "with dash-puma, a TTOU Puma did not take is named by its unmoved target and gets the hint" do
    stub_running "1.1.1.1" => [ "app-web-123" ]
    stub_processes "1.1.1.1", { "app-web-123" => 4 }, puma: { "app-web-123" => [ 4, 4 ] }
    stub_wait "app-web-123", reached: 3, target: 4
    stub_web_boot_state

    run_command("workers", "web", "3").tap do |output|
      assert_match "app-web-123 on 1.1.1.1 has 3 workers booted and Puma targets 4 30s after 1 TTOU, not 3", output
      assert_match "set workers/master: child", output
      assert_no_match "3 → 3", output
    end
  end

  test "with dash-puma, a TTIN Puma took whose workers are still booting gets no supervisor hint" do
    stub_running "1.1.1.1" => [ "app-web-123" ]
    stub_processes "1.1.1.1", { "app-web-123" => 2 }, puma: { "app-web-123" => [ 2, 2 ] }
    stub_wait "app-web-123", reached: 2, target: 4
    stub_web_boot_state

    run_command("workers", "web", "4").tap do |output|
      assert_match "app-web-123 on 1.1.1.1 has 2 of 4 workers booted 30s after 2 TTIN\n", output
      assert_no_match "set workers/master", output
    end
  end

  test "with dash-puma, a TTOU Puma took whose worker is still exiting says so" do
    stub_running "1.1.1.1" => [ "app-web-123" ]
    stub_processes "1.1.1.1", { "app-web-123" => 4 }, puma: { "app-web-123" => [ 4, 4 ] }
    stub_wait "app-web-123", reached: 4, target: 3
    stub_web_boot_state

    run_command("workers", "web", "3").tap do |output|
      assert_match "app-web-123 on 1.1.1.1 still has 4 workers while Puma targets 3 30s after 1 TTOU\n", output
      assert_no_match "set workers/master", output
    end
  end

  test "a child master that ignores the signal gets no hint" do
    Dash::Configuration::Role::Workers.any_instance.stubs(:master).returns("child")
    stub_running "1.1.1.1" => [ "app-web-123" ]
    stub_processes "1.1.1.1", { "app-web-123" => 2 }
    stub_wait "app-web-123", reached: 2
    stub_web_boot_state

    assert_no_match "set workers/master", run_command("workers", "web", "4")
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
    stub_processes "1.1.1.2", { "app-jobs-abc" => 3 }, pattern: "job worker", recorded: 3

    run_command("set", "jobs", "2").tap do |output|
      assert_match %r{--name app-jobs.2-abc .*--env JOB_CONCURRENCY="3" }, output
      assert_match "Scaling out jobs on 1.1.1.2 with 3 workers in JOB_CONCURRENCY (set by dash scale workers;", output
    end
  end

  test "the autoscaler's worker step signals a host to its count and records it" do
    stub_running "1.1.1.1" => [ "app-web-123" ]
    stub_processes "1.1.1.1", { "app-web-123" => 2 }
    stub_wait "app-web-123", reached: 3

    autoscale_workers("web", { "1.1.1.1" => 3 }).tap do |output|
      assert_equal 1, signals_sent(output, "TTIN", "app-web-123"), output
      assert_match %r{echo 3 > .*/workers/web}, output
      assert_match "web now runs 3 workers per container on 1.1.1.1", output
    end
  end

  test "the autoscaler's worker step takes each host to its own count, one pass per count, with the hooks per count" do
    stub_running "1.1.1.1" => [ "app-web-123" ], "1.1.1.4" => [ "app-web-123" ]
    stub_processes "1.1.1.1", { "app-web-123" => 2 }
    stub_processes "1.1.1.4", { "app-web-123" => 3 }
    SSHKit::Backend::Abstract.any_instance.stubs(:capture_with_info)
      .with { |*args| args.join(" ").include?("docker top app-web-123 -o pid,args") }
      .returns("3\n").then.returns("4\n")
    hooks = []
    Dash::Cli::Scale.any_instance.stubs(:run_hook).with { |hook, **details| hooks << [ hook, details[:hosts], details[:workers] ] if hook.include?("workers"); true }

    autoscale_workers("web", { "1.1.1.1" => 3, "1.1.1.4" => 4 }, config: :with_workers_two_hosts).tap do |output|
      assert_match "web now runs 3 workers per container on 1.1.1.1", output
      assert_match "web now runs 4 workers per container on 1.1.1.4", output
      assert_match %r{echo 3 > .*/workers/web on 1\.1\.1\.1}, output
      assert_match %r{echo 4 > .*/workers/web on 1\.1\.1\.4}, output
    end
    assert_equal [ [ "pre-scale-workers", "1.1.1.1", "3" ], [ "post-scale-workers", "1.1.1.1", "3" ],
      [ "pre-scale-workers", "1.1.1.4", "4" ], [ "post-scale-workers", "1.1.1.4", "4" ] ], hooks
  end

  test "the autoscaler's worker step back at base removes the record instead" do
    stub_running "1.1.1.1" => [ "app-web-123" ]
    stub_processes "1.1.1.1", { "app-web-123" => 3 }
    stub_wait "app-web-123", reached: 2

    autoscale_workers("web", { "1.1.1.1" => 2 }, forget: [ "1.1.1.1" ]).tap do |output|
      assert_equal 1, signals_sent(output, "TTOU", "app-web-123"), output
      assert_match %r{rm -f .*/workers/web}, output
      assert_no_match %r{echo 2 > .*/workers/web}, output
    end
  end

  test "the autoscaler's worker step never re-boots: a host that does not reach the count fails it, by name" do
    stub_running "1.1.1.1" => [ "app-web-123" ]
    stub_processes "1.1.1.1", { "app-web-123" => 2 }
    stub_wait "app-web-123", reached: 2
    Dash::Cli::Scale::WorkersReboot.any_instance.expects(:run).never
    error = nil

    output = autoscale_workers("web", { "1.1.1.1" => 3 }) { |raised| error = raised }

    assert_equal "web did not reach 3 workers per container on 1.1.1.1 by signal within 30s, and the autoscaler never re-boots for workers", error&.message
    # Workers that are slow to fork come up later; the count recorded before still holds
    # what ran, so a deploy meanwhile boots that, never the lower computed base.
    assert_no_match %r{rm -f .*/workers/web}, output
    assert_no_match %r{echo 3 > .*/workers/web}, output
  end

  test "an autoscaler step down that misses its count forgets the host's record: the slow worker still exits" do
    stub_running "1.1.1.1" => [ "app-web-123" ]
    stub_processes "1.1.1.1", { "app-web-123" => 4 }
    stub_wait "app-web-123", reached: 4
    error = nil

    output = autoscale_workers("web", { "1.1.1.1" => 3 }) { |raised| error = raised }

    assert_match "did not reach 3 workers", error&.message
    assert_match %r{rm -f .*/workers/web}, output
  end

  test "the autoscaler's worker step fails on a host that runs nothing of the role any more" do
    stub_running "1.1.1.1" => []

    error = assert_raises(Dash::Cli::BootError) { autoscale_workers("web", { "1.1.1.1" => 3 }) }
    assert_equal "Nothing of web runs on 1.1.1.1 any more, so its workers cannot change", error.message
  end

  test "the autoscaler's worker step refuses a role whose workers take no signals" do
    error = assert_raises(ArgumentError) { autoscale_workers("jobs", { "1.1.1.2" => 3 }) }
    assert_match "signals: false", error.message
  end

  test "status shows each replica's live workers and what a deploy would boot per host" do
    SSHKit::Backend::Abstract.any_instance.stubs(:capture_with_info)
      .with { |*args| args.join(" ").include?("{{.Names}}\\t{{.Status}}") }
      .returns("app-web-123\tUp 2 hours\n")
    stub_processes "1.1.1.1", { "app-web-123" => 3 }, recorded: 3

    run_command("status", "web").tap do |output|
      assert_match "123                  Up 2 hours  3 workers", output
      assert_match "WEB_CONCURRENCY: a deploy boots 3 (set by dash scale workers, computed 4, 4 CPUs)", output
    end

    json = JSON.parse(run_command("status", "web", "--json"))["roles"].first
    assert_equal 3, json["hosts"]["1.1.1.1"].first["workers"]
    assert_equal({ "target" => 3, "source" => "recorded", "recorded" => 3, "computed" => 4, "fit" => nil, "cpus" => 4, "memory_bytes" => nil, "growth_room" => nil }, json["workers"]["hosts"]["1.1.1.1"])
    assert_equal [ "WEB_CONCURRENCY", 1, 8 ], json["workers"].values_at("env", "min", "max")
  end

  test "status shows a replica's booted workers and threads from dash-puma, and nulls without it" do
    SSHKit::Backend::Abstract.any_instance.stubs(:capture_with_info)
      .with { |*args| args.join(" ").include?("{{.Names}}\\t{{.Status}}") }
      .returns("app-web-123\tUp 2 hours\n")
    serving = { index: 0, pid: 12, booted: true, shutting_down: false, busy_threads: 2, max_threads: 3, backlog: 1, pss_bytes: 300 * 1024**2 }
    booting = { index: 1, pid: 13, booted: false, shutting_down: false, pss_bytes: 410 * 1024**2 }
    stub_processes "1.1.1.1", { "app-web-123" => 3 }, puma: { "app-web-123" => [ 2, 3, [ serving, serving.merge(index: 2, pid: 14, busy_threads: 1), booting ] ] }

    assert_match "123                  Up 2 hours  2 workers (booted 2 of Puma's target 3, busy 3/6, backlog 2, pss max #{Dash::Utils.human_bytes(410 * 1024**2)})",
      run_command("status", "web")

    replica = JSON.parse(run_command("status", "web", "--json"))["roles"].first["hosts"]["1.1.1.1"].first
    assert_equal [ 2, 2, 3, 3, 6, 2, 410 * 1024**2 ], replica.values_at("workers", "booted", "target", "busy", "max", "backlog", "pss_max")

    stub_processes "1.1.1.1", { "app-web-123" => 3 }
    replica = JSON.parse(run_command("status", "web", "--json"))["roles"].first["hosts"]["1.1.1.1"].first
    assert_equal [ 3, nil, nil, nil, nil, nil ], replica.values_at("workers", "booted", "busy", "max", "backlog", "pss_max")
  end

  test "status names a count set by hand in env as such" do
    SSHKit::Backend::Abstract.any_instance.stubs(:capture_with_info)
      .with { |*args| args.join(" ").include?("{{.Names}}\\t{{.Status}}") }
      .returns("app-web-123\tUp 2 hours\n")
    stub_processes "1.1.1.1", { "app-web-123" => 5 }, recorded: 3

    assert_match "WEB_CONCURRENCY: a deploy boots 5 (set in env, computed 4, 4 CPUs)", run_command("status", "web", config: :with_workers_hand_set)
    assert_equal "env", JSON.parse(run_command("status", "web", "--json", config: :with_workers_hand_set))["roles"].first["workers"]["hosts"]["1.1.1.1"]["source"]
  end

  test "status keeps a counted zero apart from an unknown count, and sizes the host by the role's bounds" do
    SSHKit::Backend::Abstract.any_instance.stubs(:capture_with_info)
      .with { |*args| args.join(" ").include?("{{.Names}}\\t{{.Status}}") }
      .returns("app-web-123\tUp 2 hours\napp-web.2-123\tUp 2 hours\n")
    stub_processes "1.1.1.1", { "app-web-123" => 0 }, total_gib: 16

    json = JSON.parse(run_command("status", "web", "--json"))["roles"].first
    assert_equal [ 0, nil ], json["hosts"]["1.1.1.1"].map { |replica| replica["workers"] }
    # web runs one replica at most, so the surplus container does not halve its fit.
    assert_equal 4, json["workers"]["hosts"]["1.1.1.1"]["target"]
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
    # The worker signals the output shows going to `container` with `master: auto`, the default.
    def signals_sent(output, signal, container = '\\S+')
      output.scan(/docker exec #{container} sh -c '[^\n]*kill -s #{signal} \$t'/).size
    end

    # With a block, a Dash::Cli::BootError is handed to it and the output still comes back.
    def autoscale_workers(role_name, targets, forget: [], config: :with_workers)
      cli = Dash::Cli::Scale.new([], { "config_file" => "test/fixtures/deploy_#{config}.yml" }, invocations: { Dash::Cli::Scale => [ "workers" ] })
      stdouted do
        cli.autoscale_workers(DASH.config.role(role_name), targets, forget: forget)
      rescue Dash::Cli::BootError => e
        block_given? ? yield(e) : raise
      end
    end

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

    # A #worker_snapshot capture: the recorded count, each container's processes, the host's stats.
    # `puma` is { container => [ booted, target ] } of a fresh dash-puma file, after the marker.
    def stub_processes(host, counts, pattern: "cluster worker", recorded: nil, total_gib: nil, available_gib: total_gib, puma: {})
      output = counts.map do |name, count|
        "#{MARKER} #{name}\nPID COMMAND\n1 master\n#{(1..count).map { |n| "#{n + 1} #{pattern} #{n}" }.join("\n")}"
      end.join("\n")
      meminfo = total_gib ? "MemTotal: #{total_gib * GIB_KB} kB\nMemAvailable: #{available_gib * GIB_KB} kB" : ""
      files = puma.map do |name, (booted, target, workers)|
        "#{name}\t#{JSON.generate(schema: 1, at: "2026-12-12T10:00:00Z", mode: "cluster", workers_target: target, booted_workers: booted, workers: workers.to_a)}\n"
      end.join
      readings = "\n#{Dash::Commands::App::PUMA_STATS_MARKER}\n#{Time.utc(2026, 12, 12, 10).to_i + 1}\n#{files}" if puma.any?

      SSHKit::Backend::Abstract.any_instance.stubs(:capture_with_info)
        .with { |*args| SSHKit::Backend.current.host.to_s == host && args.join(" ").include?("docker top \"$name\"") }
        .returns([ recorded.to_s, output, "0.1 0.1 0.1 1/1 1", "4", meminfo, "", "", "1.0 1.0" ].join("\n#{SEPARATOR}\n") + readings.to_s)
    end

    # What the wait prints at its end: `<workers> <target>`, the target the workers without dash-puma.
    def stub_wait(container, reached:, target: reached)
      SSHKit::Backend::Abstract.any_instance.stubs(:capture_with_info)
        .with { |*args| args.join(" ").include?("docker top #{container} -o pid,args") }
        .returns("#{reached} #{target}\n")
    end

    # web's boot state when it re-boots at the version it runs: slot 1's container already
    # holds the version, so it clashes and is renamed out of the way.
    def stub_web_boot_state
      meminfo = "MemTotal: #{16 * GIB_KB} kB\nMemAvailable: #{12 * GIB_KB} kB"
      processes = "#{MARKER} app-web-123\nPID COMMAND\n1 puma\n2 cluster worker 0"
      segments = [ "c1", "123", "app-web-123", "", processes, "0.1 0.1 0.1 1/1 1", "8", meminfo, "", "", "1.0 1.0" ]

      SSHKit::Backend::Abstract.any_instance.stubs(:capture_with_info)
        .with { |*args| args.join(" ").include?(SEPARATOR) && args.join(" ").include?("'name=^app-web-123$'") }
        .returns(segments.join("\n#{SEPARATOR}\n"))
    end
end
