# The workers rung of the autoscaler for one role: from what each host's containers run now
# (`live`, one count per container), the count a deploy computes there (`base`), the most
# the host fits with old and new containers side by side (`ceiling`), and how many more
# workers fit what it has free right now (`room`, nil when that is not checked), the
# per-container count each host steps to. Pure: Dash::Autoscale::Policy decides with it,
# Dash::Autoscale::Simulation replays with it.
#
# A host steps up only while every container is below its ceiling, to the highest count
# plus `step`; a host above it (a container step lowered the fit under its workers) counts
# as at it, so a scale-out never sends a worker away. A host steps down only while every
# container is above its base, to the lowest count less `step`. A container whose workers
# could not be counted (no count, or 0: nothing matched `process_pattern`) makes its host
# unread. A host with no container is left out.
class Dash::Autoscale::WorkerLadder
  attr_reader :hosts, :step

  # `hosts`: { host => { live: [Integer] or nil, base:, ceiling:, room: } }
  def initialize(hosts, step:)
    @hosts, @step = hosts.to_h, step
  end

  def unread
    @unread ||= hosts.select { |_, host| host[:live].nil? || host[:live].any? { |count| !count.is_a?(Integer) || count <= 0 } }.keys
  end

  # { host => count } for every host that can take more workers now.
  def out_targets
    @out_targets ||= stepping_up.except(*refused.keys)
  end

  # { host => { target:, added:, room: } } for the hosts below their ceiling whose free
  # memory does not hold the workers a step adds: they stay at their count.
  def refused
    @refused ||= stepping_up.filter_map do |name, target|
      host = hosts[name]
      added = host[:live].sum { |count| target - count }
      [ name, { target: target, added: added, room: host[:room] } ] if host[:room] && added > host[:room]
    end.to_h
  end

  # { host => count } for every host that can give workers back.
  def in_targets
    @in_targets ||= counted.filter_map do |name, host|
      [ name, [ host[:live].min - step, host[:base] ].max ] if host[:live].min > host[:base]
    end.to_h
  end

  private
    def stepping_up
      @stepping_up ||= counted.filter_map do |name, host|
        [ name, [ host[:live].max + step, host[:ceiling] ].min ] if host[:live].max < host[:ceiling]
      end.to_h
    end

    def counted
      hosts.reject { |name, host| unread.include?(name) || host[:live].empty? }
    end
end
