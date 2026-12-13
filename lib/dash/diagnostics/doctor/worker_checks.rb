# Per host of every role with `workers:`, the worker count a deploy would boot there and
# whether it fits: the same read (live workers, CPUs, memory) and the same rules as the
# boot's (Dash::Cli::App::WorkerPlan), one round trip per host.
#
# A host where even `min` workers do not fit old and new containers together warns, since
# a deploy there runs the overlap regardless. A host where the new containers do not fit
# what is free right now fails as the deploy's preflight would, or warns under
# `boot/memory_check: warn`.
class Dash::Diagnostics::Doctor::WorkerChecks
  include SSHKit::DSL

  def run
    Dash::Diagnostics::Doctor.scoped_roles.select(&:workers).flat_map { |role| role_results(role) }
  end

  private
    def result(target, status, detail)
      Dash::Diagnostics::Doctor::Result.new(:workers, target, status, detail)
    end

    # A pool that cannot be read is that role's warning; the other roles are still checked.
    def role_results(role)
      hosts = begin
        DASH.specific_hosts ? role.hosts & DASH.specific_hosts : role.hosts
      rescue Dash::Autoscale::ProviderError => e
        return [ result(role.to_s, :warn, "could not list the hosts of #{role} (#{e.message}), so their workers were not counted") ]
      end
      results = {}
      mutex = Mutex.new
      checks = self

      on(hosts) do |host|
        outcome = begin
          checks.send(:host_result, role, self, host.to_s)
        rescue StandardError => e
          checks.send(:result, "#{role} #{host}", :warn, "could not read the workers (#{e.class}: #{e.message})")
        end

        mutex.synchronize { results[host.to_s] = outcome }
      end

      hosts.map { |host| results.fetch(host.to_s) { result("#{role} #{host}", :warn, "no answer") } }
    end

    def host_result(role, sshkit, host)
      snapshot = Dash::Cli::App::WorkerPlan.snapshot(sshkit, role, host)
      target = "#{role} #{host}"
      return result(target, :warn, "could not list the containers of #{role} on #{host}, so their workers cannot be counted") if snapshot.counts.nil?

      plan = Dash::Cli::App::WorkerPlan.new(role, host, replicas: role.replicas.clamp(snapshot.counts.size), recorded: snapshot.recorded, stats: snapshot.stats)

      if plan.memory_unreadable?
        result target, :warn, "could not read the memory of #{host}: #{plan}"
      elsif (shortfall = plan.memory_shortfall)
        result target, (plan.memory_check == "warn" ? :warn : :fail), "a deploy now would #{plan.memory_check == "warn" ? "warn" : "fail"} its memory preflight: #{shortfall}"
      elsif plan.computed? && plan.cpus.nil?
        result target, :warn, "could not read the CPUs of #{host}, so a deploy boots #{role}'s min: #{plan}"
      elsif plan.fit && plan.fit < role.workers.min
        result target, :warn, "min #{role.workers.min} workers need #{plan.overlap_need_description}, so a deploy can run the host out of memory: #{plan}"
      else
        result target, :ok, "a deploy boots #{plan}"
      end
    end
end
