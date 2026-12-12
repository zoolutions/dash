require "test_helper"

class CommandsAppWorkersTest < ActiveSupport::TestCase
  setup do
    @config = {
      service: "app", image: "dhh/app", registry: { "username" => "dhh", "password" => "secret" },
      builder: { "arch" => "amd64" },
      servers: {
        "web" => { "hosts" => [ "1.1.1.1" ], "workers" => { "memory" => "900M" } },
        "thrust" => { "hosts" => [ "1.1.1.2" ], "cmd" => "bin/thrust bin/rails server", "workers" => { "process_pattern" => "worker", "master" => "child" } },
        "plain" => { "hosts" => [ "1.1.1.4" ], "workers" => { "master" => "pid1" } },
        "jobs" => { "hosts" => [ "1.1.1.3" ], "healthcheck" => false }
      }
    }
  end

  test "run sets the worker count in the role's variable" do
    assert_match "--env WEB_CONCURRENCY=\"3\"", new_command.run(workers: 3).join(" ")
  end

  test "run without a count leaves the command as it always was" do
    assert_equal new_command(role: "jobs", host: "1.1.1.3").run.join(" "), new_command(role: "jobs", host: "1.1.1.3").run(workers: nil).join(" ")
    assert_no_match(/WEB_CONCURRENCY/, new_command.run.join(" "))
  end

  test "worker_processes lists every running container's processes under its name" do
    command = new_command.worker_processes.join(" ")

    assert_equal "sh -c '{ docker ps --filter label=service=app --filter label=destination= --filter label=role=web --filter status=running --filter status=restarting " \
      "--format \"{{.Names}}\" || echo --unreadable-- ; } | while read name; do if [ \"$name\" = --unreadable-- ]; then echo \"$name\"; " \
      "else echo \"#{Dash::Commands::App::WORKER_CONTAINER_MARKER} $name\"; docker top \"$name\" -o pid,args || true; fi; done'", command
  end

  test "workers_record keeps the count dash scale workers set, per service, destination and role" do
    assert_equal ".dash/apps/app/workers/web", new_command.workers_record_path
    assert_equal "mkdir -p .dash/apps/app/workers && echo 3 > .dash/apps/app/workers/web", new_command.write_workers_record(3).join(" ")
    assert_equal "rm -f .dash/apps/app/workers/web", new_command.remove_workers_record.join(" ")
    assert_equal "cat .dash/apps/app/workers/web 2> /dev/null", new_command.read_workers_record.join(" ")
  end

  test "worker_snapshot reads the record, the processes and the host stats in one round trip" do
    command = new_command.worker_snapshot.join(" ")

    assert command.start_with?("cat .dash/apps/app/workers/web 2> /dev/null ; echo #{Dash::Commands::App::BOOT_STATE_SEPARATOR} ; sh -c '{ docker ps "), command
  end

  test "worker_processes runs as one shell command, whatever SSHKit maps its first word to" do
    command = SSHKit::Command.new(*new_command.worker_processes).to_command

    assert_match %r{\A(/usr/bin/env )?sh -c '\{ docker ps }, command
    *env, shell, flag, script = Shellwords.split(command)
    assert_equal [ "sh", "-c" ], [ shell, flag ], command
    assert_includes [ [], [ "/usr/bin/env" ] ], env
    assert system("sh", "-n", "-c", script), "not valid sh: #{script}"
  end

  test "wait_for_workers leaves docker top's header out of the count" do
    assert_match "docker top app-web-123 -o pid,args | tail -n +2 | grep -cF -- ", new_command.wait_for_workers(container: "app-web-123", count: 3, timeout: 30).join(" ")
  end

  test "worker_counts counts the processes matching the pattern per container" do
    output = <<~OUTPUT
      #{Dash::Commands::App::WORKER_CONTAINER_MARKER} app-web-123
      PID                 COMMAND
      18060               puma 7.2.4 (tcp://0.0.0.0:3000) [app]
      18074               puma: cluster worker 0: 1 [app]
      18078               puma: cluster worker 1: 1 [app]
      #{Dash::Commands::App::WORKER_CONTAINER_MARKER} app-web.2-123
      PID                 COMMAND
      19000               puma 7.2.4 (tcp://0.0.0.0:3000) [app]
      #{Dash::Commands::App::WORKER_CONTAINER_MARKER} app-web.3-123
    OUTPUT

    assert_equal({ "app-web-123" => 2, "app-web.2-123" => 0, "app-web.3-123" => 0 }, Dash::Commands::App.worker_counts(output, pattern: "cluster worker"))
  end

  test "worker_counts never counts docker top's header, whatever the pattern" do
    output = "#{Dash::Commands::App::WORKER_CONTAINER_MARKER} app-web-123\nPID COMMAND\n18060 COMMAND runner\n"

    assert_equal({ "app-web-123" => 1 }, Dash::Commands::App.worker_counts(output, pattern: "COMMAND"))
  end

  test "worker_counts is nil when the running containers could not be listed" do
    assert_nil Dash::Commands::App.worker_counts("--unreadable--\n", pattern: "cluster worker")
    assert_equal({}, Dash::Commands::App.worker_counts("", pattern: "cluster worker"))
  end

  test "signal_master with master: pid1 sends the signal to PID 1 with docker kill" do
    assert_equal "docker kill --signal=TTIN app-plain-123", new_command(role: "plain", host: "1.1.1.4").signal_master("TTIN", container: "app-plain-123").join(" ")
  end

  test "signal_master with master: child sends the signal to the oldest child of PID 1" do
    command = new_command(role: "thrust", host: "1.1.1.2").signal_master("TTOU", container: "app-thrust-123").join(" ")

    assert command.start_with?("docker exec app-thrust-123 sh -c '"), command
    assert_match "sort -n", command
    assert_match "^PPid:[[:space:]]+1$", command
    assert_match "t=$c;", command
    assert_match "SigCgt", command
    assert_match "$(( 0x$m >> 21 & 1 ))", command
    assert_match "does not catch TTOU", command
    assert_match "kill -s TTOU $t", command
    assert_match "no child of PID 1 to signal", command
    assert_no_match "docker-init", command
    assert_not_includes command.delete_prefix("docker exec app-thrust-123 sh -c '").delete_suffix("'"), "'", "a quote would be rewritten by Base#shell"
  end

  test "signal_master with master: auto goes down from PID 1 past every supervisor in one docker exec" do
    command = new_command.signal_master("TTIN", container: "app-web-123").join(" ")

    assert command.start_with?("docker exec app-web-123 sh -c '"), command
    assert_match "p=1;", command
    assert_match "/proc/$p/comm", command
    assert_match "tr \"\\000\" \"\\n\" < /proc/$p/cmdline", command
    assert_match "case \"$n\" in thrust|thruster|tini|dumb-init|docker-init) ;;", command
    assert_match "^PPid:[[:space:]]+$p$", command
    assert_match "t=$p;", command
    assert_match "$(( 0x$m >> 20 & 1 ))", command
    assert_match "kill -s TTIN $t", command
    assert_equal 1, command.scan("docker ").size, command
    assert_not_includes command.delete_prefix("docker exec app-web-123 sh -c '").delete_suffix("'"), "'", "a quote would be rewritten by Base#shell"
  end

  test "wait_for_workers waits on the host until the count matches, then prints it" do
    command = new_command.wait_for_workers(container: "app-web-123", count: 3, timeout: 30).join(" ")

    assert command.start_with?("sh -c '"), command
    assert_match "docker top app-web-123 -o pid,args | tail -n +2 | grep -cF -- ", command
    assert_match "grep -cF -- cluster\\ worker);", command
    assert_match "-eq 3 ]", command
    assert_match "-ge 30 ]", command
  end

  private
    def new_command(role: "web", host: "1.1.1.1")
      config = Dash::Configuration.new(@config, version: "999")
      Dash::Commands::App.new(config, role: config.role(role), host: host)
    end
end
