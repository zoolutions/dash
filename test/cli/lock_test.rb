require_relative "cli_test_case"

class CliLockTest < CliTestCase
  test "status" do
    run_command("status").tap do |output|
      assert_match "Running /usr/bin/env stat .dash/lock-app > /dev/null && ( test -s .dash/lock-app/details && base64 -d < .dash/lock-app/details || ( stat .dash/lock-app > /dev/null && echo \"Message: No lock details, an acquire was interrupted. Check that no deploy is running, then run dash lock release\" ) ) on 1.1.1.1", output
    end
  end

  test "release" do
    run_command("release").tap do |output|
      assert_match "Running /usr/bin/env rm -r .dash/lock-app on 1.1.1.1", output
      assert_match "Released the deploy lock", output
    end
  end

  test "status when there is no deploy lock" do
    SSHKit::Backend::Abstract.any_instance.stubs(:capture_with_debug)
      .raises(RuntimeError, "stat: cannot statx '.dash/lock-app': No such file or directory")

    run_command("status").tap do |output|
      assert_match "There is no deploy lock", output
    end
  end

  test "release when there is no deploy lock" do
    SSHKit::Backend::Abstract.any_instance.stubs(:execute)
      .raises(RuntimeError, "rm: cannot remove '.dash/lock-app': No such file or directory")

    run_command("release").tap do |output|
      assert_match "There is no deploy lock", output
    end
  end

  test "status --server reports every server-lock host" do
    run_command("status", "--server").tap do |output|
      assert_match "Server lock on 1.1.1.1:", output
      assert_match "Running /usr/bin/env stat .dash/lock-server > /dev/null && ( test -s .dash/lock-server/details && base64 -d < .dash/lock-server/details || ( stat .dash/lock-server > /dev/null && echo \"Message: No lock details, an acquire was interrupted. Check that no deploy is running, then run dash lock release --server\" ) ) on 1.1.1.1", output
      assert_match "Server lock on 1.1.1.2:", output
      assert_match "Running /usr/bin/env stat .dash/lock-server > /dev/null && ( test -s .dash/lock-server/details && base64 -d < .dash/lock-server/details || ( stat .dash/lock-server > /dev/null && echo \"Message: No lock details, an acquire was interrupted. Check that no deploy is running, then run dash lock release --server\" ) ) on 1.1.1.2", output
    end
  end

  test "status --server when there is no server lock" do
    SSHKit::Backend::Abstract.any_instance.stubs(:capture_with_debug)
      .raises(RuntimeError, "stat: cannot statx '.dash/lock-server': No such file or directory")

    run_command("status", "--server").tap do |output|
      assert_match "There is no server lock on 1.1.1.1", output
      assert_match "There is no server lock on 1.1.1.2", output
    end
  end

  test "release --server clears the lock on every server-lock host" do
    run_command("release", "--server").tap do |output|
      assert_match "Running /usr/bin/env rm -r .dash/lock-server on 1.1.1.1", output
      assert_match "Running /usr/bin/env rm -r .dash/lock-server on 1.1.1.2", output
      assert_match "Released the server lock", output
    end
  end

  test "status and release --server reach a dedicated load balancer host" do
    Dash::Configuration::Proxy.any_instance.unstub(:load_balancing?)

    assert_match "Server lock on lb.example.com:", run_command("status", "--server", fixture: :with_loadbalancer)
    assert_match "Running /usr/bin/env rm -r .dash/lock-server on lb.example.com", run_command("release", "--server", fixture: :with_loadbalancer)
  end

  test "release --server when there is no server lock" do
    SSHKit::Backend::Abstract.any_instance.stubs(:execute)
      .raises(RuntimeError, "rm: cannot remove '.dash/lock-server': No such file or directory")

    run_command("release", "--server").tap do |output|
      assert_match "Released the server lock", output
    end
  end


  test "status --json does not answer for the server lock" do
    assert_raises(ArgumentError) { Dash::Cli::Lock.start([ "status", "--json", "--server", "-c", "test/fixtures/deploy_with_accessories.yml" ]) }
  end

  test "status --json" do
    SSHKit::Backend::Abstract.any_instance.stubs(:capture_with_info)
      .returns("Locked by: Jane at 2026-10-05T10:00:00Z\nVersion: 999\nMessage: hold on\n")

    lock = JSON.parse(stdouted { Dash::Cli::Lock.start([ "status", "--json", "-c", "test/fixtures/deploy_with_accessories.yml" ]) })["lock"]

    assert_equal({ "host" => "1.1.1.1", "held" => true, "locked_by" => "Jane", "locked_at" => "2026-10-05T10:00:00Z", "version" => "999", "message" => "hold on" }, lock)
  end

  private
    def run_command(*command, fixture: :with_accessories)
      stdouted { Dash::Cli::Lock.start([ *command, "-v", "-c", "test/fixtures/deploy_#{fixture}.yml" ]) }
    end
end
