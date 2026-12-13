# What one scaled role looks like right now: how many of its containers run, which members
# are started, which hosts did not answer, or the provider error when its pool could not be
# read. One `docker ps` per host through Dash::Diagnostics::Scale, so one unreachable host
# makes the role hold instead of failing the tick.
#
# A host that does not answer is either a started member (the controller may replace it
# after `scale.boot_timeout`) or a baseline host (never touched: the role holds).
#
# A worker ladder (Dash::Configuration::Role#workers_ladder?) also keeps, per host that runs
# a container of it, what Dash::Autoscale::WorkerLadder climbs on - from the same read:
# - live: each container's workers (Puma's worker target from a fresh cluster-mode dash-puma
#   file, the count the signals move, else as `docker top` counts them), nil when it could not;
# - base: the count a deploy computes there (CPUs × per_cpu, within the fit and the bounds),
#   nil when its CPUs (or, with a memory budget, its memory) could not be read: a deploy
#   would fall back to min, which is no base to scale in to;
# - ceiling: workers max, or the overlap-aware fit when lower, never under base; nil with base;
# - room: how many more workers its free memory holds now, nil when that is not checked.
class Dash::Autoscale::Observation
  attr_reader :role, :current, :pool, :pool_error, :unreadable_baseline, :unreachable_members, :workers

  def self.take(role)
    status = Dash::Diagnostics::Scale.new(roles: [ role ]).to_h[:roles].first
    return new(role: role, pool_error: status[:error]) if status[:error]

    unread = status[:unread].to_h { |host| [ host[:host], host[:error] ] }
    baseline = unread.slice(*role.baseline_hosts)

    new(role: role, current: status[:total], pool: role.members, unreadable_baseline: baseline,
      unreachable_members: unread.except(*baseline.keys), workers: workers(role, status))
  end

  def self.workers(role, status)
    return unless role.workers_ladder?

    plans = status.dig(:workers, :hosts).to_h
    status[:hosts].filter_map do |host, replicas|
      next if replicas.empty?

      plan = plans.fetch(host)
      sized = plan[:cpus] && (plan[:memory_bytes] || !role.workers.memory?)
      base = plan[:computed] if sized
      [ host, { live: replicas.map { |replica| settled(replica) }, base: base,
        ceiling: ([ [ role.workers.max, plan[:fit] ].compact.min, base ].max if base), room: plan[:growth_room] } ]
    end.to_h
  end

  # A container's workers for the ladder to step from: Puma's own target with a fresh
  # cluster-mode dash-puma file, which is what the signals move (Dash::Cli::Scale::WorkersSignal), so a
  # step taken mid-change (a worker booting or exiting) is never applied twice; booted and
  # target are the same once it settles. The counted workers without one, and nil
  # whenever those could not be counted: a stats file never vouches for a host whose
  # containers could not be listed.
  def self.settled(replica)
    replica[:target] || replica[:workers] unless replica[:workers].nil?
  end

  # `pool` is every member of the role, whatever its state.
  def initialize(role:, current: nil, pool: [], pool_error: nil, unreadable_baseline: {}, unreachable_members: {}, workers: nil)
    @role, @current, @pool, @pool_error = role, current, pool, pool_error
    @unreadable_baseline, @unreachable_members = unreadable_baseline, unreachable_members
    @workers = workers
  end

  # The started members.
  def members
    pool.select(&:started?)
  end

  def member_hosts
    members.map(&:host)
  end

  # Every host of the role that did not answer.
  def unread_hosts
    unreadable_baseline.keys + unreachable_members.keys
  end
end
