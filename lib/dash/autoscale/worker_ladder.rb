# The workers rung of the autoscaler for one role: from what each host's containers run now
# (`live`, one count per container), the count a deploy computes there (`base`), the most
# the host fits with old and new containers side by side (`ceiling`), and how many more
# workers fit what it has free right now (`room`, nil when that is not checked), the
# per-container count each host steps to. Pure: Dash::Autoscale::Policy decides with it,
# Dash::Autoscale::Simulation replays with it.
#
# Every container of a host goes to one count. A host steps up while its lowest container is
# below the ceiling: its lowest count plus `step`, at least its highest, at most the ceiling.
# A host with a container above the ceiling (a container step lowered the fit under its
# workers) counts as at it, so a scale-out never sends a worker away. A host steps down
# while its highest container is above its base: its highest count less `step`, at most its
# lowest, never below base. A host whose containers run different counts (a step that half
# failed) so always moves toward one count. A container whose workers could not be counted
# (no count, or 0: nothing matched `process_pattern`), or a host without a base or a ceiling
# (its CPUs or memory unread), makes the host unread. A host with no container is left out.
class Dash::Autoscale::WorkerLadder
  attr_reader :hosts, :step

  # `hosts`: { host => { live: [Integer] or nil, base:, ceiling:, room: } }
  def initialize(hosts, step:)
    @hosts, @step = hosts.to_h, step
  end

  def unread
    @unread ||= hosts.select do |_, host|
      host[:base].nil? || host[:ceiling].nil? || host[:live].nil? || host[:live].any? { |count| !count.is_a?(Integer) || count <= 0 }
    end.keys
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
      live = host[:live]
      [ name, [ [ live.max - step, live.min ].min, host[:base] ].max ] if live.max > host[:base]
    end.to_h
  end

  private
    def stepping_up
      @stepping_up ||= counted.filter_map do |name, host|
        live = host[:live]
        [ name, [ [ live.min + step, live.max ].max, host[:ceiling] ].min ] if live.min < host[:ceiling] && live.max <= host[:ceiling]
      end.to_h
    end

    def counted
      hosts.reject { |name, host| unread.include?(name) || host[:live].empty? }
    end
end
