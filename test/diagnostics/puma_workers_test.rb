require_relative "diagnostics_test_case"

class DiagnosticsPumaWorkersTest < DiagnosticsTestCase
  CLOCK = 1797069604 # two seconds after the fixtures' `at`

  setup do
    configure :deploy_with_workers
  end

  test "per role, host and container, the dash-puma file's state and stats" do
    stub_capture "1.1.1.1", "cat /tmp/dash-puma/stats.json", "#{CLOCK}\napp-web-999\t#{two_workers}\napp-web-999_replaced_ab\t\n"

    web = Dash::Diagnostics::PumaWorkers.new(roles: [ DASH.config.role(:web) ]).to_h[:roles].first
    container, absent = web[:hosts].first[:containers]

    assert_equal [ "web", "1.1.1.1" ], [ web[:role], web[:hosts].first[:host] ]
    assert_equal [ "app-web-999", 1, "999", "fresh", nil ], container.values_at(:name, :replica, :version, :state, :error)
    assert_equal [ 3, 3, 30, 1.8 ], container[:stats].values_at(:workers_target, :booted_workers, :shutdown_budget, :age)
    assert_equal [ [ 0, 12, true, 1042, 301000000 ], [ 1, 13, false, nil, nil ] ],
      container[:stats][:workers].map { |worker| worker.values_at(:index, :pid, :booted, :requests_count, :pss_bytes) }
    assert_equal({ name: "app-web-999_replaced_ab", replica: 1, version: "999_replaced_ab", state: "absent", error: nil, stats: nil }, absent)
  end

  test "containers that cannot be listed, and a host that cannot be reached, are that host's error" do
    stub_capture "1.1.1.1", "cat /tmp/dash-puma/stats.json", "#{CLOCK}\n--unreadable--\n"
    stub_unreachable "1.1.1.2", "cat /tmp/dash-puma/stats.json"

    roles = Dash::Diagnostics::PumaWorkers.new(roles: [ DASH.config.role(:web), DASH.config.role(:jobs) ]).to_h[:roles]

    assert_equal "RuntimeError: could not list the containers of web on 1.1.1.1", roles.first[:hosts].first[:error]
    assert_match "ECONNREFUSED", roles.last[:hosts].first[:error]
  end

  test "defaults to the run's roles and keeps to the hosts in scope" do
    DASH.specific_roles = [ "web" ]
    stub_capture "1.1.1.1", "cat /tmp/dash-puma/stats.json", "#{CLOCK}\n"

    assert_equal [ { role: "web", hosts: [ { host: "1.1.1.1", containers: [] } ] } ], Dash::Diagnostics::PumaWorkers.new.to_h[:roles]

    DASH.specific_hosts = [ "1.1.1.2" ]
    assert_equal [], Dash::Diagnostics::PumaWorkers.new(roles: [ DASH.config.role(:web) ]).to_h[:roles].first[:hosts]
  end

  test "a role whose pool cannot be read is the role's error" do
    role = DASH.config.role(:web)
    role.stubs(:hosts).raises(Dash::Autoscale::ProviderError, "down")

    assert_equal({ role: "web", error: "down" }, Dash::Diagnostics::PumaWorkers.new(roles: [ role ]).to_h[:roles].first)
  end

  private
    # The cluster fixture with a second worker, still booting.
    def two_workers
      data = JSON.parse(File.read(File.expand_path("../fixtures/puma_stats/cluster.json", __dir__)))
      booting = { "index" => 1, "pid" => 13, "phase" => 0, "booted" => false, "shutting_down" => false, "last_checkin" => nil }
      JSON.generate(data.merge("workers" => data["workers"] + [ booting ]))
    end
end
