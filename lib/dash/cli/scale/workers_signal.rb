# Changes the worker count of the running containers of a role on its hosts with the app
# server's own signals: `signals/up` or `signals/down` to each container's master, once per
# worker of difference, then a wait on the host until the count runs. No second container
# starts, so the host never holds old and new at once.
#
# With dash-puma (a fresh stats file in cluster mode) the difference is from Puma's own
# worker target and the wait is for booted workers; without it, both count the processes
# `docker top` shows matching `process_pattern`.
#
# Exactly the difference is sent, never more while waiting: Puma's TTOU lowers its target
# at once while the worker takes its time to exit, so a resend would overshoot. A container
# whose workers cannot be counted (none match `process_pattern`) or that does not reach the
# count in time leaves its host to Dash::Cli::Scale::WorkersReboot. A host that reaches it
# records the count, so the next deploy boots with it - or, among `forget` (the autoscaler
# back at the count a deploy computes), removes the record, so the next deploy sizes it afresh.
class Dash::Cli::Scale::WorkersSignal
  DEFAULT_TIMEOUT = 30

  attr_reader :role, :count, :timeout, :cli, :forget, :lowering

  def initialize(cli, role, count:, timeout:, forget: [])
    @cli = cli
    @role = role
    @count = count
    @timeout = timeout
    @forget = forget
    @lowering = []
    @mutex = Mutex.new
  end

  # The hosts that did not reach the count, out of { host => { container => version } }.
  # `lowering` then lists the hosts that had a container above it.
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
    processes, readings = Dash::Commands::App.split_puma_stats(sshkit.capture_with_info(*app.with_puma_stats(app.worker_processes)))
    counts = Dash::Commands::App.worker_counts(processes, pattern: role.workers.process_pattern)
    raise Dash::Cli::BootError, "Could not list the containers of #{role} on #{host}, so their workers cannot be counted" if counts.nil?

    live = Dash::Cli::App::WorkerPlan::Snapshot.new(recorded: nil, counts: counts, stats: {}, puma: Dash::PumaStats.capture(readings).to_h)

    @mutex.synchronize { @lowering << host } if containers.any? { |container| live.signalled(container).to_i > count }

    containers.all? { |container| change(sshkit, app, host, container, live.signalled(container).to_i, live.live(container).to_i) }.tap do |reached|
      if reached && forget.include?(host)
        Dash::Cli::App::WorkersRecord.remove(sshkit, app, role: role, host: host)
      elsif reached
        Dash::Cli::App::WorkersRecord.write(sshkit, app, role: role, host: host, count: count)
      end
    end
  end

  private
    # `current` is what the signals move (Puma's target with dash-puma), `booted` what runs
    # (its booted workers): a container whose target is the count already sends nothing,
    # but still waits for a worker that is booting. Only a container where neither counts
    # anything is uncountable.
    def change(sshkit, app, host, container, current, booted)
      if current.zero? && booted.zero?
        sshkit.warn "No process of #{container} on #{host} matches \"#{role.workers.process_pattern}\", so its workers cannot be counted"
        return false
      end

      return true if current == count && booted == count

      sent = (count - current).abs
      signal = count > current ? role.workers.signal_up : role.workers.signal_down
      return false unless sent.zero? || send_signals(sshkit, app, host, container, signal, sent)

      reached, target = waited(sshkit, app, container)
      if reached == count && target == count
        sshkit.info "#{container} on #{host}: #{sent.zero? ? booted : current} → #{count} workers"
        true
      else
        after = sent.zero? ? "#{timeout}s later" : "#{timeout}s after #{sent} #{signal}"
        sshkit.warn "#{container} on #{host} #{short_of(reached, target)} #{after}#{", not #{count}" unless target == count}#{master_hint(target, current) unless sent.zero?}"
        false
      end
    end

    # What the wait saw short of the count: Puma at the count with workers still booting or
    # exiting, Puma's target elsewhere, or (without dash-puma) the workers counted.
    def short_of(reached, target)
      if target == count && reached.to_i > count then "still has #{reached} workers while Puma targets #{count}"
      elsif target == count then "has #{reached} of #{count} workers booted"
      elsif target != reached then "has #{reached} workers booted and Puma targets #{target}"
      else "runs #{reached || "an unknown number of"} workers"
      end
    end

    # The wait's `<workers> <target>`: the target is the workers count without dash-puma.
    # Nil for both when the output is not that.
    def waited(sshkit, app, container)
      reached, target = sshkit.capture_with_info(*app.wait_for_workers(container: container, count: count, timeout: timeout)).split.map { |word| Integer(word, 10, exception: false) }
      [ reached, target || reached ]
    end

    # A PID 1 that took the signals and changed nothing is most likely a supervisor: with
    # `master: pid1` any of them, with `master: auto` one it does not know by name. With
    # dash-puma, nothing changed means Puma's target did not move; slow workers are not that.
    def master_hint(target, current)
      return unless target == current

      case role.workers.master
      when "pid1"
        "; if PID 1 is a supervisor (the image's CMD runs Thruster or tini), set workers/master: auto"
      when "auto"
        supervisors = Dash::Configuration::Role::Workers::SUPERVISORS.to_sentence(two_words_connector: " or ", last_word_connector: " or ")
        "; if the app server is the direct child of a PID 1 other than #{supervisors}, set workers/master: child"
      end
    end

    # A signal that cannot be delivered (the container is gone, the image has no sh, or
    # `master: child` or `auto` found no child of a supervisor or a process that does not
    # catch it) leaves the host to a re-boot.
    def send_signals(sshkit, app, host, container, signal, times)
      times.times { sshkit.execute(*app.signal_master(signal, container: container)) }
      true
    rescue SSHKit::Command::Failed => e
      message = e.message.strip
      sshkit.warn "Could not send #{signal} to #{container} on #{host}: #{message}#{"; the image has no sh, so set workers/master: pid1" if message.match?(/executable file .*not found/)}"
      false
    end
end
