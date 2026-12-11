# Changes the worker count of a role on its hosts by re-booting them at the version each
# runs, with the new count, one host at a time: the reboot-only path for `signals: false`,
# and the fallback for a host whose app server did not answer its signals. It is an
# ordinary boot (Dash::Cli::App::Boot) - the running container is renamed out of the way,
# the new one starts and becomes healthy, the old one stops - so it brings back the old
# and new overlap, which the memory preflight checks first. A host that comes back records
# the count, so the next deploy boots with it.
class Dash::Cli::Scale::WorkersReboot
  attr_reader :role, :count, :cli

  def initialize(cli, role, count:)
    @cli = cli
    @role = role
    @count = count
  end

  # { host => version } of the hosts to re-boot.
  def run(versions_by_host)
    versions_by_host.each do |host, version|
      cli.report "Re-booting #{role} on #{host} at #{version} with #{count} workers"
      boot(host, version)
    end
  end

  private
    # Locals, not readers: the block runs inside the SSHKit backend, as its `self`.
    def boot(host, version)
      role, cli, count = self.role, self.cli, self.count

      cli.using_version(version) do
        cli.on_hosts([ host ]) do |sshkit_host|
          Dash::Cli::App::Boot.new(sshkit_host, role, self, version, nil, cli, workers: count).run
          execute *DASH.app(role: role, host: sshkit_host).write_workers_record(count)
        end
      end
    end
end
