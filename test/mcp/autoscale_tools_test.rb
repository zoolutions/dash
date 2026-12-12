require_relative "mcp_test_case"

# The autoscale tools stay within the server's --roles/--hosts ceiling, and never need the
# pool to decide whether a role is in scope.
class McpAutoscaleToolsTest < McpTestCase
  setup do
    SSHKit::Backend::Abstract.any_instance.stubs(:capture).returns("")
    SSHKit::Backend::Abstract.any_instance.stubs(:capture_with_info).returns("")
  end

  test "explain answers pool_unreadable when the provider is down" do
    Dash::Autoscale::Provider::Upcloud.any_instance.stubs(:members).raises(Dash::Autoscale::ProviderError, "down")

    explain = call_json("autoscale_explain", { role: "payments" }, on: server(session(fixture: :deploy_with_scale_schedule, roles: [ "web", "payments" ])))

    assert_equal [ "pool_unreadable" ], explain.dig("decision", "reasons")
  end

  test "explain gives a worker ladder's per-host workers and the worker rung's targets" do
    Dash::Autoscale::Provider.stubs(:for).returns(stub(members: []))
    Dash::Autoscale::Observation.stubs(:take).returns(Dash::Autoscale::Observation.new(role: nil, current: 1,
      workers: { "1.1.1.1" => { live: [ 2 ], base: 2, ceiling: 4, room: nil } }))
    Dash::Autoscale::Reader.any_instance.stubs(:read).returns([ Dash::Autoscale::Sample.new(value: 80, at: Time.now.utc), [] ])
    Dash::Autoscale::RoleState.any_instance.stubs(:breach).returns(above_since: Time.now.utc - 3600, below_since: nil)

    explain = call_json("autoscale_explain", { role: "web" }, on: server(session(fixture: :deploy_with_scale_workers)))

    assert_equal [ "scale_out_workers", 2, 3 ], explain["decision"].values_at("action", "from", "to")
    assert_equal({ "1.1.1.1" => 3 }, explain.dig("decision", "inputs", "workers_targets"))
    assert_equal({ "live" => [ 2 ], "base" => 2, "ceiling" => 4, "room" => nil }, explain.dig("decision", "inputs", "workers", "1.1.1.1"))
  end

  test "explain refuses a role outside --roles" do
    text, error = call_tool("autoscale_explain", { role: "reports" }, on: server(session(fixture: :deploy_with_scale_schedule, roles: [ "web", "payments" ])))

    assert error
    assert_match "reports is outside this server's --roles", text
  end

  test "signal_sample refuses a role outside --roles, and answers for a role without a signal that it has none" do
    scoped = server(session(fixture: :deploy_with_scale_signal, roles: [ "web", "reports" ]))

    text, error = call_tool("signal_sample", { role: "payments" }, on: scoped)
    assert error
    assert_match "payments is outside this server's --roles", text

    assert_equal [ false, "reports has no scale/signal, so there is nothing to sample" ], call_json("signal_sample", { role: "reports" }, on: scoped).values_at("configured", "message")
  end

  test "decisions keep to --roles, with or without a role, filtered before the tail" do
    reads = []
    SSHKit::Backend::Abstract.any_instance.stubs(:capture).with { |*args| reads << args.join(" ") if args.join(" ").include?("tail -n"); true }.returns("")
    scoped = server(session(fixture: :deploy_with_scale_schedule, roles: [ "web", "payments" ]))

    call_json("autoscale_decisions", {}, on: scoped)
    assert_match %(grep -F -e '"role":"web"' -e '"role":"payments"'), reads.last
    assert call_tool("autoscale_decisions", { role: "reports" }, on: scoped).last
  end

  test "a --hosts ceiling alone still scopes roles, by their baseline hosts" do
    Dash::Autoscale::Provider.stubs(:for).returns(stub(members: []))
    scoped = server(session(fixture: :deploy_with_scale_schedule, hosts: [ "1.1.1.1", "1.1.1.2" ]))

    text, error = call_tool("autoscale_decisions", { role: "reports" }, on: scoped)
    assert error
    assert_match "reports is outside this server's --roles and --hosts", text

    text, error = call_tool("autoscale_explain", { role: "payments" }, on: scoped)
    assert error
    assert_match "cannot be narrowed with --hosts", text
  end

  test "the state host must be within the --roles ceiling's hosts" do
    Dash::Autoscale::Provider.stubs(:for).returns(stub(members: []))

    text, error = call_tool("controller_status", {}, on: server(session(fixture: :deploy_with_scale_schedule, roles: [ "payments" ])))

    assert error
    assert_match "The autoscale state lives on 1.1.1.1, outside this server's --hosts and --roles", text
  end

  test "a controller host that is not an app host is outside the --hosts ceiling's reach, so it still answers" do
    Dash::Autoscale::Provider.stubs(:for).returns(stub(members: []))
    scoped = server(session(fixture: :deploy_with_scale_controller, hosts: [ "1.1.1.2" ]))

    status = call_json("controller_status", {}, on: scoped)
    assert_equal "10.0.0.50", status["state_host"]

    text, error = call_tool("controller_status", {}, on: server(session(fixture: :deploy_with_scale_schedule, hosts: [ "1.1.1.2" ])))
    assert error
    assert_match "The autoscale state lives on 1.1.1.1, outside this server's --hosts and --roles", text
  end

  test "a controller host that is an app host outside the --hosts ceiling is refused" do
    Dash::Autoscale::Provider.stubs(:for).returns(stub(members: []))
    Dash::Configuration::Autoscale.any_instance.stubs(:controller).returns("1.1.1.2")

    text, error = call_tool("controller_status", {}, on: server(session(fixture: :deploy_with_scale_controller, hosts: [ "1.1.1.1" ])))

    assert error
    assert_match "The autoscale state lives on 1.1.1.2, outside this server's --hosts and --roles", text
  end

  test "a controller host that is an accessory host is within the ceiling's reach" do
    Dash::Autoscale::Provider.stubs(:for).returns(stub(members: []))
    Dash::Configuration::Autoscale.any_instance.stubs(:controller).returns("1.1.1.9")

    text, error = call_tool("controller_status", {}, on: server(session(fixture: :deploy_with_scale_controller, hosts: [ "1.1.1.1" ])))

    assert error
    assert_match "The autoscale state lives on 1.1.1.9, outside this server's --hosts and --roles", text
  end
end
