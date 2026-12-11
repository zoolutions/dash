# Per host, what the machine has left: load against its CPU count, memory and swap, disk
# for / and for Docker's data root, and uptime - one round trip of /proc reads and `df`.
#
# Each section is read on its own (Dash::HostStats). A host whose Docker is down still
# reports its load, memory and root disk, with `docker_root: nil`; a section that does not
# parse is nil.
class Dash::Diagnostics::HostStats < Dash::Diagnostics::Base
  def initialize(hosts: DASH.hosts)
    @hosts = hosts
  end

  private
    def snapshot
      { hosts: per_host(@hosts) { |backend, _host| Dash::HostStats.parse(backend.capture_with_info(*DASH.server.stats, raise_on_non_zero_exit: false)) } }
    end
end
