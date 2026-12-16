require "json"
require "net/http"
require "openssl"
require "uri"

# RIPEstat's public data API, for `dash proxy networks refresh`: an ASN's
# announced prefixes and its holder's name. Never called during a deploy - its
# answer is written to .dash/deny_networks.lock.yml and reviewed there.
class Dash::Ripestat
  class Error < StandardError; end

  HOST = "stat.ripe.net"
  TIMEOUT = 10

  # { "holder" => "...", "prefixes" => [ collapsed CIDRs ] }
  def fetch(asn)
    entries = data("announced-prefixes", asn)["prefixes"]
    unless entries.is_a?(Array) && entries.all? { |entry| entry.is_a?(Hash) && entry["prefix"].is_a?(String) }
      raise Error, "AS#{asn}: RIPEstat announced-prefixes answered no list of prefixes"
    end

    prefixes = entries.map { |entry| entry["prefix"] }
    raise Error, "AS#{asn} announces no prefixes - check the number" if prefixes.empty?

    if (odd = prefixes.find { |prefix| !Dash::Configuration::Proxy::DenyNetworks::Lock.plain_network?(prefix) })
      raise Error, "AS#{asn}: RIPEstat answered #{odd}, which is not a plain network"
    end

    {
      "holder" => data("as-overview", asn)["holder"].to_s,
      "prefixes" => Dash::Configuration::Proxy::DenyNetworks::Cidrs.collapse(prefixes)
    }
  rescue IPAddr::Error => e
    raise Error, "AS#{asn}: RIPEstat answered a prefix that is not a network (#{e.message})"
  end

  private
    def data(endpoint, asn)
      request = Net::HTTP::Get.new("/data/#{endpoint}/data.json?resource=AS#{asn}", "User-Agent" => "dash")
      response = http.request(request)
      body = JSON.parse(response.body.to_s) if response.is_a?(Net::HTTPOK)

      unless body.is_a?(Hash) && body["status"] == "ok" && body["data"].is_a?(Hash)
        raise Error, "AS#{asn}: RIPEstat #{endpoint} answered HTTP #{response.code}#{" with status #{body["status"]}" if body.is_a?(Hash)}"
      end

      body["data"]
    rescue JSON::ParserError
      raise Error, "AS#{asn}: RIPEstat #{endpoint} did not answer JSON"
    rescue Net::OpenTimeout, Net::ReadTimeout, SocketError, SystemCallError, OpenSSL::SSL::SSLError, EOFError => e
      raise Error, "AS#{asn}: could not reach RIPEstat (#{e.class}: #{e.message})"
    end

    def http
      Net::HTTP.new(HOST, 443).tap do |http|
        http.use_ssl = true
        http.open_timeout = TIMEOUT
        http.read_timeout = TIMEOUT
      end
    end
end
