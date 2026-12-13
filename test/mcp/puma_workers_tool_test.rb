require_relative "mcp_test_case"

class McpPumaWorkersToolTest < McpTestCase
  test "answers each container's dash-puma state within the server's --roles, reading only the stats files" do
    reads = []
    cluster = JSON.generate(JSON.parse(File.read(File.expand_path("../fixtures/puma_stats/cluster.json", __dir__))))
    SSHKit::Backend::Abstract.any_instance.stubs(:capture_with_info).with { |*args| reads << args.join(" "); true }
      .returns("1797069604\napp-web-999\t#{cluster}\n")

    roles = call_json("puma_workers", {}, on: server(session(fixture: :deploy_with_workers, roles: [ "web" ])))["roles"]

    assert_equal [ "web" ], roles.map { |role| role["role"] }
    assert_equal [ "fresh", 3 ], roles.first["hosts"].first["containers"].first.then { |container| [ container["state"], container.dig("stats", "booted_workers") ] }
    assert_equal 1, reads.size
    assert_match "docker exec \"$name\" cat /tmp/dash-puma/stats.json", reads.first
  end
end
