# How many worker processes one host's containers of a role boot with, and whether they
# fit, worked out from what the host said before anything starts (Dash::Cli::App::BootState,
# or one capture of Commands::App#worker_processes plus Commands::Server#stats).
#
# In order: a count the role's env sets by hand wins; then a count asked for (`dash scale
# workers` re-booting a host); then the count `dash scale workers` recorded on the host, so
# a runtime change survives a deploy; then the count computed from the host's CPUs and
# memory. Every count but the hand-set one stays within min and max, and a recorded one
# within what the host fits. The live count is never a source: a role adopting `workers:`
# and a worker caught mid-restart both run a count nobody chose.
class Dash::Cli::App::WorkerPlan
  GIB = 1024**3
  MIB = 1024**2

  attr_reader :role, :host, :replicas, :new_replicas, :recorded, :stats

  # One plan from one round trip (Commands::App#worker_snapshot), for the paths that boot
  # containers next to running ones without a boot state of their own: a replica joining a
  # host, a rollout target. `replicas` is how many containers the host runs once they are
  # up, `new_replicas` how many of them this boot starts. Nothing they run beside stops,
  # so they grow to steady state there and are checked at `memory`, not `boot_memory`,
  # and sized beside the running containers' workers (see #fit). A `rollout` target runs
  # beside the live version until one of them is removed, so its fit counts both at `memory`.
  def self.capture(sshkit, role, host, replicas:, new_replicas:, rollout: false)
    snapshot = snapshot(sshkit, role, host)
    new(role, host, replicas: replicas, new_replicas: new_replicas, recorded: snapshot.recorded, stats: snapshot.stats,
      replacing: false, rollout: rollout, live_counts: snapshot.counts&.values)
  end

  # `counts` are the processes matching `process_pattern` per container (nil when the
  # containers could not be listed); `puma` the dash-puma readings per container, {} when
  # they were not asked for.
  Snapshot = Data.define(:recorded, :counts, :stats, :puma) do
    def initialize(recorded:, counts:, stats:, puma: {})
      super
    end

    # The workers a container runs: the booted ones of a fresh cluster-mode dash-puma file,
    # else the processes counted. Nil when the containers could not be listed.
    def live(container)
      Dash::Cli::App::WorkerPlan.live_workers(counts, puma, container)
    end

    # What a signal changes: Puma's own target from a fresh cluster-mode file, else the
    # processes counted.
    def signalled(container)
      Dash::Cli::App::WorkerPlan.signalled_workers(counts, puma, container)
    end
  end

  # The recorded count, { container name => live workers } and the host stats, from one
  # Commands::App#worker_snapshot; with `puma`, each container's dash-puma reading too.
  def self.snapshot(sshkit, role, host, puma: false)
    app = DASH.app(role: role, host: host)
    output = sshkit.capture_with_info(*(puma ? app.with_puma_stats(app.worker_snapshot) : app.worker_snapshot), raise_on_non_zero_exit: false)
    output, readings = Dash::Commands::App.split_puma_stats(output)

    parse_snapshot(role, Dash::Commands::App.split_states(output), puma: Dash::PumaStats.capture(readings).to_h)
  end

  # The same out of the segments of a capture that ends in a #worker_snapshot.
  def self.parse_snapshot(role, segments, puma: {})
    record, processes, *stats = segments

    Snapshot.new \
      recorded: Integer(record.to_s.strip, 10, exception: false)&.then { |count| count if count.positive? },
      counts: Dash::Commands::App.worker_counts(processes.to_s, pattern: role.workers.process_pattern),
      stats: Dash::HostStats.parse(stats.join("\n#{Dash::Commands::App::BOOT_STATE_SEPARATOR}\n")), puma: puma
  end

  # A container's workers as Puma has them booted, when its dash-puma file is fresh and in
  # cluster mode (a single-mode server has no workers to signal), else as counted by
  # process title: `counts` from Commands::App.worker_counts, `puma` from PumaStats.capture.
  def self.live_workers(counts, puma, container)
    return if counts.nil?

    puma[container]&.countable&.booted_workers || counts[container]
  end

  # The count signals move: Puma's `workers` target, which TTIN and TTOU change at once
  # while a worker takes its time to boot or exit, so the difference to send is never
  # counted twice. Process titles without a fresh file.
  def self.signalled_workers(counts, puma, container)
    return if counts.nil?

    puma[container]&.countable&.workers_target || counts[container]
  end

  # `recorded` is the count `dash scale workers` left on the host, nil when it left none.
  # `replacing`: the new containers take over from running ones that stop once they are
  # up, so the preflight checks them at `boot_memory` a worker. `rollout`: they are a
  # rollout target, sized to run beside the live version with both at `memory`.
  # `live_counts` are the workers of each running container, nil when they were not counted.
  def initialize(role, host, replicas:, stats:, recorded: nil, requested: nil, new_replicas: replicas, replacing: true,
    rollout: false, live_counts: nil)
    @role = role
    @host = host.to_s
    @replicas = replicas
    @new_replicas = new_replicas
    @recorded = recorded
    @stats = stats || {}
    @requested = requested
    @replacing = replacing
    @rollout = rollout
    @live_counts = live_counts
  end

  def replacing?
    @replacing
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
      elsif recorded
        workers.clamp([ recorded, fit ].compact.min)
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

  def computed
    workers.count_within(cpus: cpus, fit: fit)
  end

  # The largest count the host's memory holds. A rollout target's counts both versions at
  # `memory`. With `boot_memory` under the overlap, containers that start beside ones that
  # stay (a rollout target, a joining replica) also fit beside them at the workers they
  # run: those ran the larger count a deploy's fit gave them, and grow to `memory`, while
  # `MemAvailable` still sees them near boot size. Without either, as it always was.
  def fit
    return unless mem_total

    shared = workers.fit(mem_total: mem_total, replicas: replicas, at_boot: !@rollout)
    return shared unless sized_beside? && @live_counts.present?

    [ shared, workers.fit_beside(mem_total: mem_total, live_counts: @live_counts, replicas: new_replicas) ].compact.min
  end

  # Whether the fit also counts the running containers at the workers they run.
  def sized_beside?
    !replacing? && workers.boot_memory? && workers.overlap?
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

  # Where the count comes from: env, secret, requested, recorded or computed.
  def source
    if hand_set
      hand_set == :secret ? "secret" : "env"
    elsif @requested
      "requested"
    elsif recorded
      "recorded"
    else
      "computed"
    end
  end

  SOURCES = { "env" => "set in env", "secret" => "set in env by a secret", "requested" => "requested",
    "recorded" => "set by dash scale workers", "computed" => "computed" }

  # One line for the deploy output: the count, where it came from, and what the host has.
  def to_s
    source = SOURCES.fetch(self.source)

    host_facts = [ ("#{cpus} #{"CPU".pluralize(cpus)}" if cpus), (human(mem_total) if mem_total) ].compact.join(", ")
    fits = ", fit #{fit}" if fit
    "#{count || "?"} #{"worker".pluralize(count || 2)} in #{workers.env} (#{source}; #{host_facts.presence || "host size unknown"}#{fits})"
  end

  # Why the new containers do not fit what the host has free now, or nil when they do or
  # there is nothing to check. `MemAvailable` already holds the running containers, so the
  # need is the new ones alone, against what is available less the headroom: at their boot
  # size when they replace running ones, else at `memory`.
  def memory_shortfall
    return unless checkable? && mem_total && mem_available

    at_boot = replacing? && workers.boot_memory?
    per_worker = at_boot ? workers.boot_memory : workers.memory
    need = new_replicas * (workers.base_memory + count * per_worker)
    return if need <= room

    "#{role} on #{host} needs #{human(need)} for #{new_replicas} #{"container".pluralize(new_replicas)} of #{count} " \
      "#{"worker".pluralize(count)} (#{human(workers.base_memory)} base + #{count} × #{human(per_worker)}#{" at boot" if at_boot}), but #{free}"
  end

  # Why `added` more workers in the running containers (`dash scale workers` by signal: no
  # new container, no base, no overlap) do not fit what the host has free, or nil.
  def growth_shortfall(added)
    return unless workers.memory? && added.positive? && mem_total && mem_available

    need = added * workers.memory
    return if need <= room

    "#{role} on #{host} needs #{human(need)} for #{added} more #{"worker".pluralize(added)} " \
      "(#{added} × #{human(workers.memory)}), but #{free}"
  end

  # How many more workers the running containers can take in what the host has free now,
  # the way #growth_shortfall reckons it: the autoscaler's worker ladder steps no host past
  # it. Nil where #check_growth! would not refuse: no memory budget, the memory unread, or
  # `boot/memory_check: warn`.
  def growth_room
    return unless workers.memory? && mem_total && mem_available && memory_check != "warn"

    [ (room / workers.memory).floor, 0 ].max
  end

  # The memory preflight before a `docker run`: raises Dash::Cli::BootError on a shortfall,
  # unless `boot/memory_check: warn` (the role's, else the top-level one), and returns the
  # warnings to print.
  def check_memory!
    cpu_warnings = [ ("Could not read the CPUs of #{host}, so #{role} boots its min of #{count} #{"worker".pluralize(count)}" if computed? && cpus.nil?),
      (unsized_beside_warning if sized_beside? && @live_counts.nil? && mem_total && !hand_set) ].compact

    if memory_unreadable?
      cpu_warnings + [ "Could not read the memory of #{host}, so #{role}'s workers were not checked against it" ]
    else
      cpu_warnings + preflight(memory_shortfall, fix: "Lower #{role}'s workers", anyway: "booting anyway")
    end
  end

  # Whether the count comes from the host's CPUs and memory, not from a person.
  def computed?
    !hand_set && !@requested && !recorded
  end

  # The same before `dash scale workers` signals `added` more workers.
  def check_growth!(added)
    if workers.memory? && added.positive? && !(mem_total && mem_available)
      [ "Could not read the memory of #{host}, so #{added} more #{"worker".pluralize(added)} of #{role} were not checked against it" ]
    else
      preflight growth_shortfall(added), fix: "Lower the count", anyway: "signalling anyway"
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
    def unsized_beside_warning
      new_ones = new_replicas == 1 ? "the new one was" : "the #{new_replicas} new ones were"
      "Could not count the workers of #{role}'s running containers on #{host}, so #{new_ones} sized without them, " \
        "as if they ran #{new_replicas == 1 ? "its" : "their"} count"
    end

    def preflight(shortfall, fix:, anyway:)
      return [] unless shortfall
      return [ "#{shortfall} - #{anyway} (boot/memory_check: warn)" ] if memory_check == "warn"

      raise Dash::Cli::BootError, "#{shortfall}. #{fix}, free memory on #{host}, or set boot/memory_check: warn"
    end

    # What is available less the headroom: the memory a boot or a signal may take.
    def room
      mem_available - mem_total * workers.headroom
    end

    def free
      headroom = mem_total * workers.headroom
      "#{human([ room, 0 ].max)} is free: #{human(mem_available)} available less #{(workers.headroom * 100).round}% headroom " \
        "(#{human(headroom)} of #{human(mem_total)})"
    end

    def checkable?
      workers.memory? && !count.nil?
    end

    def human(bytes)
      bytes >= GIB ? format("%.1f GiB", bytes.to_f / GIB) : "#{(bytes.to_f / MIB).round} MiB"
    end
end
