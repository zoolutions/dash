require "ipaddr"
require "json"

# What `docker inspect --format '{{json .HostConfig.PortBindings}}'` answers -
# {"443/udp": [{"HostIp": "", "HostPort": "443"}], ...} - in the shape of
# Dash::Configuration::Proxy::Run#port_bindings, so the two compare directly.
# A container that publishes nothing reports {} (or null on older engines).
module Dash::Commands::Proxy::PortBindings
  def self.parse(output)
    bindings = JSON.parse(output.to_s.strip.presence || "{}") || {}

    bindings.flat_map do |port, hosts|
      Array(hosts).map { |binding| [ port, canonical_ip(binding["HostIp"].to_s), binding["HostPort"].to_s ] }
    end.sort
  end

  # Docker reports "0:0:0:0:0:0:0:1" as "::1" and "FE80::1" as "fe80::1", so
  # both sides are canonicalised before they are compared. "" is all interfaces.
  def self.canonical_ip(ip)
    ip.empty? ? ip : IPAddr.new(ip).to_s
  end
end
