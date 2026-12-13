# Per host of every role with `workers:`, a `scale:` block or the proxy, whether Thruster
# sits in front of the app server in a way that undoes what dash does, from one running
# container and one `sh -c` per host (Dash::Commands::App#serving_probe):
#
# - Thruster at PID 1 (or under an init at PID 1) of a role dash signals or scales. Signals reach the app server only
#   past it (`master: auto`), and dash-proxy already compresses, caches and buffers in
#   front of every container.
# - Thruster listening on a port other than `proxy/app_port` (its HTTP_PORT, or 80 when
#   unset): dash-proxy then reaches Puma directly and Thruster serves nothing.
#
# Thruster stays supported, so both warn, never fail. Hosts running nothing say nothing.
class Dash::Diagnostics::Doctor::ThrusterChecks
  include SSHKit::DSL

  NAMES = Dash::Configuration::Role::Workers::THRUSTER
  DEFAULT_HTTP_PORT = 80 # Thruster's own, when neither variable is set
  PORT_VARIABLES = %w[ THRUSTER_HTTP_PORT HTTP_PORT ] # the prefixed one wins, as in Thruster
  SEE = "see Serving without Thruster"

  def run
    Dash::Diagnostics::Doctor.scoped_roles.select { |role| wrapped?(role) || role.running_proxy? }.flat_map { |role| role_results(role) }
  end

  private
    def result(target, status, detail)
      Dash::Diagnostics::Doctor::Result.new(:thruster, target, status, detail)
    end

    # Roles where Thruster in front of the app server costs something: dash signals their
    # workers or scales their containers.
    def wrapped?(role)
      role.workers.present? || role.scaled?
    end

    # A pool that cannot be read is that role's warning; the other roles are still checked.
    def role_results(role)
      hosts = begin
        DASH.specific_hosts ? role.hosts & DASH.specific_hosts : role.hosts
      rescue Dash::Autoscale::ProviderError => e
        return [ result(role.to_s, :warn, "could not list the hosts of #{role} (#{e.message}), so Thruster was not looked for") ]
      end
      results = {}
      mutex = Mutex.new
      checks = self

      on(hosts) do |host|
        outcome = begin
          checks.send(:host_results, role, self, host.to_s)
        rescue StandardError => e
          [ checks.send(:result, "#{role} #{host}", :warn, "could not look for Thruster (#{e.class}: #{e.message})") ]
        end

        mutex.synchronize { results[host.to_s] = outcome }
      end

      hosts.flat_map { |host| results.fetch(host.to_s) { [ result("#{role} #{host}", :warn, "no answer") ] } }
    end

    def host_results(role, sshkit, host)
      target = "#{role} #{host}"
      first, *env_lines = sshkit.capture_with_info(*DASH.app(role: role, host: host).serving_probe).to_s.lines.map(&:chomp)

      return [ result(target, :warn, "could not list the containers of #{role} on #{host}, so Thruster was not looked for") ] if first == Dash::Commands::App::ACTIVE_CONTAINERS_UNREADABLE
      return [] if first.blank?

      container, names = first.split("\t", 2)
      processes = names.to_s.split
      env = env_lines.filter_map { |line| line.split("=", 2) if line.include?("=") }.to_h
      thruster = processes.any? { |name| NAMES.include?(name) }

      warnings = [ (wrap_warning(role) if thruster && wrapped?(role)), (port_warning(role, env, thruster) if role.running_proxy?) ].compact
      return warnings.map { |detail| result(target, :warn, detail) } if warnings.any?

      # A PID 1 whose name could not be read was not checked, so it is no pass.
      [ result(target, processes.empty? ? :warn : :ok, ok_detail(role, container.strip, processes, thruster)) ]
    end

    def wrap_warning(role)
      case role.workers&.master
      when "auto" then "Thruster wraps #{role}: worker signals go through `master: auto`; #{SEE}"
      when "child" then "Thruster wraps #{role}: worker signals go to the child of PID 1 that catches them (`master: child`); #{SEE}"
      when "pid1" then "Thruster wraps #{role}: `master: pid1` sends worker signals to Thruster, which does not pass them on; set `master: auto`; #{SEE}"
      else "Thruster wraps #{role}, which dash scales: dash-proxy already compresses, caches and buffers in front of each container; #{SEE}"
      end
    end

    # The port Thruster listens on against the one dash-proxy routes to. A variable that is
    # set counts even when the probe saw no Thruster (one under a shell entrypoint that did
    # not exec), worded as a condition then; with neither set, only a Thruster the probe saw
    # is known to be on its default.
    def port_warning(role, env, thruster)
      app_port = role.proxy.app_port.to_s
      variable = PORT_VARIABLES.find { |name| env[name].present? }

      if variable
        return if env[variable] == app_port

        if thruster
          "Thruster listens on #{variable}=#{env[variable]}, but dash-proxy routes to app_port #{app_port}: traffic bypasses Thruster"
        else
          "#{variable}=#{env[variable]} is set but dash-proxy routes to app_port #{app_port}: if Thruster runs in this container, traffic bypasses it"
        end
      elsif thruster && app_port != DEFAULT_HTTP_PORT.to_s
        "Thruster listens on its default port #{DEFAULT_HTTP_PORT} (no HTTP_PORT set), but dash-proxy routes to app_port #{app_port}: traffic bypasses Thruster"
      end
    end

    def ok_detail(role, container, processes, thruster)
      if thruster
        "Thruster (#{processes.join(" > ")} in #{container}) listens on app_port #{role.proxy.app_port}"
      elsif processes.empty?
        "could not read PID 1's name in #{container} (it may be restarting, or the image may lack sh), so Thruster was not looked for"
      else
        "PID 1 of #{container} is #{processes.join(" > ")}: no Thruster in front of it"
      end
    end
end
