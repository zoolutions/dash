require "json"
require "time"

# One container's dash-puma stats file, schema 1 (the dash-puma README → The stats file):
# Puma's worker target and booted workers, each worker's thread pool and memory, and its
# shutdown budget. Parsed here, never on the host; read by Dash::Commands::App#puma_stats.
#
# The file's age is judged against the host's clock, which the same read prints: a
# container shares it, the machine dash runs on need not. A file older than STALE_AFTER
# seconds is stale and counts as absent, so a stopped reporter never passes for a live one.
class Dash::PumaStats
  SCHEMA = 1
  STALE_AFTER = 30
  DEFAULT_PATH = "/tmp/dash-puma/stats.json"
  UNREADABLE = Dash::Commands::App::ACTIVE_CONTAINERS_UNREADABLE

  COUNTS = %w[ workers_target booted_workers phase pid ]
  WORKER_FIELDS = %w[ index pid phase booted shutting_down last_checkin busy_threads max_threads backlog requests_count rss_bytes pss_bytes ]
  WORKER_COUNTS = %w[ index pid phase busy_threads max_threads backlog requests_count rss_bytes pss_bytes ]
  WORKER_FLAGS = %w[ booted shutting_down ]
  # `date +%s` drops the fraction the file's `at` keeps: a file whose whole second is up to
  # this far ahead of the host's was written in the same second. Further ahead, it is not
  # this clock's. Commands::App#wait_for_workers holds the booted file to the same bound.
  CLOCK_SLACK = 1

  # A file that is not schema 1 of the stats file.
  class Error < StandardError; end

  # One container's answer: its stats, or why there are none (error), or neither when the
  # container has no file. `fresh` is what a count may use.
  Reading = Data.define(:stats, :error) do
    def fresh
      stats if stats&.fresh?
    end

    # A fresh cluster-mode file with both of Puma's counts: what a worker count may come from.
    def countable
      fresh if fresh&.cluster? && fresh.workers_target && fresh.booted_workers
    end

    def state
      if error then "invalid"
      elsif stats.nil? then "absent"
      elsif stats.fresh? then "fresh"
      else "stale"
      end
    end
  end

  # The JSON file and the one-line booted file, from the role's env the way dash-puma reads
  # them: DASH_PUMA_STATS, and DASH_PUMA_BOOTED or `booted` beside the JSON.
  def self.paths(env)
    stats = present(env["DASH_PUMA_STATS"]) || DEFAULT_PATH
    [ stats, present(env["DASH_PUMA_BOOTED"]) || File.join(File.dirname(stats), "booted") ]
  end

  def self.present(value)
    value.to_s.strip.presence
  end

  # { container => Reading } out of one Dash::Commands::App#puma_stats capture: the host's
  # `date +%s`, then `<container>\t<json or nothing>` per running container. Nil when the
  # running containers could not be listed.
  def self.capture(output)
    clock, *lines = output.to_s.dup.force_encoding(Encoding::UTF_8).scrub.lines.map(&:chomp)
    return if lines.any? { |line| line.strip == UNREADABLE }

    now = Integer(clock.to_s.strip, 10, exception: false)
    lines.reject(&:blank?).to_h do |line|
      name, json = line.split("\t", 2)
      [ name.strip, reading(json, now: now) ]
    end
  end

  def self.reading(json, now:)
    json.blank? ? Reading.new(stats: nil, error: nil) : Reading.new(stats: parse(json, now: now), error: nil)
  rescue Error => e
    Reading.new(stats: nil, error: e.message)
  end

  # Raises Error on anything but a schema 1 stats file. Unknown keys are ignored: the
  # schema only ever adds fields.
  def self.parse(json, now:)
    data = JSON.parse(json)
    raise Error, "the dash-puma stats file is not a JSON object" unless data.is_a?(Hash)
    raise Error, "the dash-puma stats file is schema #{data["schema"].inspect}, this dash reads schema #{SCHEMA}: upgrade dash" unless data["schema"] == SCHEMA
    raise Error, "the dash-puma stats file has no workers list" unless data["workers"].is_a?(Array) && data["workers"].all?(Hash)
    COUNTS.each { |field| count!(data[field], field) }
    data["workers"].each_with_index { |worker, at| worker!(worker, "workers[#{at}]") }

    new(data, written_at: Time.iso8601(data["at"].to_s), now: now)
  rescue JSON::ParserError => e
    raise Error, "the dash-puma stats file is not JSON (#{e.message.lines.first.strip})"
  rescue ArgumentError
    raise Error, "the dash-puma stats file's time #{data["at"].inspect} is not ISO 8601"
  end

  # Nil or a whole number of at least zero; a negative count is no count Puma can have.
  def self.count!(value, field)
    raise Error, "the dash-puma stats file's #{field} is #{value.inspect}, not a whole number" unless value.nil? || (value.is_a?(Integer) && value >= 0)
  end

  def self.worker!(worker, name)
    WORKER_COUNTS.each { |field| count!(worker[field], "#{name}.#{field}") }
    WORKER_FLAGS.each { |field| raise Error, "the dash-puma stats file's #{name}.#{field} is #{worker[field].inspect}, not true or false" unless [ true, false, nil ].include?(worker[field]) }
    raise Error, "the dash-puma stats file's #{name}.last_checkin is #{worker["last_checkin"].inspect}, not a time" unless worker["last_checkin"].nil? || worker["last_checkin"].is_a?(String)
  end
  private_class_method :count!, :worker!

  # `age` is never below zero: a file written within CLOCK_SLACK of the host's second is
  # zero seconds old. One further ahead is `ahead?`, and never fresh.
  attr_reader :written_at, :age

  def initialize(data, written_at:, now:)
    @data = data
    @written_at = written_at
    return unless now

    # Ahead is judged in whole seconds, as the booted-file wait judges its own stamp.
    @ahead = now - written_at.to_i < -CLOCK_SLACK
    @age = [ now - written_at.to_f, 0 ].max.round(3)
  end

  def fresh?
    !age.nil? && !ahead? && age <= STALE_AFTER
  end

  def ahead?
    @ahead == true
  end

  def cluster?
    mode == "cluster"
  end

  %w[ puma pid mode phase workers_target booted_workers threads shutdown ].each do |field|
    define_method(field) { @data[field] }
  end

  # Seconds Puma waits for a worker to stop before it kills it; nil in single mode, which
  # has no workers to wait for.
  def shutdown_budget
    budget = @data["shutdown"]["worker_shutdown_timeout"] if cluster? && @data["shutdown"].is_a?(Hash)
    budget if budget.is_a?(Numeric) && budget.to_f.finite? && budget >= 0
  end

  def workers
    @data["workers"].map { |worker| WORKER_FIELDS.to_h { |field| [ field.to_sym, worker[field] ] } }
  end

  def busy_threads
    serving_sum("busy_threads")
  end

  def max_threads
    serving_sum("max_threads")
  end

  def backlog
    serving_sum("backlog")
  end

  # Busy threads over all threads of the workers that serve; nil when none reported a pool.
  def utilization
    busy_threads.fdiv(max_threads) if max_threads.positive?
  end

  # The largest PSS of any worker, the ones booting or shutting down included: what one
  # worker can really cost. Nil where /proc could not be read.
  def max_worker_pss
    @data["workers"].map { |worker| worker["pss_bytes"] }.grep(Integer).max
  end

  def to_h
    { puma: puma, mode: mode, pid: pid, phase: phase, written_at: written_at.utc.iso8601(3), age: age&.round(1), ahead: ahead?, fresh: fresh?,
      workers_target: workers_target, booted_workers: booted_workers, threads: threads, shutdown_budget: shutdown_budget,
      busy_threads: busy_threads, max_threads: max_threads, backlog: backlog, utilization: utilization&.round(3),
      max_worker_pss: max_worker_pss, workers: workers }
  end

  private
    # Booted and not shutting down, as dash-puma counts booted_workers.
    def serving
      @data["workers"].select { |worker| worker["booted"] && !worker["shutting_down"] }
    end

    def serving_sum(field)
      serving.sum { |worker| worker[field].is_a?(Numeric) ? worker[field] : 0 }
    end
end
