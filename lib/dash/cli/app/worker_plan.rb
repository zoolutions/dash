# How many worker processes one host's containers of a role boot with, and whether they
# fit, worked out from what the host said before anything starts (Dash::Cli::App::BootState,
# or one capture of Commands::App#worker_processes plus Commands::Server#stats).
#
# In order: a count the role's env sets by hand wins; then a count asked for (`dash scale
# workers` re-booting a host); then what the running containers have, so a runtime change
# survives a deploy the way replicas do; then the count computed from the host's CPUs and
# memory. Every count but the hand-set one stays within min and max, and a read-back one
# within what the host fits.
class Dash::Cli::App::WorkerPlan
  GIB = 1024**3
  MIB = 1024**2

  attr_reader :role, :host, :replicas, :new_replicas, :live, :stats

  # One plan from one round trip (Commands::App#worker_snapshot), for the paths that boot
  # containers next to running ones without a boot state of their own: a replica joining a
  # host, a rollout target. `replicas` is how many containers the host runs once they are
  # up, `new_replicas` how many of them this boot starts.
  def self.capture(sshkit, role, host, replicas:, new_replicas:)
    counts, stats = snapshot(sshkit, role, host)
    new(role, host, replicas: replicas, new_replicas: new_replicas, live: counts.values, stats: stats)
  end

  # [ { container name => live workers }, host stats ] from one Commands::App#worker_snapshot.
  def self.snapshot(sshkit, role, host)
    output = sshkit.capture_with_info(*DASH.app(role: role, host: host).worker_snapshot, raise_on_non_zero_exit: false)
    processes, *stats = Dash::Commands::App.split_states(output)

    [ Dash::Commands::App.worker_counts(processes, pattern: role.workers.process_pattern),
      Dash::HostStats.parse(stats.join("\n#{Dash::Commands::App::BOOT_STATE_SEPARATOR}\n")) ]
  end

  # `live` is the worker count of each running container of the role on the host; a
  # container where the pattern matched nothing is unknown, not zero, and is left out.
  def initialize(role, host, replicas:, live:, stats:, requested: nil, new_replicas: replicas)
    @role = role
    @host = host.to_s
    @replicas = replicas
    @new_replicas = new_replicas
    @live = Array(live).select(&:positive?)
    @stats = stats || {}
    @requested = requested
  end

  def workers
    role.workers
  end

  def count
    return @count if defined?(@count)

    @count =
      if hand_set
        Integer(hand_set, 10, exception: false) if hand_set != :secret
      elsif @requested
        @requested
      elsif running
        workers.clamp([ running, fit ].compact.min)
      else
        computed
      end
  end

  # The count for `docker run --env`, nil when the role's env already sets the variable.
  def env_count
    count unless hand_set
  end

  def hand_set
    return @hand_set if defined?(@hand_set)

    @hand_set = role.hand_set_workers(host)
  end

  # The highest live count: replicas that disagree are mid-change, and a deploy never
  # shrinks one of them below what it was asked to run.
  def running
    live.max
  end

  def computed
    workers.count_for(cpus: cpus, mem_total: mem_total, replicas: replicas)
  end

  def fit
    workers.fit(mem_total: mem_total, replicas: replicas) if mem_total
  end

  def cpus
    stats[:cpus]
  end

  def mem_total
    stats.dig(:memory, :total_bytes)
  end

  def mem_available
    stats.dig(:memory, :available_bytes)
  end

  # One line for the deploy output: the count, where it came from, and what the host has.
  def to_s
    source =
      if hand_set
        "set in env#{" by a secret" if hand_set == :secret}"
      elsif @requested
        "requested"
      elsif running
        "running #{running}"
      else
        "computed"
      end

    host_facts = [ ("#{cpus} #{"CPU".pluralize(cpus)}" if cpus), (human(mem_total) if mem_total) ].compact.join(", ")
    fits = ", fit #{fit}" if fit
    "#{count || "?"} #{"worker".pluralize(count || 2)} in #{workers.env} (#{source}; #{host_facts.presence || "host size unknown"}#{fits})"
  end

  # Why the new containers do not fit what the host has free now, or nil when they do or
  # there is nothing to check. `MemAvailable` already holds the running containers, so the
  # need is the new ones alone, against what is available less the headroom.
  def memory_shortfall
    return unless checkable? && mem_total && mem_available

    need = workers.need(count, replicas: new_replicas, overlap: false)
    headroom = mem_total * workers.headroom
    room = mem_available - headroom
    return if need <= room

    "#{role} on #{host} needs #{human(need)} for #{new_replicas} #{"container".pluralize(new_replicas)} of #{count} " \
      "#{"worker".pluralize(count)} (#{human(workers.base_memory)} base + #{count} × #{human(workers.memory)}), " \
      "but #{human([ room, 0 ].max)} is free: #{human(mem_available)} available less #{(workers.headroom * 100).round}% headroom " \
      "(#{human(headroom)} of #{human(mem_total)})"
  end

  # The memory preflight before a `docker run`: raises Dash::Cli::BootError on a shortfall,
  # unless `boot/memory_check: warn` (the role's, else the top-level one), and returns the
  # warnings to print.
  def check_memory!
    if memory_unreadable?
      [ "Could not read the memory of #{host}, so #{role}'s workers were not checked against it" ]
    elsif (shortfall = memory_shortfall)
      if memory_check == "warn"
        [ "#{shortfall} - booting anyway (boot/memory_check: warn)" ]
      else
        raise Dash::Cli::BootError, "#{shortfall}. Lower #{role}'s workers, free memory on #{host}, or set boot/memory_check: warn"
      end
    else
      []
    end
  end

  def memory_check
    role.boot&.memory_check || role.config.boot.memory_check || "fail"
  end

  # What `min` workers need (old and new containers side by side, with the overlap) against
  # what is usable.
  def overlap_need_description
    need = workers.need(workers.min, replicas: replicas)
    "#{human(need)}#{" with old and new containers side by side" if workers.overlap?}, more than the #{human(workers.usable(mem_total))} usable"
  end

  # A check that was due and could not be made, because the host's memory did not read.
  def memory_unreadable?
    checkable? && !(mem_total && mem_available)
  end

  private
    def checkable?
      workers.memory? && !count.nil?
    end

    def human(bytes)
      bytes >= GIB ? format("%.1f GiB", bytes.to_f / GIB) : "#{(bytes.to_f / MIB).round} MiB"
    end
end
