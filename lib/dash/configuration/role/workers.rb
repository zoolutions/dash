# How many worker processes each container of a role forks: the workers of Puma, Unicorn
# or Pitchfork, read by the app server from one env var. dash computes the count per host
# from its CPUs and memory, sets it with `--env` on `docker run`, and changes it at runtime
# with the app server's own signals (`dash scale workers`).
#
# A count `dash scale workers` sets is recorded on the host, and the next deploy boots with
# it (Dash::Cli::App::WorkerPlan); without one, each deploy sizes the host afresh.
class Dash::Configuration::Role::Workers
  ENV_NAME = /\A[A-Za-z_][A-Za-z0-9_]*\z/
  MASTERS = %w[ pid1 child auto ]
  DEFAULT_PROCESS_PATTERN = "cluster worker"

  # Processes that run the app server as their child and do not pass worker signals on.
  # `master: auto` reads the name of PID 1 inside the container at signal time and, when
  # it is one of these, picks the master from the children of every one of these it reaches
  # from PID 1 (`docker run --init` puts docker-init above Thruster above Puma): the child
  # that catches the signal and forks the workers, else the first that catches it
  # (Dash::Commands::App#master_selection).
  THRUSTER = %w[ thrust thruster ]
  INITS = %w[ tini dumb-init docker-init ]
  SUPERVISORS = THRUSTER + INITS

  DEFAULT_SIGNALS = { "up" => "TTIN", "down" => "TTOU" }
  UNCATCHABLE_SIGNALS = %w[ KILL STOP ]

  # The Linux numbers of the signals docker can send, for reading a process's SigCgt mask
  # inside the container: dash's `kill -l` cannot turn a name into a number.
  LINUX_SIGNAL_NUMBERS = {
    "HUP" => 1, "INT" => 2, "QUIT" => 3, "ILL" => 4, "TRAP" => 5, "ABRT" => 6, "IOT" => 6, "BUS" => 7,
    "FPE" => 8, "KILL" => 9, "USR1" => 10, "SEGV" => 11, "USR2" => 12, "PIPE" => 13, "ALRM" => 14,
    "TERM" => 15, "STKFLT" => 16, "CHLD" => 17, "CONT" => 18, "STOP" => 19, "TSTP" => 20, "TTIN" => 21,
    "TTOU" => 22, "URG" => 23, "XCPU" => 24, "XFSZ" => 25, "VTALRM" => 26, "PROF" => 27, "WINCH" => 28,
    "IO" => 29, "POLL" => 29, "PWR" => 30, "SYS" => 31
  }

  attr_reader :env, :per_cpu, :memory, :boot_memory, :base_memory, :headroom, :min, :max, :step, :process_pattern, :master, :context

  def initialize(workers_config:, context:)
    @config = workers_config
    @context = context

    @env = string("env", "WEB_CONCURRENCY")
    @per_cpu = per_cpu_value
    @memory = size("memory")&.then { |bytes| bytes.positive? ? bytes : error("memory", "must be more than 0") }
    @boot_memory = boot_memory_value
    @base_memory = size("base_memory") || 0
    @headroom = headroom_value
    @overlap = boolean("overlap", true)
    @min = integer("min", 1)
    @max = @config.key?("max") ? integer("max", nil) : nil
    @step = step_value
    @signals = signals_value
    @process_pattern = string("process_pattern", DEFAULT_PROCESS_PATTERN)
    @master = master_value

    validate!
  end

  def overlap?
    @overlap
  end

  def signals?
    !@signals.nil?
  end

  def signal_up
    @signals&.fetch("up")
  end

  def signal_down
    @signals&.fetch("down")
  end

  # The count a host gets: its CPUs times per_cpu, no more than its memory fits, within
  # min and max. Unknown CPUs count as min; no memory budget (or an unknown total) leaves
  # memory out.
  def count_for(cpus:, mem_total:, replicas:)
    count_within cpus: cpus, fit: mem_total && fit(mem_total: mem_total, replicas: replicas)
  end

  # The CPU count within a fit (nil: no memory limit), min and max.
  def count_within(cpus:, fit:)
    by_cpu = cpus ? (cpus * per_cpu).floor : min
    clamp([ by_cpu, fit ].compact.min)
  end

  # The largest worker count whose need fits the host's usable memory, or nil without a
  # memory budget. Never below zero. With the overlap, each replica's share holds the old
  # container at `memory` a worker and the new one beside it at `boot_memory`; not
  # `at_boot`, both stay and grow to `memory`.
  def fit(mem_total:, replicas:, overlap: overlap?, at_boot: true)
    return unless memory

    per_container = usable(mem_total) / replicas
    per_worker = overlap ? memory + (at_boot ? boot_memory : memory) : memory
    [ ((per_container - base_memory * (overlap ? 2 : 1)) / per_worker).floor, 0 ].max
  end

  # The largest worker count for `replicas` new containers beside running ones of the role
  # (`live_counts`, their workers each) that stay, with every container grown to `memory` a
  # worker, or nil without a memory budget. Never below zero.
  def fit_beside(mem_total:, live_counts:, replicas:)
    return unless memory

    live = live_counts.sum { |count| base_memory + count * memory }
    [ ((usable(mem_total) - live - replicas * base_memory) / (replicas * memory)).floor, 0 ].max
  end

  # Bytes the role's containers on a host need at `count` workers each: with the overlap,
  # each old container at `memory` a worker beside a fresh one at `boot_memory`.
  def need(count, replicas:, overlap: overlap?)
    steady = base_memory + count * memory.to_i
    replicas * (overlap ? steady + boot_need(count, replicas: 1) : steady)
  end

  # Bytes `replicas` freshly booted containers need at `count` workers each.
  def boot_need(count, replicas:)
    replicas * (base_memory + count * boot_memory.to_i)
  end

  # Whether `boot_memory` was set apart from `memory`.
  def boot_memory?
    @config.key?("boot_memory")
  end

  # Bytes left for the role once the headroom is kept free.
  def usable(mem_total)
    mem_total * (1 - headroom)
  end

  def clamp(count)
    count.clamp(min, max || Float::INFINITY).to_i
  end

  def memory?
    !memory.nil?
  end

  def to_s
    bounds = max ? (min == max ? max.to_s : "#{min}–#{max}") : "#{min}+"
    budget = ", #{@config["memory"]} each#{", #{@config["boot_memory"]} at boot" if boot_memory?}" if memory?
    "workers #{bounds} in #{env}#{budget}"
  end

  private
    def validate!
      error "env", "#{env} is not an environment variable name" unless env.match?(ENV_NAME)
      error "min", "must be at least 1" unless min >= 1
      error nil, "min (#{min}) cannot be greater than max (#{max})" if max && min > max
      error "process_pattern", "must not be empty" if process_pattern.empty?
    end

    def string(key, default)
      @config.fetch(key, default).to_s
    end

    def integer(key, default)
      value = @config.fetch(key, default)
      value.is_a?(Integer) ? value : error(key, "should be an integer")
    end

    # Workers added or removed per container on one step of the autoscaler's worker ladder.
    def step_value
      value = @config.fetch("step", 1)
      value.is_a?(Integer) && value >= 1 ? value : error("step", "must be a whole number of at least 1")
    end

    def boolean(key, default)
      value = @config.fetch(key, default)
      [ true, false ].include?(value) ? value : error(key, "should be a boolean")
    end

    def per_cpu_value
      value = @config.fetch("per_cpu", 1)
      value.is_a?(Numeric) && value.real? && value.finite? && value > 0 ? value : error("per_cpu", "must be more than 0")
    end

    # A worker in a freshly booted container: at most `memory`, which it defaults to.
    def boot_memory_value
      boot = size("boot_memory") or return memory
      error "boot_memory", "needs memory" unless memory
      error "boot_memory", "must be more than 0" unless boot.positive?
      error "boot_memory", "cannot be more than memory (#{@config["memory"]})" if boot > memory

      boot
    end

    def size(key)
      return unless @config.key?(key)

      value = @config[key]
      Dash::Utils.size_in_bytes(value) || error(key, "#{value} is not a size")
    end

    # "15%", or a number of percent.
    def headroom_value
      value = @config.fetch("headroom", "15%")
      percent = value.is_a?(Numeric) ? value : Float(value.to_s.delete_suffix("%"), exception: false)
      error "headroom", "must be from 0% to under 100%" unless percent && percent >= 0 && percent < 100

      (percent / 100.0).round(4)
    end

    def signals_value
      value = @config.fetch("signals", DEFAULT_SIGNALS)
      return if value == false
      error "signals", "should be a hash with up and down, or false" unless value.is_a?(Hash)
      unknown = value.keys.map(&:to_s) - DEFAULT_SIGNALS.keys
      error "signals", "unknown #{"key".pluralize(unknown.size)}: #{unknown.join(", ")}" if unknown.any?

      DEFAULT_SIGNALS.merge(value).to_h { |direction, signal| [ direction, signal_name(direction, signal) ] }
    end

    def signal_name(direction, signal)
      name = signal.to_s.upcase.delete_prefix("SIG")
      error "signals/#{direction}", "#{signal} is not a signal docker can send" unless Dash::Configuration::Role::Drain::SIGNALS.include?(name)
      error "signals/#{direction}", "#{signal} cannot be caught, so no app server scales on it" if UNCATCHABLE_SIGNALS.include?(name)

      name
    end

    def master_value
      value = @config.fetch("master", "auto").to_s
      MASTERS.include?(value) ? value : error("master", "must be pid1, child or auto")
    end

    def error(key, message)
      raise Dash::ConfigurationError, "#{[ context, key ].compact.join("/")}: #{message}"
    end
end
