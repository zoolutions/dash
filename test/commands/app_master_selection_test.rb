require "test_helper"
require "open3"

# Which process `master: auto` and `master: child` signal, decided by running the
# selection `signal_master` sends against a fake /proc tree: each test writes
# `<pid>/status`, `comm` and `cmdline` files and asserts the PID selected, or the one
# stderr line of the refusal.
class CommandsAppMasterSelectionTest < ActiveSupport::TestCase
  setup do
    @config = {
      service: "app", image: "dhh/app", registry: { "username" => "dhh", "password" => "secret" },
      builder: { "arch" => "amd64" },
      servers: {
        "web" => { "hosts" => [ "1.1.1.1" ], "workers" => { "memory" => "900M" } },
        "child" => { "hosts" => [ "1.1.1.2" ], "healthcheck" => false, "workers" => { "master" => "child" } }
      }
    }
  end

  MASTER = { comm: "ruby", cmdline: "puma 8.2.0 (tcp://0.0.0.0:8080) [app]", catches: %w[ TTIN TTOU ] }
  SLEEPER = { comm: "sleep", cmdline: "sleep\0" + "3600" }
  ZOMBIE = { comm: "sleep", state: "Z (zombie)", cmdline: "" }

  test "skips an adopted daemon that does not catch the signal and selects the master" do
    tree = { 1 => thrust, 6 => SLEEPER.merge(ppid: 1), 8 => MASTER.merge(ppid: 1) }

    assert_selects 8, tree
  end

  test "skips a zombie with an empty command line" do
    tree = { 1 => thrust, 5 => ZOMBIE.merge(ppid: 1), 6 => SLEEPER.merge(ppid: 1), 8 => MASTER.merge(ppid: 1) }

    assert_selects 8, tree
  end

  test "prefers the catcher that is the parent of the workers over an older one that also catches" do
    tree = {
      1 => thrust,
      6 => { comm: "agent", cmdline: "agent\0start", catches: %w[ TTIN TTOU ], ppid: 1 },
      8 => MASTER.merge(ppid: 1),
      10 => { comm: "ruby", cmdline: "puma: cluster worker 0: 8 [app]", ppid: 8 },
      12 => { comm: "ruby", cmdline: "puma: cluster worker 1: 8 [app]", ppid: 8 }
    }

    assert_selects 8, tree
  end

  test "descends every supervisor and skips an orphan at each level" do
    assert_selects 11, nested_tree
  end

  test "refuses when no candidate catches the signal, naming each one and why" do
    tree = {
      1 => thrust, 6 => SLEEPER.merge(ppid: 1), 15 => ZOMBIE.merge(ppid: 1),
      50 => { comm: "agent", cmdline: "agent\0start", ppid: 1 }
    }

    assert_refuses "no child of thrust (PID 1) catches TTOU: sleep (PID 6) does not catch it; PID 15 exited (zombie); agent (PID 50) does not catch it", tree
  end

  test "names every supervisor it went through when it refuses" do
    tree = { 1 => docker_init, 5 => SLEEPER.merge(ppid: 1), 7 => thrust.merge(ppid: 1) }

    assert_refuses "no child of docker-init (PID 1) or thrust (PID 7) catches TTOU: sleep (PID 5) does not catch it", tree
  end

  test "refuses a supervisor without children" do
    assert_refuses "no child of thrust (PID 1) to signal", { 1 => thrust }
  end

  test "selects the oldest child when it is the master, as before" do
    tree = { 1 => thrust, 7 => MASTER.merge(ppid: 1), 9 => SLEEPER.merge(ppid: 1), 11 => { comm: "ruby", cmdline: "puma: cluster worker 0", ppid: 7 } }

    assert_selects 7, tree
  end

  test "selects PID 1 itself when it is not a supervisor" do
    assert_selects 1, { 1 => MASTER.merge(ppid: 0), 7 => { comm: "ruby", cmdline: "puma: cluster worker 0", ppid: 1 } }
  end

  test "a PID 1 that is not a supervisor and catches nothing is refused by the guard, never signalled" do
    tree = { 1 => { comm: "sh", cmdline: "/bin/sh\0-c\0bin/rails server", ppid: 0 }, 7 => MASTER.merge(ppid: 1) }

    assert_refuses "sh (PID 1) does not catch TTOU, so it is not the master of the app server", tree
  end

  # docker-init (1): thrust (7), then a daemon that catches TTOU (8); thrust: the master
  # (9), whose workers have not forked yet. 4.5.0 went 1 → 7 → 9; the walk is depth first,
  # so thrust's children take its place ahead of PID 8.
  test "without workers to tell them apart, the first catcher depth first wins, as 4.5.0 walked" do
    tree = {
      1 => docker_init, 7 => thrust.merge(ppid: 1),
      8 => { comm: "agent", cmdline: "agent\0start", catches: %w[ TTIN TTOU ], ppid: 1 },
      9 => MASTER.merge(ppid: 7)
    }

    assert_selects 9, tree
  end

  test "the parent of the workers wins over an earlier catcher on another level" do
    tree = {
      1 => docker_init, 5 => { comm: "agent", cmdline: "agent\0start", catches: %w[ TTIN TTOU ], ppid: 1 },
      7 => thrust.merge(ppid: 1), 9 => MASTER.merge(ppid: 7),
      12 => { comm: "ruby", cmdline: "puma: cluster worker 0: 9 [app]", ppid: 9 }
    }

    assert_selects 9, tree
  end

  test "a supervisor child without children is passed over without a stray read" do
    assert_selects 8, { 1 => docker_init, 5 => tini.merge(ppid: 1), 8 => MASTER.merge(ppid: 1) }
  end

  test "a chain of childless supervisors still refuses in one line" do
    tree = { 1 => docker_init, 5 => tini.merge(ppid: 1), 6 => { comm: "dumb-init", cmdline: "dumb-init", ppid: 5 }, 7 => SLEEPER.merge(ppid: 1) }

    assert_refuses "no child of docker-init (PID 1) or tini (PID 5) or dumb-init (PID 6) catches TTOU: sleep (PID 7) does not catch it", tree
  end

  test "a process gone between the listing and the read is skipped without a shell error" do
    tree = { 1 => thrust, 6 => SLEEPER.merge(ppid: 1, cmdline: nil, comm: ""), 8 => MASTER.merge(ppid: 1) }

    assert_selects 8, tree
    assert_refuses "no child of thrust (PID 1) catches TTOU: PID 6 has no command line", tree.except(8)
  end

  test "the refusal lists the candidates in the order the walk took them" do
    tree = { 1 => docker_init, 7 => thrust.merge(ppid: 1), 8 => SLEEPER.merge(ppid: 1), 9 => { comm: "agent", cmdline: "agent", ppid: 7 } }

    assert_refuses "no child of docker-init (PID 1) or thrust (PID 7) catches TTOU: agent (PID 9) does not catch it; sleep (PID 8) does not catch it", tree
  end

  test "an empty comm is named by its argv[0], and a supervisor is still descended" do
    tree = { 1 => { comm: "", cmdline: "/usr/local/bin/thrust\0./bin/rails\0server", ppid: 0 }, 4 => SLEEPER.merge(ppid: 1), 8 => MASTER.merge(ppid: 1) }

    assert_selects 8, tree
  end

  test "child skips an adopted daemon" do
    assert_selects 8, { 1 => tini, 6 => SLEEPER.merge(ppid: 1), 8 => MASTER.merge(ppid: 1) }, role: "child"
  end

  test "child skips a zombie" do
    assert_selects 8, { 1 => tini, 5 => ZOMBIE.merge(ppid: 1), 8 => MASTER.merge(ppid: 1) }, role: "child"
  end

  test "child refuses when no child of PID 1 catches the signal" do
    tree = { 1 => tini, 6 => SLEEPER.merge(ppid: 1), 15 => ZOMBIE.merge(ppid: 1) }

    assert_refuses "no child of tini (PID 1) catches TTOU: sleep (PID 6) does not catch it; PID 15 exited (zombie)", tree, role: "child"
  end

  test "child never goes below PID 1's children" do
    tree = { 1 => docker_init, 7 => thrust.merge(ppid: 1), 11 => MASTER.merge(ppid: 7) }

    assert_refuses "no child of docker-init (PID 1) catches TTOU: thrust (PID 7) does not catch it", tree, role: "child"
  end

  test "a process with an empty command line that is not a zombie is skipped" do
    tree = { 1 => thrust, 3 => { comm: "worker", cmdline: "", ppid: 1, catches: %w[ TTOU ] } }

    assert_refuses "no child of thrust (PID 1) catches TTOU: PID 3 has no command line", tree
  end

  test "a mask that is not hex counts as no handler rather than ending the shell" do
    tree = { 1 => thrust, 6 => SLEEPER.merge(ppid: 1, mask: "garbage"), 8 => MASTER.merge(ppid: 1) }

    assert_selects 8, tree
  end

  test "serving_probe names the chain down to the master signal_master selects" do
    assert_equal "app-web-999\tdocker-init thrust ruby\n", run_probe(nested_tree)
    assert_selects 11, nested_tree
  end

  test "serving_probe names only the supervisors when no candidate catches the signal" do
    tree = { 1 => docker_init, 5 => SLEEPER.merge(ppid: 1), 7 => thrust.merge(ppid: 1) }

    assert_equal "app-web-999\tdocker-init thrust\n", run_probe(tree)
  end

  test "serving_probe of a role without workers skips zombies and empty command lines but needs no handler" do
    @config[:servers]["web"].delete("workers")
    tree = { 1 => thrust, 5 => ZOMBIE.merge(ppid: 1), 8 => { comm: "ruby", cmdline: "puma 8.2.0", ppid: 1 } }

    assert_equal "app-web-999\tthrust ruby\n", run_probe(tree)
  end

  private
    def thrust = { comm: "thrust", cmdline: "/rails/bin/thrust\0./bin/rails\0server", ppid: 0 }
    def tini = { comm: "tini", cmdline: "tini\0--\0bin/rails", ppid: 0 }
    def docker_init = { comm: "docker-init", cmdline: "/sbin/docker-init\0--", ppid: 0 }

    # PID 1 docker-init: an orphan (5), then thrust (7); thrust: an orphan (9), then the
    # master (11) and its workers.
    def nested_tree
      {
        1 => docker_init, 5 => SLEEPER.merge(ppid: 1), 7 => thrust.merge(ppid: 1),
        9 => { comm: "agent", cmdline: "agent\0start", ppid: 7 }, 11 => MASTER.merge(ppid: 7),
        13 => { comm: "ruby", cmdline: "puma: cluster worker 0: 11 [app]", ppid: 11 }
      }
    end

    def assert_selects(pid, tree, role: "web")
      out, err, status = run_selection(tree, role: role)
      assert status.success?, "refused: #{err}"
      assert_equal "#{pid}\n", out
      assert_equal "", err
    end

    def assert_refuses(line, tree, role: "web")
      out, err, status = run_selection(tree, role: role)
      assert_not status.success?, "selected #{out}"
      assert_equal "#{line}\n", err
    end

    # The selection, the refusal and the handler guard signal_master sends, through
    # Base#shell and the same quoting SSHKit gives it, with `echo "$t"` in place of the kill.
    def run_selection(tree, role:)
      with_proc(tree) do |proc_root|
        app = new_command(role: role)
        descend = app.role.workers.master == "auto"
        *guard, kill = app.send(:kill_if_caught, "TTOU", proc_root: proc_root)
        assert_equal "kill -s TTOU $t", kill
        command = app.send(:shell, [ *app.send(:master_selection, "TTOU", descend: descend, proc_root: proc_root), *app.send(:refuse_without_master, "TTOU"), *guard, "echo \"$t\"" ])
        *, script = Shellwords.split(SSHKit::Command.new(*command).to_command)
        Open3.capture3("sh", "-c", script)
      end
    end

    # The whole serving_probe, with `docker exec` running its body against the fake /proc.
    def run_probe(tree)
      with_proc(tree) do |proc_root|
        dir = File.dirname(proc_root)
        File.write File.join(dir, "docker"), "#!/bin/sh\ncase \"$1\" in\n  ps) echo app-web-999 ;;\n  exec) shift 2; exec \"$@\" ;;\nesac\n"
        File.chmod 0o755, File.join(dir, "docker")
        *, script = Shellwords.split(SSHKit::Command.new(*new_command.send(:serving_probe, proc_root: proc_root)).to_command)
        IO.popen({ "PATH" => "#{dir}:#{ENV["PATH"]}" }, [ "sh", "-c", script ], &:read)
      end
    end

    # { pid => { comm:, ppid:, cmdline:, state:, catches:, mask: } } as files under a temp
    # dir that stands in for the container's /proc. `catches` sets the SigCgt bits.
    def with_proc(tree)
      Dir.mktmpdir do |dir|
        proc_root = File.join(dir, "proc")
        tree.each do |pid, process|
          path = File.join(proc_root, pid.to_s)
          FileUtils.mkdir_p path
          File.write File.join(path, "comm"), process[:comm].empty? ? "" : "#{process[:comm]}\n"
          File.write File.join(path, "cmdline"), process[:cmdline].empty? ? "" : "#{process[:cmdline]}\0" if process[:cmdline]
          File.write File.join(path, "status"), "Name:\t#{process[:comm]}\nState:\t#{process[:state] || "S (sleeping)"}\nPPid:\t#{process[:ppid]}\nSigCgt:\t#{process[:mask] || mask(process[:catches])}\n"
        end
        yield proc_root
      end
    end

    def mask(signals)
      bits = Array(signals).sum { |signal| 1 << (Dash::Configuration::Role::Workers::LINUX_SIGNAL_NUMBERS.fetch(signal) - 1) }
      format("%016x", bits)
    end

    def new_command(role: "web", host: nil)
      config = Dash::Configuration.new(@config, version: "999")
      Dash::Commands::App.new(config, role: config.role(role), host: host || config.role(role).hosts.first)
    end
end
