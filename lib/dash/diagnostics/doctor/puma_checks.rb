# Per host of every web role (one running the proxy) and every role with `workers:`, what
# the containers' dash-puma stats files say against the deploy config, one `sh -c` per host:
#
# - Puma's shutdown budget (`worker_shutdown_timeout`, cluster mode) against the role's
#   effective stop timeout: `docker stop` kills a container that has not stopped in time,
#   in-flight requests and all, so the stop timeout needs the budget plus STOP_MARGIN.
# - With `workers/memory`, the largest worker PSS seen against that budget: a worker that
#   costs more than the budget says makes the memory fit over-pack the host.
# - A proxied role whose containers have no file gets a hint, never a warning: dash-puma is
#   optional. A container without one beside a container with a fresh one warns.
#
# A stale file (its reporter stopped) or one of another schema warns. Hosts running nothing
# of the role say nothing.
class Dash::Diagnostics::Doctor::PumaChecks
  include SSHKit::DSL

  STOP_MARGIN = 5
  DOCKER_STOP_TIMEOUT = 10 # docker stop's own default, when dash passes no -t
  INSTALL = Dash::Cli::PumaWorkersTable::INSTALL

  def run
    Dash::Diagnostics::Doctor.scoped_roles.select { |role| role.running_proxy? || role.workers }.flat_map { |role| role_results(role) }
  end

  private
    def result(target, status, detail)
      Dash::Diagnostics::Doctor::Result.new(:puma, target, status, detail)
    end

    # A pool that cannot be read is that role's warning; the other roles are still checked.
    def role_results(role)
      hosts = begin
        DASH.specific_hosts ? role.hosts & DASH.specific_hosts : role.hosts
      rescue Dash::Autoscale::ProviderError => e
        return [ result(role.to_s, :warn, "could not list the hosts of #{role} (#{e.message}), so their dash-puma stats were not read") ]
      end
      results = {}
      mutex = Mutex.new
      checks = self

      on(hosts) do |host|
        outcome = begin
          checks.send(:host_results, role, self, host.to_s)
        rescue StandardError => e
          [ checks.send(:result, "#{role} #{host}", :warn, "could not read the dash-puma stats (#{e.class}: #{e.message})") ]
        end

        mutex.synchronize { results[host.to_s] = outcome }
      end

      hosts.flat_map { |host| results.fetch(host.to_s) { [ result("#{role} #{host}", :warn, "no answer") ] } }
    end

    def host_results(role, sshkit, host)
      target = "#{role} #{host}"
      readings = Dash::PumaStats.capture(sshkit.capture_with_info(*DASH.app(role: role, host: host).puma_stats))
      return [ result(target, :warn, "could not list the containers of #{role} on #{host}, so their dash-puma stats were not read") ] if readings.nil?
      return [] if readings.empty?

      fresh = readings.filter_map { |_name, reading| reading.fresh }
      problems = readings.filter_map { |name, reading| problem(name, reading, mixed: fresh.any?) }.map { |detail| result(target, :warn, detail) }

      if fresh.empty?
        problems.presence || (role.running_proxy? ? [ result(target, :ok, "no container runs dash-puma: #{INSTALL}") ] : [])
      else
        checks = [ shutdown_warning(role, fresh), memory_warning(role, fresh) ].compact.map { |detail| result(target, :warn, detail) }
        problems + (checks.presence || [ result(target, :ok, booted(fresh)) ])
      end
    end

    # An absent file is a problem only beside a fresh one: then the checks below see part of
    # the host, and that container's image most likely lacks the gem the others run.
    def problem(name, reading, mixed:)
      case reading.state
      when "absent" then "#{name}: no dash-puma stats file while its siblings have one, so these checks leave it out" if mixed
      when "invalid" then "#{name}: #{reading.error}"
      when "stale" then "#{name}: its dash-puma stats file is #{stale(reading.stats)}"
      end
    end

    def stale(stats)
      if stats.ahead? then "dated ahead of the host's clock, so its age cannot be told"
      elsif stats.age then "#{stats.age.round}s old, so Puma's reporter is not writing it"
      else "of unknown age, so Puma's reporter is not writing it"
      end
    end

    def shutdown_warning(role, stats)
      budget = stats.filter_map(&:shutdown_budget).max or return
      stop, source = stop_timeout(role)
      need = budget + STOP_MARGIN
      return if stop >= need

      "Puma may need #{need}s to finish in-flight requests (worker_shutdown_timeout #{budget}s + #{STOP_MARGIN}s); " \
        "docker stop kills it after #{stop}s (#{source}): set stop_timeout to at least #{need}"
    end

    # The seconds `docker stop` waits for the role's containers: the `-t` Role#stop_args
    # passes, else the container's own `--stop-timeout` (the role's `options`), else docker's
    # default. A proxied role drains through dash-proxy before a deploy stops it, but
    # `dash app stop`, a reboot or a host shutdown stop it without that drain.
    def stop_timeout(role)
      option = Integer(role.docker_option_values("stop-timeout").first.to_s, 10, exception: false)

      if role.stop_timeout
        [ role.stop_timeout.to_i, "stop_timeout" ]
      elsif !role.running_proxy?
        [ role.config.drain_timeout.to_i, "drain_timeout" ]
      elsif option
        [ option, "options/stop-timeout" ]
      else
        [ DOCKER_STOP_TIMEOUT, "docker's default, no stop_timeout set" ]
      end
    end

    def memory_warning(role, stats)
      return unless role.workers&.memory?

      largest = stats.filter_map(&:max_worker_pss).max
      return unless largest && largest > role.workers.memory

      "workers use up to #{human(largest)} (PSS), workers/memory says #{human(role.workers.memory)}: the memory fit over-packs this host"
    end

    def booted(stats)
      "dash-puma reports #{stats.sum { |each| each.booted_workers.to_i }} of #{stats.sum { |each| each.workers_target.to_i }} workers booted " \
        "in #{stats.size} #{"container".pluralize(stats.size)}"
    end

    def human(bytes)
      bytes >= 1024**3 ? format("%.1f GiB", bytes.to_f / 1024**3) : "#{(bytes.to_f / 1024**2).round} MiB"
    end
end
