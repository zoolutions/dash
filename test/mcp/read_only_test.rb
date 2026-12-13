require_relative "mcp_test_case"
require_relative "../autoscale/signal/fakes"

# The read-only contract as a test, not a comment: every command any tool sends to a host
# must match a known read-only shape. A new tool, or a diagnostic that grows a new
# command, fails here until the shape is reviewed and added.
class McpReadOnlyTest < McpTestCase
  # doctor: one container's names from PID 1 down to the master `master: auto` selects,
  # and its HTTP_PORT lines (Dash::Commands::App#serving_probe). A role with worker signals
  # adds the handler check, by its `signals/up` bit (BIT); PATTERN is `workers/process_pattern`.
  SERVING_PROBE_CATCH = Regexp.escape(<<~'CATCH'.chomp).sub("BIT") { "\\d+" }
    n=$(cat /proc/$x/comm 2>/dev/null); if [ -z "$n" ]; then n=$(tr "\000" "\n" 2>/dev/null < /proc/$x/cmdline | head -n 1); n=${n##*/}; fi; m=$(sed -n "s/^SigCgt:[[:space:]]*//p" /proc/$x/status 2>/dev/null); m=${m#????????}; case "$m" in ""|*[!0-9a-fA-F]*) m=0;; esac; if [ "$(( 0x$m >> BIT & 1 ))" -ne 1 ]; then rs="${rs:+$rs; }$n (PID $x) does not catch it"; continue; fi;
  CATCH
  SERVING_PROBE = Regexp.new("\\A#{Regexp.escape(<<~'PROBE'.chomp).sub("FILTERS", "( --filter \\S+)+").sub("CATCH") { "(?: #{SERVING_PROBE_CATCH})?" }.sub("PATTERN") { "(?:[\\w.:@,+/-]|\\\\.)+" }}\\z")
    sh -c 'c=$( { docker psFILTERS --format "{{.Names}}" || echo --unreadable-- ; } | head -n 1); if [ -z "$c" ] || [ "$c" = --unreadable-- ]; then echo "$c"; exit 0; fi; n=$(docker exec "$c" sh -c '\''t=; s=; sq=; sw=; sn=; cs=; ck=; rs=; l=$(ls /proc | grep -E "^[0-9]+$" | sort -n); n=$(cat /proc/1/comm 2>/dev/null); if [ -z "$n" ]; then n=$(tr "\000" "\n" 2>/dev/null < /proc/1/cmdline | head -n 1); n=${n##*/}; fi; case "$n" in thrust|thruster|tini|dumb-init|docker-init) s=1;; *) t=1; s=;; esac; if [ -n "$s" ]; then sw="$n (PID 1)"; sn=$n; p=1; k=; for y in $l; do if grep -qE "^PPid:[[:space:]]+$p$" /proc/$y/status 2>/dev/null; then k="${k:+$k }$y"; fi; done; sq=$k; fi; while [ -n "$sq" ]; do x=${sq%% *}; sq=${sq#"$x"}; sq=${sq# }; n=$(cat /proc/$x/comm 2>/dev/null); if [ -z "$n" ]; then n=$(tr "\000" "\n" 2>/dev/null < /proc/$x/cmdline | head -n 1); n=${n##*/}; fi; case "$n" in thrust|thruster|tini|dumb-init|docker-init) sw="$sw or $n (PID $x)"; sn="$sn $n"; p=$x; k=; for y in $l; do if grep -qE "^PPid:[[:space:]]+$p$" /proc/$y/status 2>/dev/null; then k="${k:+$k }$y"; fi; done; if [ -n "$k" ]; then sq="$k${sq:+ $sq}"; fi; continue;; esac; cs="${cs:+$cs }$x"; done; for x in $cs; do case "$(sed -n "s/^State:[[:space:]]*//p" /proc/$x/status 2>/dev/null)" in Z*) rs="${rs:+$rs; }PID $x exited (zombie)"; continue;; esac; if [ -z "$(tr -d "\000" 2>/dev/null < /proc/$x/cmdline)" ]; then rs="${rs:+$rs; }PID $x has no command line"; continue; fi;CATCH ck="${ck:+$ck }$x"; done; for x in $ck; do for y in $l; do grep -qE "^PPid:[[:space:]]+$x$" /proc/$y/status 2>/dev/null || continue; if tr "\000" " " 2>/dev/null < /proc/$y/cmdline | grep -qF -- PATTERN; then t=$x; break 2; fi; done; done; if [ -z "$t" ]; then t=${ck%% *}; fi; if [ -n "$t" ]; then sn=; x=$t; while [ -n "$x" ] && [ "$x" != 0 ]; do n=$(cat /proc/$x/comm 2>/dev/null); if [ -z "$n" ]; then n=$(tr "\000" "\n" 2>/dev/null < /proc/$x/cmdline | head -n 1); n=${n##*/}; fi; sn="$n${sn:+ $sn}"; x=$(sed -n "s/^PPid:[[:space:]]*//p" /proc/$x/status 2>/dev/null); done; fi; echo "$sn"'\'' 2>/dev/null < /dev/null); printf "%s\t%s\n" "$c" "$n"; docker inspect --format "{{range .Config.Env}}{{println .}}{{end}}" "$c" 2>/dev/null | grep -E "^(THRUSTER_)?HTTP_PORT=" || true'
  PROBE

  READ_ONLY_CAPTURES = [
    SERVING_PROBE,
    /\Adocker ps --all --filter label=service=\S+ --format '\{\{json \.\}\}'\z/,                                     # accessory containers
    /\Adocker logs \S+ +( --since [\w:.+-]+ +)? --tail \d+ --timestamps 2>&1\z/,                                       # accessory logs
    /\Adocker container ls --all( --filter \S+)+ --format '\{\{json \.\}\}\{\{"\\t"\}\}\{\{json \(\.Label "role"\)\}\}'\z/,                        # containers
    /\Adocker exec \S+ dash-proxy list --json\z/,                                                         # proxy and load balancer routes
    %r{\Astat (\S+) > /dev/null && \( test -s \1/details && base64 -d < \1/details \|\| \( stat \1 > /dev/null && echo "Message: [^"$`\\]*" \) \)\z}, # deploy lock
    /\Atail -n \d+ \S+\z/,                                                                                # audit log
    /\A(echo --dash-replica-\h+-- ; sh -c 'docker ps [^;]*; docker ps [^']*' \| head -1 \| xargs docker logs --timestamps( --since [\w:.+-]+)? --tail \d+ 2>&1( ; )?)+\z/, # logs, every slot
    /\Adocker inspect \S+ --format '\{\{\.Config\.Image\}\}' \| awk -F: '\{print \$NF\}'\z/,              # doctor: proxy version
    /\Adocker inspect \S+ --format '\{\{range \.Mounts\}\}\{\{println \.Destination\}\}\{\{end\}\}'\z/,   # doctor: proxy socket
    /\Ass -ltnH sport = :\d+\z/,                                                                          # doctor: ports
    /\Adocker ps( --filter \S+)+ --format "\{\{\.Names\}\}\\t\{\{\.Status\}\}"\z/,                          # scale status
    %r{\Ash -c 'date \+%s; \{ docker ps( --filter \S+)+ --format "\{\{\.Names\}\}" \|\| echo --unreadable-- ; \} \| while read name; do if \[ "\$name" = --unreadable-- \]; then echo "\$name"; else printf "%s\\t%s\\n" "\$name" "\$\(docker exec "\$name" cat (?:[\w./:@,+-]|\\.)+ 2>/dev/null < /dev/null \| tr -d "\\n"\)"; fi; done'\z}, # dash-puma stats files
    /\Adocker ps( --filter \S+)+ --format '\{\{json \.\}\}(\{\{"\\t"\}\}\{\{json \(\.Label "role"\)\}\})?' \|\| echo --unreadable-- ; echo --%-- ; docker ps --quiet( --filter \S+)+ \| xargs -r docker stats --no-stream --format '\{\{json \.\}\}' \|\| echo --stats-unreadable--\z/, # container stats
    %r{\Acat \S+/autoscale/(heartbeat|state)\.json 2> /dev/null \|\| echo ""\z},                                      # autoscale state
    %r{\Agrep -H "" \S+/autoscale/pause/\* 2> /dev/null \|\| true\z},                                             # autoscale pauses
    %r{\A(grep -F( -e '"role":"[\w.-]+"')+ \S+/autoscale/decisions\.jsonl 2> /dev/null \| )?tail -n \d+( \S+/autoscale/decisions\.jsonl 2> /dev/null)? \|\| true\z}, # autoscale decisions
    %r{\Acat /proc/loadavg ; echo --%-- ; getconf _NPROCESSORS_ONLN ; echo --%-- ; grep -E '\^\(MemTotal\|MemAvailable\|SwapTotal\|SwapFree\):' /proc/meminfo ; echo --%-- ; df -Pk / ; echo --%-- ; df -Pk "\$\(docker info --format '\{\{\.DockerRootDir\}\}'\)" ; echo --%-- ; cat /proc/uptime\z} # host stats
  ].freeze

  # Only the doctor executes, and only these: it checks exit statuses, not output.
  DOCTOR_EXECUTES = [ /\Atrue\z/, /\Adocker version\z/, /\Adocker manifest inspect \S+\z/ ].freeze

  setup do
    Resolv.stubs(:getaddresses).returns([ "1.1.1.1" ])
    Dash::Diagnostics::Doctor::EndpointChecks.any_instance.stubs(:peer_certificate).returns(nil)
    Dash::Configuration::Proxy.any_instance.unstub(:load_balancing?)

    @captures, @executes = [], []
    SSHKit::Backend::Abstract.any_instance.stubs(:capture_with_info).with { |*args| @captures << command(args); true }.returns("")
    SSHKit::Backend::Abstract.any_instance.stubs(:capture).with { |*args| @captures << command(args); true }.returns("")
    SSHKit::Backend::Abstract.any_instance.stubs(:execute).with { |*args| @executes << command(args); true }.returns(true)
  end

  test "the autoscale tools only read the controller's state" do
    Dash::Autoscale::Provider.stubs(:for).returns(stub(members: []))
    server = self.server(session(fixture: :deploy_with_scale_schedule))

    { "autoscale_explain" => { role: "payments" }, "autoscale_decisions" => { role: "payments", lines: 5 }, "controller_status" => {} }.each do |name, arguments|
      @captures.clear
      call_json(name, arguments, on: server)

      assert @captures.any? { |command| command.include?("/autoscale/") }, "#{name} did not read the controller's state"
      @captures.each { |command| assert READ_ONLY_CAPTURES.any? { |shape| shape.match?(command) }, "#{name} captured a command that is not a known read: #{command}" }
    end
    assert_empty @executes
  end

  test "signal_sample only reads its sources: LINDEX, SMEMBERS and HMGET, and Postgres inside a read-only transaction" do
    redis = AutoscaleSignalFakes::Redis.new([ "LINDEX", "queue:payments", -1 ] => nil)
    postgres = AutoscaleSignalFakes::Postgres.new("SELECT count(*) FROM pg_stat_activity" => "4")
    connections = AutoscaleSignalFakes::Connections.new(redis: redis, postgres: postgres)
    Dash::Autoscale::Connections.stubs(:new).returns(connections)

    sample = call_json("signal_sample", { role: "payments" }, on: server(session(fixture: :deploy_with_scale_signal)))

    assert_equal [ "sidekiq", 0 ], [ sample.dig("signal", "source"), sample.dig("signal", "value") ]
    assert_equal [ [ "LINDEX", "queue:payments", -1 ] ], redis.commands
    assert_equal [ "BEGIN READ ONLY", "SET LOCAL statement_timeout = 5000", "SELECT count(*) FROM pg_stat_activity", "ROLLBACK" ], postgres.statements
    assert connections.closed
    assert_empty @captures
    assert_empty @executes
  end

  test "signal_sample on a proxy signal only reads each host's dash-proxy routes, and executes nothing" do
    Dash::Autoscale::Pool.any_instance.stubs(:members_for).returns([])
    connections = AutoscaleSignalFakes::Connections.new
    Dash::Autoscale::Connections.stubs(:new).returns(connections)

    sample = call_json("signal_sample", { role: "web" }, on: server(session(fixture: :deploy_with_scale_proxy_signal)))

    assert_equal "proxy", sample.dig("signal", "source")
    assert_equal 2, @captures.size, "one list per host of the role"
    @captures.each { |command| assert_match(/\Adocker exec \S+ dash-proxy list --json\z/, command) }
    assert_empty @executes
    assert_empty connections.clients
  end

  test "every tool only reads" do
    server = self.server(session(fixture: :deploy_with_accessories, allow_logs: true))
    arguments = { "logs" => { since: "15m", grep: "x" }, "audit" => { lines: 10 } }
    call_tool("logs", { accessory: "mysql", since: "1h" }, on: server)
    @captures.each { |command| assert READ_ONLY_CAPTURES.any? { |shape| shape.match?(command) }, "accessory logs captured: #{command}" }
    assert @captures.any? { |command| command.start_with?("docker logs app-mysql") }, "the accessory's logs were not read"
    assert_empty @executes, "accessory logs executed commands"

    Dash::Mcp::Server::TOOLS.map(&:tool_name).each do |name|
      @captures.clear
      @executes.clear
      call_tool(name, arguments.fetch(name, {}), on: server)

      @captures.each { |command| assert READ_ONLY_CAPTURES.any? { |shape| shape.match?(command) }, "#{name} captured a command that is not a known read: #{command}" }

      if name == "doctor"
        @executes.each { |command| assert DOCTOR_EXECUTES.any? { |shape| shape.match?(command) }, "doctor executed: #{command}" }
      else
        assert_empty @executes, "#{name} executed commands"
      end
    end
  end

  test "the allowlist covers the load balancer, the logs and the doctor" do
    server = self.server(session(fixture: :deploy_with_loadbalancer, allow_logs: true))
    %w[ proxy_services logs doctor ].each { |name| call_tool(name, {}, on: server) }

    assert @captures.any? { |command| command.include?(DASH.loadbalancer.list(json: true).join(" ")) }, "the load balancer was not asked"
    assert @captures.any? { |command| command.include?("xargs docker logs") }, "no logs were read"
    assert @executes.include?("docker version"), "the doctor did not run"
    assert @executes.none? { |command| command.include?("login") }, "the doctor logged in to the registry"
  end

  test "the dash-puma read stays in the allowlist with a shell-escaped DASH_PUMA_STATS" do
    config = Dash::Configuration.new({ service: "app", image: "dhh/app", registry: { "username" => "dhh", "password" => "secret" }, builder: { "arch" => "amd64" },
      servers: { "web" => { "hosts" => [ "1.1.1.1" ], "env" => { "clear" => { "DASH_PUMA_STATS" => "/var/run/my app+1/stats.json" } } } } }, version: "999")
    command = Dash::Commands::App.new(config, role: config.role("web"), host: "1.1.1.1").puma_stats.join(" ")

    assert_match "cat /var/run/my\\ app+1/stats.json 2>", command
    assert READ_ONLY_CAPTURES.any? { |shape| shape.match?(command) }, command
  end

  test "the serving probe stays in the allowlist with and without worker signals, and with a pattern shellescape escapes" do
    [ nil, { "memory" => "900M" }, { "process_pattern" => "cluster-worker", "signals" => { "up" => "USR1" } },
      { "process_pattern" => "bin/puma: cluster worker [app]" }, { "signals" => false } ].each do |workers|
      web = { "hosts" => [ "1.1.1.1" ] }.merge(workers ? { "workers" => workers } : {})
      config = Dash::Configuration.new({ service: "app", image: "dhh/app", registry: { "username" => "dhh", "password" => "secret" }, builder: { "arch" => "amd64" },
        servers: { "web" => web } }, version: "999")
      command = Dash::Commands::App.new(config, role: config.role("web"), host: "1.1.1.1").serving_probe.join(" ")

      assert_match SERVING_PROBE, command
      assert_no_match(/kill/, command)
    end
  end

  test "the doctor says it left the registry check out" do
    doctor = call_json("doctor")

    assert_equal [ "registry" ], doctor["skipped"].map { |skipped| skipped["check"] }
    assert_empty doctor["results"].select { |result| result["check"] == "registry" }
  end

  private
    def command(args)
      args.reject { |arg| arg.is_a?(Hash) }.join(" ")
    end
end
