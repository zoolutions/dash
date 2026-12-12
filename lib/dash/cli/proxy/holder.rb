# The port holder of a port_holder host, as the boot and reboot paths see it.
# Docker fixes a container's published ports when it is created, and the
# holder outlives every proxy generation - so a holder created before a port
# change (http3's UDP publish, http_port, https_port, bind_ips) keeps
# publishing the old ports until it is recreated.
class Dash::Cli::Proxy::Holder
  attr_reader :host, :sshkit
  delegate :capture_with_info, to: :sshkit

  def initialize(host, sshkit)
    @host = host
    @sshkit = sshkit
  end

  # Running or stopped. `docker container ls --all` exits 0 whether or not it
  # matched, so a daemon that cannot be asked raises instead of reading as
  # "no holder".
  def exists?
    capture_with_info(*proxy.holder_container_id(only_running: false)).strip.present?
  end

  # Only for a holder known to exist: an inspect that fails raises, rather than
  # reading as a holder whose ports match and keeping the stale ones.
  def stale?
    Dash::Commands::Proxy::PortBindings.parse(capture_with_info(*proxy.holder_port_bindings)) != proxy.proxy_run_config.port_bindings
  end

  private
    def proxy
      @proxy ||= DASH.proxy(host)
    end
end
