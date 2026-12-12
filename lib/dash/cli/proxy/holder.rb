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

  # A holder exists, running or stopped, and publishes other ports than the
  # configuration asks for. No holder inspects to nothing: not stale, there is
  # simply none to replace.
  def stale?
    output = capture_with_info(*proxy.holder_port_bindings, raise_on_non_zero_exit: false).strip
    output.present? && Dash::Commands::Proxy::PortBindings.parse(output) != proxy.proxy_run_config.port_bindings
  end

  private
    def proxy
      @proxy ||= DASH.proxy(host)
    end
end
