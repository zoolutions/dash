require_relative "diagnostics_test_case"

class DiagnosticsDoctorWorkerChecksTest < DiagnosticsTestCase
  MARKER = Dash::Commands::App::WORKER_CONTAINER_MARKER
  SEPARATOR = Dash::Commands::Base::SECTION_SEPARATOR
  GIB_KB = 1024 * 1024

  setup do
    configure :deploy_with_workers
  end

  test "reports the count a deploy boots on each host of a role with workers" do
    stub_snapshot "1.1.1.1", workers: 3, cpus: 8, total_gib: 16, available_gib: 12
    stub_snapshot "1.1.1.2", workers: 0, cpus: 4, total_gib: nil

    assert_equal [
      [ "jobs 1.1.1.2", :ok, "a deploy boots 4 workers in JOB_CONCURRENCY (computed; 4 CPUs)" ],
      [ "web 1.1.1.1", :ok, "a deploy boots 3 workers in WEB_CONCURRENCY (set by dash scale workers; 8 CPUs, 16.0 GiB, fit 6)" ]
    ], results.sort
  end

  test "fails a host whose free memory would fail the deploy's preflight" do
    stub_snapshot "1.1.1.1", workers: 1, cpus: 2, total_gib: 4, available_gib: 1
    stub_snapshot "1.1.1.2", workers: 0, cpus: 4, total_gib: nil

    target, status, detail = results.find { |result| result.first.start_with?("web") }
    assert_equal [ "web 1.1.1.1", :fail ], [ target, status ]
    assert_match "a deploy now would fail its memory preflight: web on 1.1.1.1 needs 1.6 GiB", detail
  end

  test "warns where even min workers do not fit old and new containers" do
    stub_snapshot "1.1.1.1", workers: 1, cpus: 2, total_gib: 2, available_gib: 2
    stub_snapshot "1.1.1.2", workers: 0, cpus: 4, total_gib: nil

    target, status, detail = results.find { |result| result.first.start_with?("web") }
    assert_equal [ "web 1.1.1.1", :warn ], [ target, status ]
    assert_match "min 1 workers need 3.1 GiB with old and new containers side by side, more than the 1.7 GiB usable", detail
  end

  test "warns where the CPUs cannot be read and a deploy would boot min" do
    stub_snapshot "1.1.1.1", workers: 0, cpus: nil, total_gib: 16
    stub_snapshot "1.1.1.2", workers: 0, cpus: 4, total_gib: nil

    status, message = results.to_h { |target, *rest| [ target, rest ] }.fetch("web 1.1.1.1")
    assert_equal :warn, status
    assert_match "could not read the CPUs of 1.1.1.1, so a deploy boots web's min: 1 worker in WEB_CONCURRENCY (computed;", message
  end

  test "warns where the containers cannot be listed, rather than planning for none running" do
    stub_snapshot "1.1.1.1", workers: 0, cpus: 8, total_gib: 16, processes: Dash::Commands::App::ACTIVE_CONTAINERS_UNREADABLE
    stub_snapshot "1.1.1.2", workers: 0, cpus: 4, total_gib: nil

    assert_equal [ :warn, "could not list the containers of web on 1.1.1.1, so their workers cannot be counted" ],
      results.to_h { |target, *rest| [ target, rest ] }.fetch("web 1.1.1.1")
  end

  test "a host that cannot be read warns, never crashes the doctor" do
    SSHKit::Backend::Abstract.any_instance.stubs(:capture_with_info).raises(Errno::ECONNREFUSED)

    assert_equal [ :warn, :warn ], results.map { |result| result[1] }
    assert_match "could not read the workers (Errno::ECONNREFUSED", results.first[2]
  end

  test "is part of the doctor, titled Workers" do
    assert_equal "Workers", Dash::Diagnostics::Doctor::Result.new(:workers, "web 1.1.1.1", :ok, "").title
    Dash::Diagnostics::Doctor::WorkerChecks.any_instance.expects(:run).returns([])
    Dash::Diagnostics::Doctor.any_instance.stubs(:host_check_results).returns([])
    Dash::Diagnostics::Doctor.any_instance.stubs(:endpoint_check_results).returns([])
    Dash::Diagnostics::Doctor.any_instance.stubs(:pool_check_results).returns([])
    Dash::Diagnostics::Doctor.any_instance.stubs(:drift_check_results).returns([])
    Dash::Diagnostics::Doctor.new(registry: false).run
  end

  test "a role whose pool cannot be read warns, and the other roles are still checked" do
    jobs = DASH.config.role(:jobs)
    jobs.stubs(:hosts).raises(Dash::Autoscale::ProviderError, "provider down")
    Dash::Diagnostics::Doctor.stubs(:scoped_roles).returns([ jobs, DASH.config.role(:web) ])
    SSHKit::Backend::Abstract.any_instance.stubs(:capture_with_info).returns("")

    assert_equal [ "jobs", :warn, "could not list the hosts of jobs (provider down), so their workers were not counted" ], results.first
    assert_equal [ "web 1.1.1.1" ], results.drop(1).map(&:first)
  end

  private
    def results
      Dash::Diagnostics::Doctor::WorkerChecks.new.run.map { |result| [ result.target, result.status, result.detail ] }
    end

    def stub_snapshot(host, workers:, cpus:, total_gib:, available_gib: total_gib, recorded: workers.nonzero?, processes: nil)
      processes ||= workers.zero? ? "" : "#{MARKER} app-web-123\nPID COMMAND\n1 puma\n#{(1..workers).map { |n| "#{n + 1} cluster worker #{n}" }.join("\n")}"
      meminfo = total_gib ? "MemTotal: #{total_gib * GIB_KB} kB\nMemAvailable: #{available_gib * GIB_KB} kB" : ""

      stub_capture host, "docker top \"$name\"", [ recorded.to_s, processes, "0.1 0.1 0.1 1/1 1", cpus.to_s, meminfo, "", "", "1.0" ].join("\n#{SEPARATOR}\n")
    end
end
