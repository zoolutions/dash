class Dash::Commands::App < Dash::Commands::Base
  include Assets, Containers, ErrorPages, Execution, Images, Logging, Proxy

  ACTIVE_DOCKER_STATUSES = [ :running, :restarting ]

  # Separates the two answers #boot_state and #stale_state return. A container id is hex
  # and a version is a name suffix, so neither can produce this line on its own.
  BOOT_STATE_SEPARATOR = SECTION_SEPARATOR

  # Printed in place of the running containers when docker could not list them, so a boot
  # can tell "nothing runs" from "could not ask" - the chain's `;` hides the exit status.
  ACTIVE_CONTAINERS_UNREADABLE = "--unreadable--"

  # Heads each container's process list in a #worker_processes capture. `docker top`
  # prints a PID column first, so no process line starts with it.
  WORKER_CONTAINER_MARKER = "--container--"

  # Heads the #puma_stats half of a #with_puma_stats capture. Neither a section of the
  # command before it nor a container name can be this line.
  PUMA_STATS_MARKER = "--puma-stats--"

  # The capture before PUMA_STATS_MARKER, and the #puma_stats answer after it ("" when the
  # capture has none, which reads as no container having a file). SSHKit hands back binary
  # strings: bytes that are not UTF-8 (a foreign file at the stats path) are replaced, so
  # they read as an invalid file.
  def self.split_puma_stats(output)
    output.to_s.dup.force_encoding(Encoding::UTF_8).scrub.partition(/^#{Regexp.escape(PUMA_STATS_MARKER)}\n?/).values_at(0, 2)
  end

  # The two halves of a #boot_state or #stale_state capture, raw. Callers decide what an
  # empty half means; the separator line itself is dropped.
  def self.split_state(output)
    output.to_s.partition(/^#{Regexp.escape(BOOT_STATE_SEPARATOR)}$/).values_at(0, 2)
  end

  # Every segment of a #boot_states capture, raw, in the order they were asked.
  def self.split_states(output)
    output.to_s.split(/^#{Regexp.escape(BOOT_STATE_SEPARATOR)}$/, -1)
  end

  # { container name => processes matching `pattern` } out of a #worker_processes
  # capture, or nil when the running containers could not be listed at all. Counted here
  # rather than with `grep -c`, which exits 1 on no match. Each list's first line is
  # `docker top`'s header, never a process.
  def self.worker_counts(output, pattern:)
    return if output.to_s.lines.any? { |line| line.strip == ACTIVE_CONTAINERS_UNREADABLE }

    current = header = nil

    output.to_s.lines.each_with_object({}) do |line, counts|
      if line.start_with?("#{WORKER_CONTAINER_MARKER} ")
        current = line.delete_prefix("#{WORKER_CONTAINER_MARKER} ").strip
        counts[current] = 0
        header = true
      elsif header
        header = false
      elsif current && line.include?(pattern)
        counts[current] += 1
      end
    end
  end

  attr_reader :role, :host, :replica

  # `replica` is the slot this instance reads and writes. Slot 1 is the container the role
  # always had, so a role without `replicas:` is only ever slot 1 and its commands are
  # exactly what they were before replicas existed.
  def initialize(config, role: nil, host: nil, replica: 1)
    super(config)
    @role = role
    @host = host
    @replica = replica
  end

  def container_name(version = nil)
    role.replica_name(replica, version)
  end

  # The same role and host, another slot.
  def for_replica(replica)
    self.class.new(config, role: role, host: host, replica: replica)
  end

  # `workers` is the role's worker count for this host (Dash::Cli::App::WorkerPlan), set in
  # its variable. nil leaves the command exactly as it was before workers existed.
  def run(hostname: nil, workers: nil)
    docker :run,
      "--detach",
      "--restart", role.restart_policy,
      "--name", container_name,
      "--network", "dash",
      *([ "--hostname", hostname ] if hostname),
      "--env", "KAMAL_CONTAINER_NAME=\"#{container_name}\"",
      "--env", "KAMAL_VERSION=\"#{config.version}\"",
      "--env", "KAMAL_HOST=\"#{host}\"",
      *([ "--env", "KAMAL_DESTINATION=\"#{config.destination}\"" ] if config.destination),
      *([ "--env", "DASH_REPLICA=\"#{replica}\"" ] if slotted?),
      *role.env_args(host),
      *(argumentize("--env", { role.workers.env => workers }) if workers),
      *role.logging_args,
      *config.volume_args,
      *role.asset_volume_args,
      *role.label_args,
      *(argumentize("--label", { "replica" => replica }) if slotted?),
      *role.option_args,
      *role.healthcheck_args,
      config.absolute_image,
      role.cmd
  end

  def start
    docker :start, container_name
  end

  def status(version:)
    pipe container_id_for_version(version), xargs(docker(:inspect, "--format", DOCKER_HEALTH_STATUS_FORMAT))
  end

  # The `healthcheck: exec:` probe, run from the deploy host against the container that is
  # booting. Single-quoted by #shell, so the command expands inside the container rather
  # than in the deploy host's shell. Non-zero exit means not ready.
  def health_probe(version:)
    docker :exec, container_name(version), *shell([ role.healthcheck.exec ])
  end

  # Waits on the host for the container to reach a status the poller accepts, so a boot
  # pays one round trip for the wait however long the container takes to come up - the
  # client-side poll paid one per attempt. Prints the status it stopped on to stdout: the
  # moment it sees one of READY_STATUSES, or the last one it saw when the deadline passes.
  # Progress goes to stderr once a second in between. Waiting through every other status is
  # deliberate: docker reports a container `unhealthy` after three failed probes, which for
  # an app slower than that is a state it recovers from.
  #
  # Reaching the deadline exits 0, because it is an answer - the poller phrases it. Only a
  # status that could not be read at all exits non-zero, which is a broken command and
  # SSHKit's to raise, exactly as it was when the read was a round trip of its own.
  def wait_for_ready(version:, timeout:)
    shell [
      "started=$(date +%s);",
      "while true; do",
      *readiness_probe(version: version),
      "case \"$status\" in #{READY_STATUSES.join("|")}) echo \"$status\"; exit 0;; esac;",
      "elapsed=$(( $(date +%s) - started ));",
      "if [ \"$elapsed\" -ge #{timeout.to_i} ]; then echo \"$status\"; exit 0; fi;",
      "echo \"#{READINESS_PROGRESS_PREFIX} $elapsed $(( #{timeout.to_i} - elapsed )) $status\" 1>&2;",
      "sleep 1;",
      "done"
    ]
  end

  def stop(version: nil)
    pipe \
      version ? container_id_for_version(version) : current_running_container_id,
      xargs(docker(:stop, *role.stop_args))
  end

  def info
    docker :ps, *container_filter_args(all_replicas: true)
  end

  # `docker kill --signal`: how a replica without the proxy is told to stop taking work
  # before it is stopped.
  def signal(signal, version:)
    pipe container_id_for_version(version), xargs(docker(:kill, "--signal=#{signal}"))
  end

  # Every running container of the role, each name followed by its `docker top` process
  # list - what Commands::App.worker_counts counts the live workers in. `docker top` needs
  # a PID column, so `args` alone is refused. A container that cannot be listed (one
  # restarting) is a name with no processes, never a failed command; a `docker ps` that
  # fails prints ACTIVE_CONTAINERS_UNREADABLE, never an empty list.
  # One `sh -c`, so SSHKit's command map never sees the leading `{`.
  def worker_processes
    shell pipe(
      [ "{", *active_containers, "||", :echo, ACTIVE_CONTAINERS_UNREADABLE, ";", "}" ],
      [ :while, :read, "name;", :do,
        :if, :"[", "\"$name\"", "=", ACTIVE_CONTAINERS_UNREADABLE, "];", :then, :echo, "\"$name\";",
        :else, :echo, "\"#{WORKER_CONTAINER_MARKER} $name\";", :docker, :top, "\"$name\"", "-o", "pid,args", "||", "true;", "fi;", :done ])
  end

  # Where `dash scale workers` leaves the count it set on this host, so the next deploy
  # boots with it: under the app directory, so it is per service and destination, and
  # `dash app remove` takes it away.
  def workers_record_path
    File.join(config.app_directory, "workers", role.name)
  end

  def write_workers_record(count)
    combine make_directory_for(workers_record_path), write([ :echo, count.to_i ], workers_record_path)
  end

  def remove_workers_record
    [ :rm, "-f", workers_record_path ]
  end

  def read_workers_record
    [ :cat, workers_record_path, "2>", "/dev/null" ]
  end

  # Sends a `workers/signals` signal to the app server's master. `master: pid1` sends it to
  # PID 1 with `docker kill`; `master: child` to the oldest child of PID 1; `master: auto`
  # reads PID 1's name and, while it names a supervisor (Thruster, tini, docker-init), goes
  # down to the oldest child, then signals the process it stopped at. Both walk /proc inside
  # the container in one `docker exec`, so the image needs sh but no procps, and both refuse
  # a process that does not catch the signal: a wrapper that is not PID 1 would be stopped
  # or killed by it.
  def signal_master(signal, container:)
    case role.workers.master
    when "pid1"
      docker :kill, "--signal=#{signal}", container
    when "child"
      docker :exec, container, *shell([
        oldest_child_of("1"),
        "if [ -z \"$c\" ]; then echo \"no child of PID 1 to signal\" 1>&2; exit 1; fi;",
        "t=$c;",
        kill_if_caught(signal)
      ])
    else
      docker :exec, container, *shell([
        "p=1;",
        "while true; do",
        *process_name_of("$p"),
        "case \"$n\" in #{Dash::Configuration::Role::Workers::SUPERVISORS.map(&:shellescape).join("|")}) ;; *) break;; esac;",
        oldest_child_of("$p"),
        "if [ -z \"$c\" ]; then echo \"no child of $n (PID $p) to signal\" 1>&2; exit 1; fi;",
        "p=$c;",
        "done;",
        "t=$p;",
        kill_if_caught(signal)
      ])
    end
  end

  # Waits on the host until `container` runs `count` workers, or `timeout` seconds pass,
  # then prints what it saw last - one round trip however long the app server takes.
  #
  # Each pass reads dash-puma's one-line booted file (`<booted> <target> <unix seconds>`)
  # first: while it is fresh against the host's clock (and not dated ahead of it), the count is Puma's booted workers,
  # and the wait also needs Puma to target the count. Otherwise, absent, stale or garbled,
  # it counts the processes matching `process_pattern`, as before dash-puma, and that count
  # is its target too. It prints `<workers> <target>`, so a caller tells a signal Puma did
  # not take (its target unmoved) from workers still booting (its target moved).
  def wait_for_workers(container:, count:, timeout:)
    shell [
      "started=$(date +%s);",
      "while true; do",
      "f=$(#{docker(:exec, container, :cat, puma_paths.last.shellescape).join(" ")} 2>/dev/null < /dev/null | { read b t s;",
      "case \"$b:$t:$s\" in (*[!0-9:]*|:*|*::*|*:) exit 0;; esac;", # the leading ( keeps bash's $( ) parser balanced
      "a=$(( $(date +%s) - s )); if [ \"$a\" -ge -#{Dash::PumaStats::CLOCK_SLACK} ] && [ \"$a\" -le #{Dash::PumaStats::STALE_AFTER} ]; then echo \"$b $t\"; fi; });",
      "if [ -n \"$f\" ]; then n=${f%% *}; t=${f##* };",
      "else n=$(#{docker(:top, container, "-o", "pid,args").join(" ")} | tail -n +2 | grep -cF -- #{role.workers.process_pattern.shellescape}); t=$n; fi;",
      "if [ \"$n\" -eq #{count.to_i} ] && [ \"$t\" -eq #{count.to_i} ]; then echo \"$n $t\"; exit 0; fi;",
      "if [ \"$(( $(date +%s) - started ))\" -ge #{timeout.to_i} ]; then echo \"$n $t\"; exit 0; fi;",
      "sleep 1;",
      "done"
    ]
  end

  # The host's clock, then every running container of the role with its dash-puma stats
  # file on one line, `<name>\t<json>`, or `<name>\t` where it has none (Dash::PumaStats.capture).
  # Same container list and unreadable marker as #worker_processes, one `sh -c`. The file is
  # one line; `tr` keeps a hand-written one from breaking the line format.
  def puma_stats
    shell [
      "date +%s;",
      *pipe(
        [ "{", *active_containers, "||", :echo, ACTIVE_CONTAINERS_UNREADABLE, ";", "}" ],
        [ :while, :read, "name;", :do,
          :if, :"[", "\"$name\"", "=", ACTIVE_CONTAINERS_UNREADABLE, "];", :then, :echo, "\"$name\";",
          :else, :printf, "\"%s\\t%s\\n\"", "\"$name\"", "\"$(docker exec \"$name\" cat #{puma_paths.first.shellescape} 2>/dev/null < /dev/null | tr -d \"\\n\")\";",
          "fi;", :done ])
    ]
  end

  # What `dash doctor` asks a host about Thruster, in one round trip: one running container
  # of the role and its process names from PID 1 down past any init (`docker run --init`,
  # tini, dumb-init) to the first process that is not one, space-separated, a tab before
  # them; then that container's HTTP_PORT and THRUSTER_HTTP_PORT lines. The env is filtered
  # on the host, so nothing else of it - the app's secrets live there - crosses SSH. An
  # empty line when nothing runs, ACTIVE_CONTAINERS_UNREADABLE when docker could not list
  # the containers.
  def serving_probe
    inits = Dash::Configuration::Role::Workers::INITS.map(&:shellescape).join("|")
    names = shell([
      "p=1; s=;",
      "while true; do",
      *process_name_of("$p"),
      "s=\"${s:+$s }$n\";",
      "case \"$n\" in #{inits}) ;; *) break;; esac;",
      *oldest_child_of("$p"),
      "if [ -z \"$c\" ]; then break; fi;",
      "p=$c;",
      "done;",
      "echo \"$s\""
    ])

    shell [
      "c=$(", "{", *active_containers, "||", :echo, ACTIVE_CONTAINERS_UNREADABLE, ";", "}", "| head -n 1);",
      "if [ -z \"$c\" ] || [ \"$c\" = #{ACTIVE_CONTAINERS_UNREADABLE} ]; then echo \"$c\"; exit 0; fi;",
      "n=$(docker exec \"$c\"", *names, "2>/dev/null < /dev/null);",
      "printf \"%s\\t%s\\n\" \"$c\" \"$n\";",
      "docker inspect --format \"{{range .Config.Env}}{{println .}}{{end}}\" \"$c\" 2>/dev/null | grep -E \"^(THRUSTER_)?HTTP_PORT=\" || true"
    ]
  end

  # `command`, then #puma_stats after PUMA_STATS_MARKER, in one round trip (.split_puma_stats).
  def with_puma_stats(command)
    chain command, [ :echo, PUMA_STATS_MARKER ], puma_stats
  end

  # The slot's container hostname (`--hostname` at boot), which Sidekiq reports as its
  # process's `hostname` - how a drain asks Sidekiq what that container is still working on.
  def container_hostname(version:)
    pipe container_id_for_version(version), xargs(docker(:inspect, "--format", "'{{.Config.Hostname}}'"))
  end

  # Every running container of the role with docker's status line, for `dash scale status`.
  def replica_status
    active_containers_ps format: '"{{.Names}}\t{{.Status}}"'
  end


  # The names of every running container of the role, whatever its slot. A slot's version
  # and whether it counts as running both come out of the name, so this is all a boot needs
  # to know how many replicas a host runs.
  def active_containers
    active_containers_ps format: '"{{.Names}}"'
  end


  def current_running_container_id
    current_running_container(format: "--quiet")
  end

  def container_id_for_version(version, only_running: false)
    container_id_for(container_name: container_name_pattern(version), only_running: only_running)
  end

  def current_running_version
    pipe \
      current_running_container(format: "--format '{{.Names}}'"),
      extract_version_from_name
  end

  # Everything a boot needs to know about a host before it starts anything: whether a
  # container for the version being deployed already exists (so it can be renamed out of
  # the way) and which version is running now (so it can be stopped once the new one is
  # live). Two questions, one round trip, answers split on BOOT_STATE_SEPARATOR.
  #
  # Chained with `;` rather than `&&`: an empty answer to either is a normal result, not
  # a failure, and the second question must be asked whatever the first one said.
  def boot_state(version)
    chain \
      container_id_for_version(version),
      [ :echo, BOOT_STATE_SEPARATOR ],
      current_running_version
  end

  # Everything the stale check needs from a host: every version of the role that has a
  # container, and the version running now - the difference is what is stale. Same shape
  # as #boot_state, same separator, same reason for `;` over `&&`.
  # #boot_state for the whole role on this host, still one round trip: slot 1's answers,
  # then every running container of the role (which carries each other slot's version and
  # the replica count), then whether slots 2..max already hold the version being deployed.
  # A role without replicas asks for the running containers too, so a deploy after
  # `replicas` was lowered still finds the slots it has to stop.
  def boot_states(version)
    clashes = role.replica_numbers.drop(1).flat_map do |replica|
      [ [ :echo, BOOT_STATE_SEPARATOR ], for_replica(replica).container_id_for_version(version) ]
    end

    chain \
      boot_state(version),
      [ :echo, BOOT_STATE_SEPARATOR ],
      [ *active_containers, "||", :echo, ACTIVE_CONTAINERS_UNREADABLE ],
      *clashes,
      *worker_state
  end

  def stale_state
    chain \
      list_versions,
      [ :echo, BOOT_STATE_SEPARATOR ],
      current_running_version
  end

  def list_versions(*docker_args, statuses: nil)
    pipe \
      docker(:ps, *container_filter_args(statuses: statuses), *docker_args, "--format", '"{{.Names}}"'),
      extract_version_from_name
  end

  def ensure_env_directory
    make_directory role.env_directory
  end

  # What a role with `workers:` adds to the same round trip: the count `dash scale workers`
  # recorded, every running container's processes (the live worker count), then the host's
  # CPUs and memory. Nothing for a role without it, whose capture stays exactly what it was.
  def worker_state
    return [] unless role.workers

    [ [ :echo, BOOT_STATE_SEPARATOR ], worker_snapshot ]
  end

  # The recorded count, every running container's processes, then the host's CPUs and
  # memory, in one round trip (Dash::Cli::App::WorkerPlan.parse_snapshot).
  def worker_snapshot
    chain \
      read_workers_record,
      [ :echo, BOOT_STATE_SEPARATOR ],
      worker_processes,
      [ :echo, BOOT_STATE_SEPARATOR ],
      Dash::Commands::Server.new(config).stats
  end

  private
    # dash-puma's stats and booted files in this host's containers of the role. A path a
    # secret sets is not ours to read, so it reads as the default, where nothing is found.
    def puma_paths
      Dash::PumaStats.paths(role.env(host).clear)
    end

    # Sets `n` to the name of process `pid` (a PID or a shell variable) inside the
    # container: its comm, else the basename of its argv[0]. The one read #signal_master
    # and #serving_probe share, so `master: auto` and `dash doctor` agree on a name, and
    # both walk to the oldest child with #oldest_child_of.
    def process_name_of(pid)
      [
        "n=$(cat /proc/#{pid}/comm 2>/dev/null);",
        "if [ -z \"$n\" ]; then n=$(tr \"\\000\" \"\\n\" < /proc/#{pid}/cmdline 2>/dev/null | head -n 1); n=${n##*/}; fi;"
      ]
    end

    # Sets `c` to the lowest PID whose parent is `parent` (a PID or a shell variable), or to
    # nothing: the oldest child, as PIDs count up from the container's start.
    def oldest_child_of(parent)
      [
        "c=;",
        "for q in $(ls /proc | grep -E \"^[0-9]+$\" | sort -n); do",
        "if grep -qE \"^PPid:[[:space:]]+#{parent}$\" /proc/$q/status 2>/dev/null; then c=$q; break; fi;",
        "done;"
      ]
    end

    # Sends `signal` to process `t` only when its SigCgt mask (hex, the low 32 bits hold
    # every standard signal) shows a handler for it.
    def kill_if_caught(signal)
      bit = Dash::Configuration::Role::Workers::LINUX_SIGNAL_NUMBERS.fetch(signal) - 1
      [
        "n=$(cat /proc/$t/comm 2>/dev/null);",
        "m=$(sed -n \"s/^SigCgt:[[:space:]]*//p\" /proc/$t/status 2>/dev/null); m=${m#????????};",
        "if [ -z \"$m\" ] || [ \"$(( 0x$m >> #{bit} & 1 ))\" -ne 1 ]; then",
        "echo \"$n (PID $t) does not catch #{signal}, so it is not the master of the app server\" 1>&2; exit 1;",
        "fi;",
        "kill -s #{signal} $t"
      ]
    end

    # The one `docker ps` both #active_containers and #replica_status ask: every running
    # container of the role, whatever its slot.
    def active_containers_ps(format:)
      docker :ps, *container_filter_args(statuses: ACTIVE_DOCKER_STATUSES, all_replicas: true), "--format", format
    end

    # The same two readiness sources #status and #health_probe cover, read into `$status`
    # so the loop around them is the same either way. They differ in what a non-zero exit
    # means. A probe that exits non-zero IS the answer "not ready", so its output is
    # discarded and the loop goes on; an inspect that produced no answer at all - docker is
    # unreachable, or the container is gone - takes the whole command down with it, with
    # docker's complaint on stderr for SSHKit to put in the exception.
    #
    # An empty status is checked as well as the exit code, because the exit code alone is
    # not portable: the read is a pipeline, so its status is xargs', and a `docker container
    # ls` that failed pipes nothing. GNU xargs then runs `docker inspect` with no container
    # and exits 123, but BSD and BusyBox xargs skip the utility entirely and exit 0. Both
    # leave `$status` empty, and empty is not something a working `docker inspect --format`
    # can print.
    def readiness_probe(version:)
      if role.healthcheck&.exec?
        [ "if", *health_probe(version: version), ">/dev/null 2>&1;", "then status=healthy;", "else status=\"#{EXEC_PROBE_FAILED}\";", "fi;" ]
      else
        [ "status=#{substitute(*status(version: version))} || exit $?;",
          "if [ -z \"$status\" ]; then echo \"could not read the status of #{container_name(version)}\" 1>&2; exit 1; fi;" ]
      end
    end

    def latest_image_id
      docker :image, :ls, *argumentize("--filter", "reference=#{config.latest_image}"), "--format", "'{{.ID}}'"
    end

    def current_running_container(format:)
      pipe \
        shell(chain(latest_image_container(format: format), latest_container(format: format))),
        [ :head, "-1" ]
    end

    def latest_image_container(format:)
      latest_container format: format, filters: [ "ancestor=$(#{latest_image_id.join(" ")})" ]
    end

    def latest_container(format:, filters: nil)
      docker :ps, "--latest", *format, *container_filter_args(statuses: ACTIVE_DOCKER_STATUSES), argumentize("--filter", filters)
    end

    def container_filter_args(statuses: nil, all_replicas: false)
      argumentize "--filter", container_filters(statuses: statuses, all_replicas: all_replicas)
    end

    def image_filter_args
      argumentize "--filter", image_filters
    end

    def extract_version_from_name
      # Extract SHA from "service-role-dest-SHA"
      %(while read line; do echo ${line##{role.replica_prefix(replica)}-}; done)
    end

    # The exact-name lookup for this slot's container of a version. Slot 1 keeps the name as
    # it always was; slot n escapes its prefix (see Role#replica_name_pattern).
    def container_name_pattern(version)
      replica > 1 ? "#{role.replica_name_pattern(replica)}-#{version}" : container_name(version)
    end

    def slotted?
      role.present? && role.replica_scoped?(replica)
    end

    def container_filters(statuses: nil, all_replicas: false)
      [ "label=service=#{config.service}" ].tap do |filters|
        filters << "label=destination=#{config.destination}"
        filters << "label=role=#{role}" if role
        filters << role.replica_name_filter(replica) if slotted? && !all_replicas
        statuses&.each do |status|
          filters << "status=#{status}"
        end
      end
    end

    def image_filters
      [ "label=service=#{config.service}" ]
    end
end
