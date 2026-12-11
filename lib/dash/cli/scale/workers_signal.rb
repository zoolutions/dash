# Changes the worker count of the running containers of a role on its hosts with the app
# server's own signals: `signals/up` or `signals/down` to each container's master, once per
# worker of difference, then a wait on the host until `docker top` shows the count. No
# second container starts, so the host never holds old and new at once.
#
# Exactly the difference is sent, never more while waiting: Puma's TTOU lowers its target
# at once while the worker takes its time to exit, so a resend would overshoot. A container
# whose workers cannot be counted (none match `process_pattern`) or that does not reach the
# count in time leaves its host to Dash::Cli::Scale::WorkersReboot. A host that reaches it
# records the count, so the next deploy boots with it.
class Dash::Cli::Scale::WorkersSignal
  attr_reader :role, :count, :timeout, :cli

  def initialize(cli, role, count:, timeout:)
    @cli = cli
    @role = role
    @count = count
    @timeout = timeout
  end

  # Checks that the workers to add fit what each host of { host => { container => version } }
  # has free: raises Dash::Cli::BootError before anything is signalled or any hook runs,
  # unless `boot/memory_check: warn`.
  def preflight!(containers_by_host)
    snapshots = {}
    mutex = Mutex.new
    role = self.role

    cli.on_hosts(containers_by_host.keys) do |host|
      snapshot = Dash::Cli::App::WorkerPlan.snapshot(self, role, host)
      mutex.synchronize { snapshots[host.to_s] = snapshot }
    end

    containers_by_host.each do |host, containers|
      plan = Dash::Cli::App::WorkerPlan.new(role, host, replicas: containers.size, stats: snapshots[host].stats)
      plan.check_growth!(added(containers.keys, snapshots[host].counts)).each { |warning| cli.report warning, :yellow }
    end
  end

  # The hosts that did not reach the count, out of { host => { container => version } }.
  def run(containers_by_host)
    unanswered = []
    mutex = Mutex.new
    signal = self

    cli.on_hosts(containers_by_host.keys) do |host|
      reached = signal.on_host(self, host.to_s, containers_by_host.fetch(host.to_s).keys)
      mutex.synchronize { unanswered << host.to_s } unless reached
    end

    containers_by_host.keys & unanswered
  end

  # Whether every listed container on the host now runs `count` workers; one that does
  # records it on the host. The live count is read again here, after the pre-hook, so the
  # signals go by what runs right now.
  def on_host(sshkit, host, containers)
    app = DASH.app(role: role, host: host)
    live = Dash::Commands::App.worker_counts(sshkit.capture_with_info(*app.worker_processes), pattern: role.workers.process_pattern)

    containers.all? { |container| change(sshkit, app, host, container, live[container].to_i) }.tap do |reached|
      sshkit.execute(*app.write_workers_record(count)) if reached
    end
  end

  private
    # The workers the signals add on a host: an uncountable container is re-booted instead,
    # with its own preflight.
    def added(containers, live)
      containers.sum { |container| live[container].to_i.positive? ? [ count - live[container], 0 ].max : 0 }
    end

    def change(sshkit, app, host, container, current)
      if current.zero?
        sshkit.warn "No process of #{container} on #{host} matches \"#{role.workers.process_pattern}\", so its workers cannot be counted"
        return false
      end

      return true if current == count

      signal = count > current ? role.workers.signal_up : role.workers.signal_down
      return false unless send_signals(sshkit, app, host, container, signal, (count - current).abs)

      reached = Integer(sshkit.capture_with_info(*app.wait_for_workers(container: container, count: count, timeout: timeout)).strip, 10, exception: false)
      if reached == count
        sshkit.info "#{container} on #{host}: #{current} → #{count} workers"
        true
      else
        sshkit.warn "#{container} on #{host} runs #{reached || "an unknown number of"} workers #{timeout}s after #{(count - current).abs} #{signal}, not #{count}#{master_hint(reached, current)}"
        false
      end
    end

    # A PID 1 that took the signals and changed nothing is most likely a supervisor the
    # image's own CMD runs, which dash cannot see in deploy.yml.
    def master_hint(reached, current)
      if role.workers.master == "pid1" && reached == current
        "; if PID 1 is a supervisor (the image's CMD runs Thruster or tini), set workers/master: child"
      end
    end

    # A signal that cannot be delivered (the container is gone, or `master: child` found
    # no child of PID 1) leaves the host to a re-boot.
    def send_signals(sshkit, app, host, container, signal, times)
      times.times { sshkit.execute(*app.signal_master(signal, container: container)) }
      true
    rescue SSHKit::Command::Failed => e
      sshkit.warn "Could not send #{signal} to #{container} on #{host}: #{e.message.strip}"
      false
    end
end
