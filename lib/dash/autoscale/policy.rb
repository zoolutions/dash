require "active_support/core_ext/time"

# What the controller should do with one scaled role, now. Pure: every input is handed in -
# the clock, the running count, the history of past actions, pauses, which members are
# warming up or unreachable - and `decide` returns one Dash::Autoscale::Decision. No SSH, no
# provider call, no clock of its own.
#
# The floor is scale min × replicas min, raised by any active schedule window, never above
# scale max × replicas max. Below it the role scales out straight to it, whatever else holds.
#
# A role without a signal returns to its floor: above it, it scales in by `scale.step` at
# most, once per `cooldown.down`, never while a member warms up. A role with a signal holds
# it inside its band instead: `up.for` above `up.above` scales out by a step (unless a guard
# holds, at max, or within `cooldown.up` of the last scale-out); `down.for` below
# `down.below` scales in by a step, by the same rules as a return to the floor; inside the
# band, or without a sample, it holds. Counts are containers; Dash::Cli::Scale::HostPlan
# turns them into hosts.
#
# A worker ladder (Dash::Configuration::Role#workers_ladder?) climbs a cheaper rung first:
# above the band it raises the workers of each container on the hosts below their ceiling
# (`scale_out_workers`, Dash::Autoscale::WorkerLadder), and adds containers only once every
# host is at it. Below the band it takes containers away down to the floor first, then
# workers down to each host's base (`scale_in_workers`). Both rungs share the band, the
# guards, the cooldowns and the warmup. Workers that cannot be counted hold the role.
class Dash::Autoscale::Policy
  attr_reader :role, :now, :current

  # history:             { last_scale_out_at:, last_scale_in_at: }
  # paused_until:        nil, a Time, or :indefinite
  # warming:             { member host => joined at }
  # unreachable:         { member host => unreachable since }
  # unreadable_baseline: { baseline host => error (an exception or its message) }
  # pool_error:          the provider's error (an exception or its message) when the pool could not be read
  # signal:              this tick's Dash::Autoscale::Sample of the role's signal (a role with one)
  # guards:              this tick's Dash::Autoscale::Guard::Readings
  # breach:              { above_since:, below_since: } from Dash::Autoscale::RoleState#breach
  # workers:             a worker ladder's { host => { live:, base:, ceiling:, room: } } (Dash::Autoscale::Observation#workers), nil when unread
  def initialize(role:, now:, time_zone:, current:, history: {}, paused_until: nil, warming: {}, unreachable: {}, unreadable_baseline: {}, pool_error: nil,
    signal: nil, guards: [], breach: {}, workers: nil)
    @role, @scale = role, role.scale
    @now, @time_zone, @current = now, time_zone, current
    @history, @paused_until, @warming, @unreachable = history, paused_until, warming, unreachable
    @unreadable_baseline, @pool_error = unreadable_baseline, pool_error
    @signal, @guards, @breach = signal, guards, breach
    @workers = workers
  end

  def decide
    return hold("pool_unreadable", error: message(@pool_error)) if @pool_error
    return hold("paused", eligible_at: (@paused_until unless @paused_until == :indefinite)) if paused?
    return hold("host_unreachable", error: @unreadable_baseline.map { |host, error| "#{host}: #{message(error)}" }.join("; ")) if @unreadable_baseline.any?
    return unreachable_member if @unreachable.any?

    if current < floor
      decision("scale_out", to: floor, reasons: floor_reasons)
    elsif @scale.signal?
      reactive
    elsif current > floor
      scale_in
    else
      hold("at_target")
    end
  end

  def floor
    @floor ||= [ [ @scale.min_count, *active_windows.map { |window| window[:min] } ].max, @scale.max_count ].min
  end

  private
    def paused?
      @paused_until == :indefinite || (@paused_until && now < @paused_until)
    end

    # One member per tick, the longest unreachable first, once it has had boot_timeout to
    # answer and is past its warmup.
    def unreachable_member
      eligible_at = @unreachable.to_h { |host, since| [ host, [ since + @scale.boot_timeout, warmup_ends_at(host) ].compact.max ] }
      ready = eligible_at.select { |_, at| now >= at }.keys

      if ready.any?
        decision("replace_member", to: current, reasons: [ "member_unreachable" ], replace: ready.min_by { |host| @unreachable[host] })
      else
        hold("member_unreachable", eligible_at: eligible_at.values.min)
      end
    end

    def scale_in(reasons = floor_reasons, bottom: floor)
      scaling_in { decision("scale_in", to: step_target(bottom), reasons: reasons) }
    end

    def scaling_in
      if warming_hosts.any?
        hold("warming_up", eligible_at: warming_hosts.map { |host| warmup_ends_at(host) }.max)
      elsif last_action_at && now < last_action_at + @scale.cooldown_down
        hold("cooldown", eligible_at: last_action_at + @scale.cooldown_down)
      else
        yield
      end
    end

    # At or above the floor, a signalled role follows its band - once it is within max: a
    # role left above it (max lowered under its count) steps down to max first.
    def reactive
      return scale_in([ "at_max" ], bottom: @scale.max_count) if current > @scale.max_count
      return hold("missing_data", error: "signal #{@scale.signal.source}: #{@signal&.error || "no value"}") if @signal.nil? || @signal.missing?
      return hold("missing_data", error: unread_workers) if unread_workers

      if (since = @breach[:above_since])
        eligible_at = since + @scale.up_for
        now >= eligible_at ? step_out : hold("above_threshold", eligible_at: eligible_at)
      elsif (since = @breach[:below_since]) && (current > floor || workers_in.any?)
        eligible_at = since + @scale.down_for
        now >= eligible_at ? step_in : hold("below_threshold", eligible_at: eligible_at)
      else
        hold("at_target")
      end
    end

    def step_out
      last_out = @history[:last_scale_out_at]
      workers_out = ladder&.out_targets.to_h

      if workers_out.empty? && ladder&.refused.present?
        hold("workers_below_ceiling", workers_refused: ladder.refused)
      elsif workers_out.empty? && (target = step_out_target).nil?
        hold("at_max")
      elsif (guard = @guards.find(&:holding?))
        hold("held_by_guard", error: (guard.describe if guard.sample.missing?), held_by: guard.describe)
      elsif last_out && now < last_out + @scale.cooldown_up
        hold("cooldown", eligible_at: last_out + @scale.cooldown_up)
      elsif workers_out.any?
        workers_decision("scale_out_workers", workers_out, reasons: [ "above_threshold", "workers_below_ceiling" ], workers_refused: ladder.refused.presence)
      else
        decision("scale_out", to: target, reasons: [ "above_threshold", *("workers_at_ceiling" if ladder) ])
      end
    end

    # Containers above the floor go first; then the workers above each host's base.
    def step_in
      if current > floor
        scale_in([ "below_threshold" ])
      else
        scaling_in { workers_decision("scale_in_workers", workers_in, reasons: [ "below_threshold", "workers_above_base" ]) }
      end
    end

    # A worker action: `from` and `to` count workers per container across the moving hosts,
    # the lowest they run to the highest they go to on scale-out, the highest to the lowest
    # on scale-in; each host's own target is in `workers_targets`.
    def workers_decision(action, targets, reasons:, **extra)
      live = targets.keys.flat_map { |host| @workers[host][:live] }
      from, to = action == "scale_out_workers" ? [ live.min, targets.values.max ] : [ live.max, targets.values.min ]

      Dash::Autoscale::Decision.new(role: role.name.to_s, action: action, from: from, to: to, reasons: reasons,
        inputs: inputs.merge(workers_targets: targets, **extra.compact), at: now)
    end

    def ladder
      return unless role.workers_ladder?

      @ladder ||= Dash::Autoscale::WorkerLadder.new(@workers.to_h, step: role.workers.step)
    end

    def workers_in
      ladder&.in_targets.to_h
    end

    # Why a worker ladder's counts cannot be used this tick, or nil.
    def unread_workers
      return unless role.workers_ladder?
      return "the workers of #{role} could not be read (a worker count, the CPUs or the memory)" if @workers.nil?

      "the workers of #{role} on #{ladder.unread.join(", ")} could not be read (a worker count, the CPUs or the memory), or Puma is still booting or stopping one" if ladder.unread.any?
    end

    # A step up, never above max, landing on a count the hosts can split: the nearest one
    # above, else the nearest one below that still adds a container. Nil at max.
    def step_out_target
      return if current >= @scale.max_count

      target = [ current + @scale.step, @scale.max_count ].min

      (target..@scale.max_count).find { |count| @scale.splittable?(count) } ||
        target.downto(current + 1).find { |count| @scale.splittable?(count) }
    end

    # A step down, never below `bottom` (the floor), landing on a count the hosts can split:
    # the nearest one above, else the nearest one below.
    def step_target(bottom = floor)
      target = [ bottom, current - @scale.step ].max

      (target...current).find { |count| @scale.splittable?(count) } ||
        target.downto(bottom).find { |count| @scale.splittable?(count) } || bottom
    end

    def floor_reasons
      reasons = [ active_windows.any? { |window| window[:min] > @scale.min_count } ? "schedule_floor" : "at_min" ]
      reasons << "at_max" if active_windows.any? { |window| window[:min] > @scale.max_count }
      reasons
    end

    def active_windows
      @active_windows ||= begin
        local = now.in_time_zone(@time_zone)

        @scale.schedule.filter_map do |window|
          if (started_at = window.started_at(local))
            window.to_h.merge(started_at: started_at.utc, ends_at: (started_at + window.duration).utc)
          end
        end
      end
    end

    def warming_hosts
      @warming_hosts ||= @warming.keys.select { |host| now < warmup_ends_at(host) }
    end

    def warmup_ends_at(host)
      @warming[host]&.+(@scale.warmup)
    end

    def last_action_at
      @history.values_at(:last_scale_out_at, :last_scale_in_at).compact.max
    end

    # Errors may come in as exceptions; a decision carries their message, which JSON can.
    def message(error)
      error.respond_to?(:message) ? error.message : error.to_s
    end

    def hold(reason, eligible_at: nil, error: nil, **extra)
      decision("hold", to: current, reasons: [ reason ], eligible_at: eligible_at, error: error, **extra)
    end

    def decision(action, to:, reasons:, eligible_at: nil, error: nil, **extra)
      Dash::Autoscale::Decision.new(role: role.name.to_s, action: action, from: current, to: to, reasons: reasons,
        inputs: inputs.merge(extra), eligible_at: eligible_at, at: now, error: error)
    end

    def inputs
      {
        current: current, floor: floor, min_count: @scale.min_count, max_count: @scale.max_count, step: @scale.step,
        cooldown_up: @scale.cooldown_up, cooldown_down: @scale.cooldown_down, warmup: @scale.warmup, boot_timeout: @scale.boot_timeout,
        windows: active_windows, last_scale_out_at: @history[:last_scale_out_at], last_scale_in_at: @history[:last_scale_in_at],
        warming: warming_hosts, unreachable: @unreachable, unreadable_baseline: @unreadable_baseline, paused_until: @paused_until
      }.merge(signal_inputs).merge(workers_inputs)
    end

    def workers_inputs
      role.workers_ladder? ? { workers: @workers, workers_step: role.workers.step } : {}
    end

    # Everything Dash::Autoscale::Simulation needs to replay the tick, for a role with a signal.
    def signal_inputs
      return {} unless @scale.signal?

      { signal: { source: @scale.signal.source, value: nil, at: nil, error: nil }.merge(@signal&.to_h || {}), guards: @guards.map(&:to_h),
        above_since: @breach[:above_since], below_since: @breach[:below_since],
        up_above: @scale.up_above, up_for: @scale.up_for, down_below: @scale.down_below, down_for: @scale.down_for }
    end
end
