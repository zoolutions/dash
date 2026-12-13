require_relative "mcp_test_case"

class McpPumaWorkersToolTest < McpTestCase
  test "answers each container's dash-puma state within the server's --roles, reading only the stats files" do
    reads = []
    cluster = JSON.generate(JSON.parse(File.read(File.expand_path("../fixtures/puma_stats/cluster.json", __dir__))))
    SSHKit::Backend::Abstract.any_instance.stubs(:capture_with_info).with { |*args| reads << args.join(" "); true }
      .returns("1797069604\napp-web-999\t#{cluster}\napp-web.2-999\t\n")

    roles = call_json("puma_workers", {}, on: server(session(fixture: :deploy_with_workers, roles: [ "web" ])))["roles"]

    assert_equal [ "web" ], roles.map { |role| role["role"] }
    fresh, absent = roles.first["hosts"].first["containers"]
    assert_equal [ "app-web-999", 1, "999", "fresh", nil, 3, 3 ], fresh.values_at("name", "replica", "version", "state", "error").push(*fresh["stats"].values_at("workers_target", "booted_workers"))
    assert_equal({ "name" => "app-web.2-999", "replica" => 2, "version" => "999", "state" => "absent", "error" => nil, "stats" => nil }, absent)
    assert_equal 1, reads.size
    assert_match "docker exec \"$name\" cat /tmp/dash-puma/stats.json", reads.first
    assert_no_match "docker top", reads.first
  end
end
