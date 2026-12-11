# Changes the worker count of the running containers of a role on its hosts with the app
# server's own signals: `signals/up` or `signals/down` to each container's master, once per
# worker of difference, then a wait on the host until `docker top` shows the count. No
# second container starts, so the host never holds old and new at once.
#
# Exactly the difference is sent, never more while waiting: Puma's TTOU lowers its target
# at once while the worker takes its time to exit, so a resend would overshoot. A container
# whose workers cannot be counted (none match `process_pattern`) or that does not reach the
# count in time leaves its host to Dash::Cli::Scale::WorkersReboot.
class Dash::Cli::Scale::WorkersSignal
  attr_reader :role, :count, :timeout, :cli

  def initialize(cli, role, count:, timeout:)
    @cli = cli
    @role = role
    @count = count
    @timeout = timeout
  end

  # { host => { container => version } } of the running containers in, the hosts that did
  # not reach the count out.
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

  # Whether every listed container on the host now runs `count` workers.
  def on_host(sshkit, host, containers)
    app = DASH.app(role: role, host: host)
    live = Dash::Commands::App.worker_counts(sshkit.capture_with_info(*app.worker_processes), pattern: role.workers.process_pattern)

    containers.all? { |container| change(sshkit, app, host, container, live[container].to_i) }
  end

  private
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
        sshkit.warn "#{container} on #{host} runs #{reached || "an unknown number of"} workers #{timeout}s after #{(count - current).abs} #{signal}, not #{count}"
        false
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
