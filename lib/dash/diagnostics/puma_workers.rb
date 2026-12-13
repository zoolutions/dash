# The shape of `dash app workers --json` and the MCP `puma_workers` tool: per role, host and
# running container, what its dash-puma stats file says (Dash::PumaStats), one `sh -c` per
# host and role. A container's `state` is fresh, stale (older than 30 s against the host's
# clock), absent (no file: the app does not run dash-puma) or invalid (another schema, or
# not a stats file, with the `error`).
#
# A host whose containers cannot be listed, or that cannot be reached, is that host's
# error; a role whose pool cannot be read is the role's.
class Dash::Diagnostics::PumaWorkers < Dash::Diagnostics::Base
  def initialize(roles: Dash::Diagnostics::Doctor.scoped_roles)
    @roles = roles
  end

  private
    def snapshot
      { roles: @roles.map { |role| role_workers(role) } }
    end

    def role_workers(role)
      hosts = DASH.specific_hosts ? role.hosts & DASH.specific_hosts : role.hosts
      { role: role.name, hosts: per_host(hosts) { |backend, host| { containers: containers(role, backend, host) } } }
    rescue Dash::Autoscale::ProviderError => e
      { role: role.name, error: e.message }
    end

    def containers(role, backend, host)
      readings = Dash::PumaStats.capture(backend.capture_with_info(*DASH.app(role: role, host: host).puma_stats))
      raise "could not list the containers of #{role} on #{host}" if readings.nil?

      readings.map do |name, reading|
        { name: name, replica: role.replica_from_name(name), version: role.version_from_name(name), state: reading.state,
          error: reading.error, stats: reading.stats&.to_h }
      end
    end
end
