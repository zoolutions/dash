require_relative "diagnostics_test_case"

class DiagnosticsDoctorPumaChecksTest < DiagnosticsTestCase
  CLOCK = 1797069602 # the `at` of every fixture, to the second

  setup do
    configure :deploy_with_workers
    Dash::Diagnostics::Doctor.stubs(:scoped_roles).returns([ DASH.config.role(:web) ])
  end

  test "warns when docker stop would kill Puma before its workers finish: worker_shutdown_timeout plus 5s" do
    stub_puma({ "app-web-999" => file(shutdown: 30) })

    assert_equal [ [ "web 1.1.1.1", :warn, "Puma may need 35s to finish in-flight requests (worker_shutdown_timeout 30s + 5s); " \
      "docker stop kills it after 10s (docker's default, no stop_timeout set): set stop_timeout to at least 35" ] ], results
  end

  test "a stop_timeout that covers the budget passes, and says what booted" do
    stub_puma({ "app-web-999" => file(shutdown: 25) })
    DASH.config.role(:web).stubs(:stop_timeout).returns(30)

    assert_equal [ [ "web 1.1.1.1", :ok, "dash-puma reports 3 of 3 workers booted in 1 container" ] ], results
  end

  test "a role without the proxy is stopped after drain_timeout" do
    stub_puma({ "app-web-999" => file(shutdown: 30) })
    DASH.config.role(:web).stubs(:running_proxy?).returns(false)

    assert_match "docker stop kills it after 30s (drain_timeout): set stop_timeout to at least 35", results.first.last
  end

  test "a proxied role without stop_timeout is judged by its options/stop-timeout" do
    stub_puma({ "app-web-999" => file(shutdown: 30) })
    DASH.config.role(:web).stubs(:docker_option_values).with("stop-timeout").returns([ 20 ])

    assert_match "docker stop kills it after 20s (options/stop-timeout): set stop_timeout to at least 35", results.first.last
  end

  test "single mode has no worker shutdown budget to check" do
    stub_puma({ "app-web-999" => file(mode: "single", shutdown: 30, pss: nil) })

    assert_equal :ok, results.first[1]
  end

  test "warns when a worker uses more memory than workers/memory budgets" do
    DASH.config.role(:web).stubs(:stop_timeout).returns(60)
    stub_puma({ "app-web-999" => file(pss: 1100 * 1024**2), "app-web.2-999" => file(pss: 800 * 1024**2) })

    assert_equal [ [ "web 1.1.1.1", :warn, "workers use up to 1.1 GiB (PSS), workers/memory says 900 MiB: the memory fit over-packs this host" ] ], results
  end

  test "a web role whose containers have no file gets a hint, not a warning" do
    stub_puma({ "app-web-999" => nil })

    assert_equal [ [ "web 1.1.1.1", :ok, "no container runs dash-puma: install dash-puma for worker state and queue time" ] ], results
  end

  test "a role without the proxy and without the file says nothing" do
    Dash::Diagnostics::Doctor.stubs(:scoped_roles).returns([ DASH.config.role(:jobs) ])
    stub_puma({ "app-jobs-999" => nil }, host: "1.1.1.2")

    assert_empty results
  end

  test "a stale file or one of another schema warns" do
    DASH.config.role(:web).stubs(:stop_timeout).returns(60)
    stub_puma({ "app-web-999" => file, "app-web.2-999" => "{\"schema\":2}" }, clock: CLOCK + 100)

    assert_equal [ [ "web 1.1.1.1", :warn, "app-web-999: its dash-puma stats file is 100s old, so Puma's reporter is not writing it" ],
      [ "web 1.1.1.1", :warn, "app-web.2-999: the dash-puma stats file is schema 2, this dash reads schema 1: upgrade dash" ] ], results
  end

  test "a container without a file beside one with a fresh file warns; the checks run on the fresh one" do
    DASH.config.role(:web).stubs(:stop_timeout).returns(60)
    stub_puma({ "app-web-999" => file, "app-web.2-999" => nil })

    assert_equal [ [ "web 1.1.1.1", :warn, "app-web.2-999: no dash-puma stats file while its siblings have one, so these checks leave it out" ],
      [ "web 1.1.1.1", :ok, "dash-puma reports 3 of 3 workers booted in 1 container" ] ], results
  end

  test "a file dated ahead of the host's clock warns as such" do
    DASH.config.role(:web).stubs(:stop_timeout).returns(60)
    stub_puma({ "app-web-999" => file }, clock: CLOCK - 5)

    assert_equal [ [ "web 1.1.1.1", :warn, "app-web-999: its dash-puma stats file is dated ahead of the host's clock, so its age cannot be told" ] ], results
  end

  test "containers that cannot be listed warn; a host running nothing says nothing" do
    stub_puma nil
    assert_equal [ :warn ], results.map { |result| result[1] }

    stub_puma({})
    assert_empty results
  end

  test "a host that cannot be read warns, never crashes the doctor" do
    SSHKit::Backend::Abstract.any_instance.stubs(:capture_with_info).raises(Errno::ECONNREFUSED)

    assert_match "could not read the dash-puma stats (Errno::ECONNREFUSED", results.first.last
  end

  test "a role whose pool cannot be read warns, and the other roles are still checked" do
    jobs = DASH.config.role(:jobs)
    jobs.stubs(:hosts).raises(Dash::Autoscale::ProviderError, "provider down")
    Dash::Diagnostics::Doctor.stubs(:scoped_roles).returns([ jobs, DASH.config.role(:web) ])
    DASH.config.role(:web).stubs(:stop_timeout).returns(60)
    stub_puma({ "app-web-999" => file })

    assert_equal [ [ "jobs", :warn, "could not list the hosts of jobs (provider down), so their dash-puma stats were not read" ],
      [ "web 1.1.1.1", :ok, "dash-puma reports 3 of 3 workers booted in 1 container" ] ], results
  end

  test "is part of the doctor, titled Puma" do
    assert_equal "Puma", Dash::Diagnostics::Doctor::Result.new(:puma, "web 1.1.1.1", :ok, "").title
    Dash::Diagnostics::Doctor::PumaChecks.any_instance.expects(:run).returns([])
    Dash::Diagnostics::Doctor.any_instance.stubs(:host_check_results).returns([])
    Dash::Diagnostics::Doctor.any_instance.stubs(:endpoint_check_results).returns([])
    Dash::Diagnostics::Doctor.any_instance.stubs(:pool_check_results).returns([])
    Dash::Diagnostics::Doctor.any_instance.stubs(:worker_check_results).returns([])
    Dash::Diagnostics::Doctor.any_instance.stubs(:drift_check_results).returns([])
    Dash::Diagnostics::Doctor.new(registry: false).run
  end

  private
    def results
      Dash::Diagnostics::Doctor::PumaChecks.new.run.map { |result| [ result.target, result.status, result.detail ] }
    end

    def file(shutdown: 30, mode: "cluster", pss: 300 * 1024**2)
      worker = { index: 0, pid: 12, phase: 0, booted: true, shutting_down: false, busy_threads: 1, max_threads: 3, pss_bytes: pss }.compact
      JSON.generate(schema: 1, at: Time.at(CLOCK).utc.iso8601, mode: mode, workers_target: 3, booted_workers: 3,
        shutdown: { worker_shutdown_timeout: shutdown, force_shutdown_after: nil }, workers: [ worker ])
    end

    # { container => file content or nil }, or nil for a docker ps that failed.
    def stub_puma(files, host: "1.1.1.1", clock: CLOCK)
      lines = files.nil? ? "--unreadable--\n" : files.map { |name, json| "#{name}\t#{json}\n" }.join
      stub_capture host, "cat /tmp/dash-puma/stats.json", "#{clock}\n#{lines}"
    end
end
