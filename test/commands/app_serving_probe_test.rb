require "test_helper"

# The one round trip `dash doctor`'s Thruster checks make per host: one running container
# of the role, the name of its PID 1, and its HTTP_PORT lines - never the rest of its env.
class CommandsAppServingProbeTest < ActiveSupport::TestCase
  setup do
    @config = {
      service: "app", image: "dhh/app", registry: { "username" => "dhh", "password" => "secret" },
      builder: { "arch" => "amd64" },
      servers: { "web" => { "hosts" => [ "1.1.1.1" ], "workers" => { "memory" => "900M" } } }
    }
  end

  test "lists the role's running containers, reads PID 1's name and greps the env on the host" do
    command = new_command.serving_probe.join(" ")

    assert command.start_with?("sh -c 'c=$( { docker ps --filter label=service=app --filter label=destination= --filter label=role=web " \
      "--filter status=running --filter status=restarting --format \"{{.Names}}\" || echo --unreadable-- ; } | head -n 1);"), command
    assert_match "docker exec \"$c\" sh -c", command
    assert_match "/proc/1/comm", command
    assert_match "/proc/$x/cmdline", command
    assert_match "case \"$n\" in thrust|thruster|tini|dumb-init|docker-init) s=1;; *) t=1; s=;; esac;", command
    assert_match "^PPid:[[:space:]]+$p$", command
    assert_match "echo \"$sn\"", command
    assert_no_match(/kill/, command)
    assert_match "docker inspect --format \"{{range .Config.Env}}{{println .}}{{end}}\" \"$c\" 2>/dev/null | grep -E \"^(THRUSTER_)?HTTP_PORT=\"", command
    assert_shell new_command.serving_probe
  end

  # The selection `master: auto` makes before it signals, by the role's up signal, so the
  # two cannot disagree on a name or on the master.
  test "selects the master the way master: auto does" do
    probe = new_command.serving_probe.join(" ")
    signal = new_command.signal_master("TTIN", container: "app-web-999").join(" ")
    selection = new_command.send(:master_selection, "TTIN", descend: true).join(" ")

    assert_includes probe, selection
    assert_includes signal, selection
  end

  test "answers the container, PID 1's name and only the HTTP_PORT lines of its env" do
    output = run_with_fake_docker(containers: [ "app-web-999", "app-web.2-999" ], pid1: "thrust",
      env: [ "SECRET_KEY_BASE=hush", "HTTP_PORT=3000", "THRUSTER_HTTP_PORT=8080", "TARGET_PORT=3001" ])

    assert_equal "app-web-999\tthrust\nHTTP_PORT=3000\nTHRUSTER_HTTP_PORT=8080\n", output
  end

  test "an env without HTTP_PORT answers the container line alone" do
    assert_equal "app-web-999\tpuma\n", run_with_fake_docker(containers: [ "app-web-999" ], pid1: "puma", env: [ "RAILS_ENV=production" ])
  end

  test "a host running nothing answers an empty line" do
    assert_equal "\n", run_with_fake_docker(containers: [])
  end

  test "says when docker cannot list the containers" do
    assert_equal "--unreadable--\n", run_with_fake_docker(containers: nil)
  end

  # The in-container walk, run for real against a fake /proc: names from PID 1 down past
  # every supervisor to the master signal_master selects (app_master_selection_test.rb
  # covers the selection itself).
  test "the walk descends every supervisor to the child that catches the signal, past an orphan" do
    procs = { 1 => [ "docker-init", 0 ], 7 => [ "thrust", 1 ], 12 => [ "sh", 1 ], 9 => [ "puma", 7, nil, true ] }

    assert_equal "app-web-999\tdocker-init thrust puma\n", run_walk(procs)
  end

  test "the walk stops at the supervisors when no child catches the signal" do
    procs = { 1 => [ "docker-init", 0 ], 7 => [ "thrust", 1 ], 12 => [ "sh", 1 ], 9 => [ "puma", 7 ] }

    assert_equal "app-web-999\tdocker-init thrust\n", run_walk(procs)
  end

  test "the walk steps through several inits" do
    assert_equal "app-web-999\ttini dumb-init puma\n", run_walk({ 1 => [ "tini", 0 ], 4 => [ "dumb-init", 1 ], 6 => [ "puma", 4, nil, true ] })
  end

  test "an app server at PID 1 stops the walk at once" do
    assert_equal "app-web-999\tpuma\n", run_walk({ 1 => [ "puma", 0 ], 3 => [ "ruby", 1 ] })
  end

  test "an empty comm falls back to the basename of argv[0]" do
    assert_equal "app-web-999\tthrust\n", run_walk({ 1 => [ "", 0, "/usr/local/bin/thrust\0./bin/rails\0server\0" ] })
  end

  test "an init without children answers its own name" do
    assert_equal "app-web-999\ttini\n", run_walk({ 1 => [ "tini", 0 ] })
  end

  private
    # { pid => [ comm, ppid, cmdline, catches TTIN ] } as files under a temp dir that stands in for the
    # container's /proc; `docker exec <c>` runs its command here, against that dir.
    def run_walk(procs)
      Dir.mktmpdir do |dir|
        proc_dir = File.join(dir, "proc")
        procs.each do |pid, (comm, ppid, cmdline, catches)|
          FileUtils.mkdir_p File.join(proc_dir, pid.to_s)
          File.write File.join(proc_dir, pid.to_s, "comm"), comm.empty? ? "" : "#{comm}\n"
          File.write File.join(proc_dir, pid.to_s, "status"), "Name:\t#{comm}\nState:\tS (sleeping)\nPPid:\t#{ppid}\nSigCgt:\t#{catches ? "0000000000100000" : "0000000000000000"}\n"
          File.write File.join(proc_dir, pid.to_s, "cmdline"), cmdline || "#{comm}\0"
        end
        File.write(File.join(dir, "containers"), "app-web-999\n")
        fake File.join(dir, "docker"), <<~SH
          case "$1" in
            ps) cat "#{dir}/containers" ;;
            exec) shift 2; exec "$@" ;;
            inspect) ;;
          esac
        SH

        *, script = Shellwords.split(SSHKit::Command.new(*new_command.serving_probe(proc_root: proc_dir)).to_command)
        IO.popen({ "PATH" => "#{dir}:#{ENV["PATH"]}" }, [ "sh", "-c", script ], &:read)
      end
    end

    def assert_shell(command)
      *env, shell, flag, script = Shellwords.split(SSHKit::Command.new(*command).to_command)
      assert_equal [ "sh", "-c" ], [ shell, flag ]
      assert_includes [ [], [ "/usr/bin/env" ] ], env
      assert system("sh", "-n", "-c", script), "not valid sh: #{script}"
    end

    # `docker ps` lists `containers` (fails when nil), `docker exec` prints `pid1`, and
    # `docker inspect` prints every line of `env`, as `--format '{{range .Config.Env}}…'` would.
    def run_with_fake_docker(containers:, pid1: "", env: [])
      Dir.mktmpdir do |dir|
        File.write(File.join(dir, "containers"), containers.map { |name| "#{name}\n" }.join) if containers
        File.write(File.join(dir, "env"), env.map { |line| "#{line}\n" }.join)
        fake File.join(dir, "docker"), <<~SH
          case "$1" in
            ps) cat "#{dir}/containers" 2>/dev/null || exit 1 ;;
            exec) echo #{pid1.shellescape} ;;
            inspect) cat "#{dir}/env" ;;
          esac
        SH

        *, script = Shellwords.split(SSHKit::Command.new(*new_command.serving_probe).to_command)
        IO.popen({ "PATH" => "#{dir}:#{ENV["PATH"]}" }, [ "sh", "-c", script ], &:read)
      end
    end

    def fake(path, body)
      File.write(path, "#!/bin/sh\n#{body}")
      File.chmod(0o755, path)
    end

    def new_command(role: "web", host: "1.1.1.1")
      config = Dash::Configuration.new(@config, version: "999")
      Dash::Commands::App.new(config, role: config.role(role), host: host)
    end
end
