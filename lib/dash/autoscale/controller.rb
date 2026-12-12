require "securerandom"
require "socket"

# `dash autoscale run`: every `autoscale.interval` seconds, for each scaled role with a
# `scale.schedule` or `scale.signal`, observe it, ask Dash::Autoscale::Policy, and carry the decision out
# through `dash scale set` (or replace an unreachable member, or signal a worker ladder's
# workers per host) under the deploy lock - never by building a join itself.
#
# Its state lives on the state host (Dash::Autoscale::StateStore) and is read at the
# start of every tick, so a restart or a `--once` run from cron behaves like the long-lived
# loop. The heartbeat is the lease: a second controller refuses to start while it is
# alive, and this one stops when it names another controller.
#
# A failure in one role becomes that role's `action_failed` (or `lock_busy`) hold and the
# tick moves on. A tick that fails as a whole (the state host down) is reported and the
# loop goes on; only a lost lease or a deploy.yml that no longer loads stops it.
class Dash::Autoscale::Controller
  include SSHKit::DSL

  DECISION_LOG_LIMIT = 10_000
  TRIM_CHECK_INTERVAL = 3600

  # One scaled role on one tick: the state it is carried in, how it was evaluated, and
  # what was decided (or what became of the decision once carried out).
  Entry = Struct.new(:role, :state, :evaluation, :decision, keyword_init: true)

  attr_reader :id, :metrics, :cli

  # `cli` reconfigures DASH, runs `dash scale set`, replaces members and prints - see
  # Dash::Cli::Autoscale.
  # `reader` reads the signals and guards, over connections the controller closes when it
  # stops - see Dash::Autoscale::Reader.
  def initialize(cli:, clock: -> { Time.now.utc }, sleeper: ->(seconds) { sleep seconds }, dry_run: false, takeover: false,
    interval: nil, mode: "loop", recorder: nil, metrics: Dash::Autoscale::Metrics.new, reader: Dash::Autoscale::Reader.new)
    @cli, @clock, @sleeper = cli, clock, sleeper
    @dry_run, @takeover, @interval, @mode = dry_run, takeover, interval, mode
    @recorder, @metrics, @reader = recorder, metrics, reader
    @id = SecureRandom.hex(8)
    @stopping = false
  end

  def dry_run?
    @dry_run
  end

  def interval
    @interval || DASH.config.autoscale.interval
  end

  # The roles the controller owns the count of: scaled, with a schedule or a signal, within --roles.
  def roles
    (DASH.specific_roles || DASH.config.roles).select(&:controlled?)
  end

  # Claims the lease, unless another controller's is alive.
  def start
    cli.reconfigure!
    raise ArgumentError, "No scaled role in scope has a scale/schedule or a scale/signal, so there is nothing for the controller to do" if roles.empty?

    @started_at = @clock.call
    return if dry_run?

    # Raised out here: SSHKit would wrap anything raised inside `on`.
    lease = with_store { |store| store.ensure_directory; Dash::Autoscale::Lease.new(store.heartbeat, now: @started_at) }
    if lease.held_by_another?(id) && !@takeover
      raise Dash::Autoscale::LeaseHeld, "Another autoscale controller is running: #{lease.describe}. Stop it, or start this one with --takeover"
    end

    @role_names = roles.map(&:name)
    with_store { |store| store.write_heartbeat(heartbeat(@started_at)) }
  end

  def run
    start

    until @stopping
      tick_started = @clock.call
      tick_reporting_failure
      wait_until(tick_started + interval)
    end
  ensure
    release
  end

  # From a signal handler: only a flag, the current tick (and a join in flight) finishes.
  def stop!
    @stopping = true
  end

  def stopping?
    @stopping
  end

  def tick
    started = monotonic
    now = @clock.call
    cli.reconfigure!

    heartbeat, state, pauses = read_state
    ensure_lease(heartbeat)

    entries = roles.map { |role| evaluate(role, now, state, pauses) }
    unless dry_run?
      acting = entries.any? { |entry| !entry.decision.hold? }
      keeping_heartbeat { execute(entries) } if acting
      persist(entries, state, now)
    end

    decisions = entries.map(&:decision)
    @metrics.record_tick(decisions: decisions, at: @clock.call, duration: monotonic - started,
      members: entries.to_h { |entry| [ entry.role.name, entry.evaluation&.observation&.pool.to_a.map(&:state) ] })
    @recorder&.record(now, decisions)
    decisions.each { |decision| cli.report decision.summary, (:red if decision.error) }
    decisions
  end

  # Closes the signal connections and marks the heartbeat stopped, so the next controller
  # does not wait out a stale lease - unless another controller holds it by now.
  def release
    @reader.close
    return if dry_run? || @started_at.nil?

    with_store { |store| store.write_heartbeat_if_held(id, heartbeat(@last_tick_at || @started_at).merge(stopped_at: @clock.call)) }
  rescue StandardError => e
    cli.report "Could not mark the autoscale controller stopped: #{e.class}: #{e.message}", :yellow
  end

  private
    def tick_reporting_failure
      tick
    rescue Dash::Autoscale::LeaseLost, Dash::ConfigurationError
      raise
    rescue StandardError => e
      cli.report "Autoscale tick failed: #{e.class}: #{e.message}", :red
    end

    def wait_until(deadline)
      while !@stopping && (remaining = deadline - @clock.call) > 0
        @sleeper.call([ remaining, 1 ].min)
      end
    end

    def read_state
      quietly do
        with_store { |store| [ store.heartbeat, store.state, store.pauses ] }
      end
    end

    def ensure_lease(heartbeat)
      return if dry_run? || heartbeat["controller_id"].blank? || heartbeat["controller_id"] == id

      raise Dash::Autoscale::LeaseLost, "Another autoscale controller took over: #{Dash::Autoscale::Lease.new(heartbeat, now: @clock.call).describe}"
    end

    def evaluate(role, now, state, pauses)
      entry = Entry.new(role: role, state: Dash::Autoscale::RoleState.from(state.dig("roles", role.name)))
      entry.evaluation = Dash::Autoscale::Evaluation.new(role: role, now: now, state: entry.state, pause: Dash::Autoscale::Pause.from(pauses[role.name]),
        observation: quietly { Dash::Autoscale::Observation.take(role) }, reader: @reader)
      entry.decision = quietly { entry.evaluation.decide }
      entry
    rescue StandardError => e
      entry.evaluation = nil
      entry.decision = Dash::Autoscale::Decision.new(role: role.name, action: "hold", reasons: [ "action_failed" ], at: now, error: "#{e.class}: #{e.message}")
      entry
    end

    # Taking the deploy lock first ensures the run directory on every host of the app, and
    # a host that did not answer this tick would fail that for every role. The hosts this
    # tick saw down are skipped for it (the trick Dash::Cli::Scale#replace_unreachable uses
    # for its own member).
    def execute(entries)
      skipped = entries.flat_map { |entry| entry.evaluation&.observation&.unread_hosts.to_a }.uniq - DASH.run_directory_ensured_on
      DASH.run_directory_ensured_on.concat(skipped)

      entries.each { |entry| entry.decision = carry_out(entry) unless entry.decision.hold? }
    ensure
      skipped&.each { |host| DASH.run_directory_ensured_on.delete(host) }
    end

    # A join can take minutes (lock wait, boot_timeout, the app's boot). The heartbeat keeps
    # beating meanwhile, so the lease stays alive and status does not read the controller as
    # stuck exactly while it scales. A beat that finds another controller's id stops beating.
    def keeping_heartbeat
      done = false
      beat = Thread.new do
        until done
          Kernel.sleep(interval)
          break if done || !beat_heartbeat
        end
      end

      yield
    ensure
      done = true
      beat&.wakeup if beat&.alive?
      # A beat still writing should land before anything after it (the tick's own heartbeat,
      # or release's stopped_at), but a write that hangs must not hold the tick: past two
      # intervals the beat is killed.
      beat.kill unless beat.nil? || beat.join(2 * interval)
    end

    def beat_heartbeat
      with_store { |store| store.write_heartbeat_if_held(id, heartbeat(@clock.call)) }
    rescue StandardError
      true # a missed beat is retried on the next one
    end

    def carry_out(entry)
      role, decision, observation = entry.role, entry.decision, entry.evaluation.observation

      case decision.action
      when "scale_out", "scale_in"
        cli.invoke_scale_set(role, decision.to)
        entry.state.scaled(decision.action, now: @clock.call)
        record_joins(entry, observation.member_hosts) if decision.action == "scale_out"
      when *Dash::Autoscale::Decision::WORKER_ACTIONS
        targets = decision.inputs[:workers_targets]
        cli.invoke_scale_workers(role, targets, forget: targets.select { |host, count| count == decision.inputs.dig(:workers, host, :base) }.keys)
        entry.state.scaled(decision.action, now: @clock.call)
      when "replace_member"
        member = observation.members.find { |candidate| candidate.host == decision.member_host }
        cli.replace_member(role, member, count: decision.from)
        entry.state.forget(member.host)
      end

      decision
    rescue Dash::Cli::LockError => e
      failed(decision, "lock_busy", e.message)
    rescue StandardError => e
      # A worker step is relative to what runs: signals may have gone out to some hosts
      # (or a worker still exits slowly), so the cooldown starts anyway, or the next tick
      # would step again from a half-changed count.
      entry.state.scaled(decision.action, now: @clock.call) if Dash::Autoscale::Decision::WORKER_ACTIONS.include?(decision.action)
      failed(decision, "action_failed", "#{e.class}: #{e.message}")
    end

    # The members a scale-out powered on warm up from now. Members someone else joined are
    # not known to be warming, so they never hold a scale-in.
    #
    # The scale-out already happened, so a pool that cannot be read now is only reported:
    # the members it joined go without a warmup rather than the action being logged failed.
    def record_joins(entry, before)
      DASH.config.pool.refresh!
      entry.state.joined_at(entry.role.active_members.map(&:host) - before, now: @clock.call)
    rescue StandardError => e
      cli.report "#{entry.role}: scaled out, but the members it joined could not be read for their warmup (#{e.class}: #{e.message})", :yellow
    end

    # The hold counts containers, whatever the failed action counted.
    def failed(decision, reason, message)
      count = decision.inputs.fetch(:current, decision.from)

      Dash::Autoscale::Decision.new(role: decision.role, action: "hold", from: count, to: count, reasons: [ reason ],
        inputs: decision.inputs.merge(attempted: { action: decision.action, to: decision.to, replace: decision.member_host,
          workers: decision.inputs[:workers_targets] }.compact),
        eligible_at: decision.eligible_at, at: decision.at, error: message)
    end

    def persist(entries, state, now)
      logged = entries.select { |entry| entry.state.log?(entry.decision) }.each { |entry| entry.state.logged(entry.decision) }.map(&:decision)
      roles_state = state.fetch("roles", {}).merge(entries.to_h { |entry| [ entry.role.name, entry.state.to_h ] })
      checked_at = Dash::Autoscale::Timestamp.parse(state["decisions_checked_at"])
      check = checked_at.nil? || now - checked_at >= TRIM_CHECK_INTERVAL

      # The heartbeat first, and only while it still names this controller: one command on
      # the host checks and writes, so a takeover since the tick started (or while it acted)
      # is never overwritten, and its state is left to the controller that took over.
      beat_at = @clock.call
      held = quietly { with_store { |store| store.write_heartbeat_if_held(id, heartbeat(beat_at)) } }
      # Only a heartbeat naming another controller is a lost lease; a write that failed
      # raised above and is this tick's failure, which the loop survives.
      raise Dash::Autoscale::LeaseLost, "Another autoscale controller took over while this one ticked" unless held

      @last_tick_at = beat_at
      quietly do
        with_store do |store|
          store.append_decisions(logged)
          trim(store) if check
          updated = state.merge("roles" => roles_state, "decisions_checked_at" => Dash::Autoscale::Timestamp.dump(check ? now : checked_at))
          store.write_state(updated) unless updated == state
        end
      end
    end

    def trim(store)
      store.trim_decisions(keep: DECISION_LOG_LIMIT) if store.decision_count > DECISION_LOG_LIMIT
    end

    def heartbeat(last_tick_at)
      { controller_id: id, hostname: Socket.gethostname, pid: Process.pid, version: Dash::VERSION, mode: @mode,
        started_at: @started_at, last_tick_at: last_tick_at, interval: interval, roles: @role_names }
    end

    def with_store(&block)
      result = nil
      on(Dash::Autoscale::StateStore.host) { result = block.call(Dash::Autoscale::StateStore.new(self)) }
      result
    end

    # The controller reads every host every tick; those reads print only with --verbose.
    def quietly(&block)
      DASH.verbosity == :debug ? block.call : DASH.with_verbosity(:error, &block)
    end

    def monotonic
      Process.clock_gettime(Process::CLOCK_MONOTONIC)
    end
end
