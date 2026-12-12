# What the controller decided for one scaled role on one tick: the action, the container
# count it goes from and to, the reason codes, and every input the policy used. The reason
# and action codes are stable - the decision log, the metrics and the MCP tools all use them.
#
# On a scale_out or scale_in the reasons name what set the target the role moves toward:
# `schedule_floor` (a window), `at_min` (scale min × replicas min), plus `at_max` when the
# target was capped. A scale_in step that stops short of the target still names the target.
# A signal-driven step names its signal instead: `above_threshold` or `below_threshold`.
#
# A worker ladder's `scale_out_workers` and `scale_in_workers` count workers per container
# in `from` and `to`, each host's own target in `inputs[:workers_targets]`, and name the rung:
# `workers_below_ceiling` (the workers rung moved, or held: every host below its ceiling
# lacked the free memory), `workers_at_ceiling` (every host was at it, so containers moved),
# `workers_above_base` (scale-in reached the workers rung).
Dash::Autoscale::Decision = Struct.new(:role, :action, :from, :to, :reasons, :inputs, :eligible_at, :at, :error, keyword_init: true) do
  def initialize(reasons: [], inputs: {}, **attributes)
    super
  end

  # Times as ISO 8601 in UTC, symbols as strings, all the way down - what JSON, the MCP
  # tools and the decision log carry.
  def self.json_safe(value)
    case value
    when Hash then value.to_h { |key, item| [ key, json_safe(item) ] }
    when Array then value.map { |item| json_safe(item) }
    when Time, ActiveSupport::TimeWithZone then value.utc.iso8601
    when Symbol then value.to_s
    when Exception then value.message
    else value
    end
  end

  def hold?
    action == "hold"
  end

  # The member a `replace_member` decision takes out.
  def member_host
    inputs[:replace]
  end

  def to_h
    Dash::Autoscale::Decision.json_safe(super)
  end

  # One log line: `payments: scale_out 4 -> 10 (schedule_floor: window "0 22 1,15 * *" min 10)`.
  def summary
    counts = case action
    when "hold" then "at #{from.nil? ? "?" : from}"
    when "replace_member" then member_host
    when *Dash::Autoscale::Decision::WORKER_ACTIONS then "#{from} -> #{to} workers per container"
    else "#{from} -> #{to}"
    end

    "#{role}: #{action} #{counts} (#{reasons.map { |reason| note(reason) }.join(", ")})"
  end

  private
    # `above_threshold: 12.4 > 10 for 45s`, or `... until <time>` while it has not been long enough.
    def threshold(reason)
      above = reason == "above_threshold"
      since = inputs[above ? :above_since : :below_since]
      text = "#{reason}: #{inputs.dig(:signal, :value)} #{above ? ">" : "<"} #{inputs[above ? :up_above : :down_below]}"

      if hold? && eligible_at
        "#{text} until #{eligible_at.utc.iso8601}"
      elsif since
        "#{text} for #{(at - since).round}s"
      else
        text
      end
    end

    def steps(&block)
      inputs[:workers_targets].to_h.map(&block)
    end

    def live(host)
      Array(inputs.dig(:workers, host, :live))
    end

    # The hosts below their ceiling whose free memory did not hold the workers a step adds.
    def refusals
      inputs[:workers_refused].to_h.map do |host, refused|
        "#{host} held at #{live(host).max}: #{refused[:added]} more #{"worker".pluralize(refused[:added])}, " \
          "#{refused[:room]} #{refused[:room] == 1 ? "fits" : "fit"} free memory"
      end
    end

    def note(reason)
      case reason
      when "schedule_floor"
        window = inputs[:windows].to_a.max_by { |candidate| candidate[:min] }
        window ? %(#{reason}: window "#{window[:cron]}" min #{window[:min]}) : reason
      when "cooldown", "warming_up", "member_unreachable", "paused"
        eligible_at ? "#{reason} until #{eligible_at.utc.iso8601}" : reason
      when "above_threshold", "below_threshold"
        threshold(reason)
      when "held_by_guard"
        "#{reason}: #{inputs[:held_by]}"
      when "workers_below_ceiling"
        moves = steps { |host, target| "#{host} #{live(host).max} -> #{target} of #{inputs.dig(:workers, host, :ceiling)}" }
        "#{reason}: #{[ *moves, *refusals ].join("; ")}"
      when "workers_above_base"
        "#{reason}: #{steps { |host, target| "#{host} #{live(host).min} -> #{target}, base #{inputs.dig(:workers, host, :base)}" }.join("; ")}"
      else
        error ? "#{reason}: #{error}" : reason
      end
    end
end

Dash::Autoscale::Decision::WORKER_ACTIONS = %w[ scale_out_workers scale_in_workers ].freeze
Dash::Autoscale::Decision::ACTIONS = (%w[ scale_out scale_in ] + Dash::Autoscale::Decision::WORKER_ACTIONS + %w[ replace_member hold ]).freeze
Dash::Autoscale::Decision::REASONS = %w[
  schedule_floor at_min at_max at_target cooldown warming_up paused lock_busy
  member_unreachable host_unreachable pool_unreadable action_failed
  above_threshold below_threshold held_by_guard missing_data
  workers_below_ceiling workers_at_ceiling workers_above_base
].freeze
