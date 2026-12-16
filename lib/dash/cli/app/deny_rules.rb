# Uploads the proxy/deny_networks rules document that --deny-rules-file names,
# immediately before a `dash-proxy deploy` that sends it. dash-proxy's CLI reads
# the file while the deploy runs and keeps the rules in its own state, so only
# the current document is kept. Runs inside `on(host)`.
#
# A no-op unless this deploy carries the flag: behind a load balancer the
# per-host proxies shed it (an :edge option) and only the load balancer's
# deploy uploads.
class Dash::Cli::App::DenyRules
  attr_reader :host, :proxy, :sshkit
  delegate :execute, :info, :upload!, to: :sshkit

  def initialize(host, proxy, sshkit)
    @host = host
    @proxy = proxy
    @sshkit = sshkit
  end

  def run
    return unless proxy.deploy_options.key?(:"deny-rules-file")

    info "Writing deny rules to #{proxy.deny_rules_host_path} on #{host}"
    execute *commands.ensure_directory
    upload! StringIO.new(proxy.deny_networks.to_json), proxy.deny_rules_host_path, mode: "0644"
    execute *commands.remove_stale
  end

  private
    def commands
      @commands ||= Dash::Commands::DenyRules.new(proxy.config, proxy: proxy)
    end
end
