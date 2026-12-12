require "json"

# What `docker inspect --format '{{json .HostConfig.PortBindings}}'` answers -
# {"443/udp": [{"HostIp": "", "HostPort": "443"}], ...} - in the shape of
# Dash::Configuration::Proxy::Run#port_bindings, so the two compare directly.
# A container that publishes nothing reports {} (or null on older engines).
module Dash::Commands::Proxy::PortBindings
  def self.parse(output)
    bindings = JSON.parse(output.to_s.strip.presence || "{}") || {}

    bindings.flat_map do |port, hosts|
      Array(hosts).map { |binding| [ port, binding["HostIp"].to_s, binding["HostPort"].to_s ] }
    end.sort
  end
end
