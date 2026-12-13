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
    assert_match "p=1; s=;", command
    assert_match "/proc/$p/comm", command
    assert_match "/proc/$p/cmdline", command
    assert_match "case \"$n\" in tini|dumb-init|docker-init) ;; *) break;; esac;", command
    assert_match "^PPid:[[:space:]]+$p$", command
    assert_match "docker inspect --format \"{{range .Config.Env}}{{println .}}{{end}}\" \"$c\" 2>/dev/null | grep -E \"^(THRUSTER_)?HTTP_PORT=\"", command
    assert_shell new_command.serving_probe
  end

  # The same reads `master: auto` makes before it signals, so the two cannot disagree on a
  # name or a child.
  test "reads process names and children the way master: auto does" do
    probe = new_command.serving_probe.join(" ")
    signal = new_command.signal_master("TTIN", container: "app-web-999").join(" ")
    name_read = ->(command) { command[/n=\$\(cat \/proc\/\$p\/comm.*?fi;/] }
    child_read = ->(command) { command[/c=; for q in .*?done;/] }

    assert_equal name_read.(signal), name_read.(probe)
    assert_equal child_read.(signal), child_read.(probe)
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

  private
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
