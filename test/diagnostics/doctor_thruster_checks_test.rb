require_relative "diagnostics_test_case"

class DiagnosticsDoctorThrusterChecksTest < DiagnosticsTestCase
  setup do
    configure :deploy_with_workers
    Dash::Diagnostics::Doctor.stubs(:scoped_roles).returns([ web ])
  end

  test "warns when Thruster is PID 1 of a role with workers: its signals go through master: auto" do
    web.proxy.stubs(:app_port).returns(80)
    stub_probe "app-web-999\tthrust\n"

    assert_equal [ [ "web 1.1.1.1", :warn, "Thruster wraps web: worker signals go through `master: auto`; see Serving without Thruster" ] ], results
  end

  test "names the binary as Thruster's gem installs it too" do
    web.proxy.stubs(:app_port).returns(80)
    stub_probe "app-web-999\tthruster\n"

    assert_match "Thruster wraps web", results.first.last
  end

  test "master: child and master: pid1 get their own advice" do
    web.proxy.stubs(:app_port).returns(80)
    stub_probe "app-web-999\tthrust\n"

    web.workers.stubs(:master).returns("child")
    assert_equal "Thruster wraps web: worker signals go to the child of PID 1 that catches them (`master: child`); see Serving without Thruster", results.first.last

    web.workers.stubs(:master).returns("pid1")
    assert_equal "Thruster wraps web: `master: pid1` sends worker signals to Thruster, which does not pass them on; " \
      "set `master: auto`; see Serving without Thruster", results.first.last
  end

  test "a role dash scales without workers is flagged too" do
    plain.stubs(:scaled?).returns(true)
    plain.stubs(:hosts).returns([ "1.1.1.3" ])
    Dash::Diagnostics::Doctor.stubs(:scoped_roles).returns([ plain ])
    stub_probe "app-plain-999\tthrust\n", host: "1.1.1.3"

    assert_equal [ [ "plain 1.1.1.3", :warn, "Thruster wraps plain, which dash scales: dash-proxy already compresses, caches and buffers " \
      "in front of each container; see Serving without Thruster" ] ], results
  end

  test "warns when HTTP_PORT differs from app_port: dash-proxy routes past Thruster" do
    plain_web
    web.proxy.stubs(:app_port).returns(3000)
    stub_probe "app-web-999\tthrust\nHTTP_PORT=80\n"

    assert_equal [ [ "web 1.1.1.1", :warn, "Thruster listens on HTTP_PORT=80, but dash-proxy routes to app_port 3000: traffic bypasses Thruster" ] ], results
  end

  # A shell entrypoint that did not exec hides Thruster from the probe, so the mismatch is
  # still worth a warning, worded as a condition rather than a finding.
  test "a mismatched HTTP_PORT with no Thruster seen warns conditionally" do
    plain_web
    web.proxy.stubs(:app_port).returns(3000)
    stub_probe "app-web-999\tpuma\nHTTP_PORT=80\n"

    assert_equal [ [ "web 1.1.1.1", :warn, "HTTP_PORT=80 is set but dash-proxy routes to app_port 3000: if Thruster runs in this container, traffic bypasses it" ] ], results
  end

  test "THRUSTER_HTTP_PORT wins over HTTP_PORT, as it does in Thruster" do
    plain_web
    web.proxy.stubs(:app_port).returns(3000)
    stub_probe "app-web-999\tthrust\nHTTP_PORT=3000\nTHRUSTER_HTTP_PORT=8080\n"

    assert_equal "Thruster listens on THRUSTER_HTTP_PORT=8080, but dash-proxy routes to app_port 3000: traffic bypasses Thruster", results.first.last
  end

  # Thruster's own default is 80: with app_port 3000, dash-proxy reaches Puma on 3000 directly.
  test "Thruster at PID 1 with no HTTP_PORT listens on 80, which app_port 3000 bypasses" do
    plain_web
    web.proxy.stubs(:app_port).returns(3000)
    stub_probe "app-web-999\tthrust\n"

    assert_equal "Thruster listens on its default port 80 (no HTTP_PORT set), but dash-proxy routes to app_port 3000: " \
      "traffic bypasses Thruster", results.first.last
  end

  test "Thruster on app_port in a role dash neither scales nor signals is supported" do
    plain_web
    web.proxy.stubs(:app_port).returns(3000)
    stub_probe "app-web-999\tthrust\nHTTP_PORT=3000\n"

    assert_equal [ [ "web 1.1.1.1", :ok, "Thruster (thrust in app-web-999) listens on app_port 3000" ] ], results
  end

  # `docker run --init` puts docker-init at PID 1, above Thruster: the probe walks past it.
  test "Thruster under an init at PID 1 is found" do
    web.proxy.stubs(:app_port).returns(80)
    stub_probe "app-web-999\tdocker-init thrust\n"

    assert_equal [ [ "web 1.1.1.1", :warn, "Thruster wraps web: worker signals go through `master: auto`; see Serving without Thruster" ] ], results
  end

  test "an init above the app server is named with it" do
    stub_probe "app-web-999\ttini puma\n"

    assert_equal [ [ "web 1.1.1.1", :ok, "PID 1 of app-web-999 is tini > puma: no Thruster in front of it" ] ], results
  end

  test "an app server at PID 1 with no HTTP_PORT passes" do
    stub_probe "app-web-999\tpuma\n"

    assert_equal [ [ "web 1.1.1.1", :ok, "PID 1 of app-web-999 is puma: no Thruster in front of it" ] ], results
  end

  test "a PID 1 whose name cannot be read warns, and the port is still checked" do
    web.proxy.stubs(:app_port).returns(3000)
    stub_probe "app-web-999\t\n"
    assert_equal [ [ "web 1.1.1.1", :warn, "could not read PID 1's name in app-web-999 (it may be restarting, or the image may lack sh), so Thruster was not looked for" ] ], results

    stub_probe "app-web-999\t\nHTTP_PORT=80\n"
    assert_equal [ :warn ], results.map { |result| result[1] }
  end

  test "a role without the proxy has no port to compare" do
    jobs = DASH.config.role(:jobs)
    Dash::Diagnostics::Doctor.stubs(:scoped_roles).returns([ jobs ])
    stub_probe "app-jobs-999\tpuma\nHTTP_PORT=80\n", host: "1.1.1.2"

    assert_equal [ [ "jobs 1.1.1.2", :ok, "PID 1 of app-jobs-999 is puma: no Thruster in front of it" ] ], results
  end

  test "a role with no workers, no scale and no proxy is not probed" do
    Dash::Diagnostics::Doctor.stubs(:scoped_roles).returns([ plain ])
    SSHKit::Backend::Abstract.any_instance.expects(:capture_with_info).never

    assert_empty results
  end

  test "containers that cannot be listed warn; a host running nothing says nothing" do
    stub_probe "--unreadable--\n"
    assert_equal [ [ "web 1.1.1.1", :warn, "could not list the containers of web on 1.1.1.1, so Thruster was not looked for" ] ], results

    stub_probe "\n"
    assert_empty results
  end

  test "a host that cannot be read warns, never crashes the doctor" do
    SSHKit::Backend::Abstract.any_instance.stubs(:capture_with_info).raises(Errno::ECONNREFUSED)

    assert_match "could not look for Thruster (Errno::ECONNREFUSED", results.first.last
  end

  test "a role whose pool cannot be read warns, and the other roles are still checked" do
    jobs = DASH.config.role(:jobs)
    jobs.stubs(:hosts).raises(Dash::Autoscale::ProviderError, "provider down")
    Dash::Diagnostics::Doctor.stubs(:scoped_roles).returns([ jobs, web ])
    stub_probe "app-web-999\tpuma\n"

    assert_equal [ [ "jobs", :warn, "could not list the hosts of jobs (provider down), so Thruster was not looked for" ],
      [ "web 1.1.1.1", :ok, "PID 1 of app-web-999 is puma: no Thruster in front of it" ] ], results
  end

  test "is part of the doctor, titled Thruster, and in its JSON" do
    assert_equal "Thruster", Dash::Diagnostics::Doctor::Result.new(:thruster, "web 1.1.1.1", :ok, "").title
    Dash::Diagnostics::Doctor::ThrusterChecks.any_instance.expects(:run)
      .returns([ Dash::Diagnostics::Doctor::Result.new(:thruster, "web 1.1.1.1", :warn, "Thruster wraps web") ])
    %i[ host_check_results endpoint_check_results config_check_results pool_check_results controller_check_results
        signal_check_results worker_check_results puma_check_results drift_check_results ].each do |check|
      Dash::Diagnostics::Doctor.any_instance.stubs(check).returns([])
    end

    assert_equal [ { check: "thruster", target: "web 1.1.1.1", status: "warn", detail: "Thruster wraps web" } ],
      Dash::Diagnostics::Doctor.new(registry: false).to_h[:results]
  end

  test "a check that raises is a warning, never a crash of the doctor" do
    Dash::Diagnostics::Doctor::ThrusterChecks.any_instance.stubs(:run).raises(RuntimeError, "boom")

    assert_equal [ [ "thruster", :warn, "could not look for Thruster (RuntimeError: boom)" ] ],
      Dash::Diagnostics::Doctor.new(registry: false).send(:thruster_check_results).map { |result| [ result.target, result.status, result.detail ] }
  end

  private
    def web = DASH.config.role(:web)
    def plain = DASH.config.role(:plain)

    # web without workers: only its port is checked.
    def plain_web
      web.stubs(:workers).returns(nil)
    end

    def results
      Dash::Diagnostics::Doctor::ThrusterChecks.new.run.map { |result| [ result.target, result.status, result.detail ] }
    end

    def stub_probe(output, host: "1.1.1.1")
      stub_capture host, "(THRUSTER_)?HTTP_PORT=", output
    end
end
