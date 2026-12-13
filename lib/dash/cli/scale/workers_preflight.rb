# The memory check `dash scale workers` runs on every host before its pre-hook, so a change
# a host cannot hold fails before anything happens. By signal, only the workers it adds
# need memory (the containers keep running); by re-boot (`signals: false`), the new
# containers need it all, the way a deploy's preflight counts them. Raises
# Dash::Cli::BootError on a shortfall unless `boot/memory_check: warn`, and on a host whose
# containers cannot be listed.
class Dash::Cli::Scale::WorkersPreflight
  attr_reader :role, :count, :cli

  def initialize(cli, role, count:)
    @cli = cli
    @role = role
    @count = count
  end

  # { host => { container => version } } of the running containers.
  def run!(containers_by_host)
    snapshots = capture(containers_by_host.keys)

    containers_by_host.each do |host, containers|
      check(host, containers.keys, snapshots.fetch(host)).each { |warning| cli.report warning, :yellow }
    end
  end

  private
    # Locals, not readers: the block runs inside the SSHKit backend, as its `self`.
    def capture(hosts)
      snapshots = {}
      mutex = Mutex.new
      role = self.role

      cli.on_hosts(hosts) do |host|
        snapshot = Dash::Cli::App::WorkerPlan.snapshot(self, role, host, puma: true)
        mutex.synchronize { snapshots[host.to_s] = snapshot }
      end

      snapshots
    end

    def check(host, containers, snapshot)
      raise Dash::Cli::BootError, "Could not list the containers of #{role} on #{host}, so their workers cannot be counted" if snapshot.counts.nil?

      plan = Dash::Cli::App::WorkerPlan.new(role, host, replicas: containers.size, stats: snapshot.stats, requested: count)
      role.workers.signals? ? plan.check_growth!(added(containers, snapshot)) : plan.check_memory!
    end

    # The workers the signals add on a host, counted the way WorkersSignal counts what they
    # change: an uncountable container is re-booted instead, with its own preflight.
    def added(containers, snapshot)
      containers.sum do |container|
        current = snapshot.signalled(container).to_i
        current.positive? ? [ count - current, 0 ].max : 0
      end
    end
end
