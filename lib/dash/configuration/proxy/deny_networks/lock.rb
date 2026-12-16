# .dash/deny_networks.lock.yml: the announced prefixes of every ASN that
# proxy/deny_networks names, written by `dash proxy networks refresh` and
# committed. A deploy reads only this file, so it never depends on RIPEstat, and
# a prefix change is a reviewable diff rather than a silent change in production.
#
# One file for every destination: a refresh replaces the ASNs it fetched and
# keeps the rest. No timestamp, so the same answer writes the same bytes.
class Dash::Configuration::Proxy::DenyNetworks::Lock
  FILENAME = "deny_networks.lock.yml"

  HEADER = <<~HEADER
    # Written by `dash proxy networks refresh` - commit it, and run the command again to update it.
    # The announced prefixes of every ASN that proxy/deny_networks names, collapsed. Do not edit by hand.
  HEADER

  class << self
    def path
      Dash::ProjectDirectory.join(FILENAME)
    end

    def load
      return new unless File.exist?(path)

      document = YAML.safe_load(File.read(path)) || {}
      asns = document.is_a?(Hash) ? document["asns"] || {} : nil
      invalid! "it has no asns map" unless asns.is_a?(Hash)

      new asns.to_h { |asn, entry| [ asn, checked_entry(asn, entry) ] }
    rescue Psych::Exception => e
      invalid! e.message
    end

    # What refresh writes and Lock.load accepts: no zone, not IPv4-mapped.
    def plain_network?(prefix)
      prefix.is_a?(String) && !prefix.include?("%") && !IPAddr.new(prefix).ipv4_mapped?
    rescue IPAddr::Error
      false
    end

    private
      # Refresh writes only non-empty lists of plain networks, so anything else
      # was edited by hand: an empty list fails dash-proxy's deploy mid-boot, and a
      # mapped or zoned prefix slips past the crawler guard.
      def checked_entry(asn, entry)
        invalid! "'#{asn}' is not an AS number - write it unquoted" unless asn.is_a?(Integer)

        unless entry.is_a?(Hash) && entry["prefixes"].is_a?(Array) && entry["prefixes"].any? &&
            entry["prefixes"].all? { |prefix| plain_network?(prefix) }
          invalid! "the entry for AS#{asn} needs a non-empty list of networks"
        end

        entry
      end

      def invalid!(reason)
        raise Dash::ConfigurationError, "#{path} cannot be read (#{reason}) - run `dash proxy networks refresh` to write it again"
      end
  end

  def initialize(entries = {})
    @entries = entries
  end

  def asns
    @entries.keys
  end

  def include?(asn)
    @entries.key?(asn)
  end

  def holder(asn)
    @entries.dig(asn, "holder")
  end

  def prefixes(asn)
    @entries.dig(asn, "prefixes")
  end

  def merge(entries)
    self.class.new @entries.merge(entries)
  end

  def to_yaml
    asns = @entries.sort.to_h { |asn, entry| [ asn, { "holder" => entry["holder"].to_s, "prefixes" => entry["prefixes"].sort_by { |prefix| sort_key(prefix) } } ] }

    HEADER + { "asns" => asns }.to_yaml.delete_prefix("---\n")
  end

  # Through a temporary file and a rename: refresh takes no deploy lock, so a
  # command loading the configuration meanwhile sees the old lock or the new one.
  def write
    path = self.class.path
    FileUtils.mkdir_p File.dirname(path)
    temporary = "#{path}.#{Process.pid}.tmp"
    File.write temporary, to_yaml
    File.rename temporary, path
  ensure
    FileUtils.rm_f temporary if temporary
  end

  private
    def sort_key(prefix)
      address = IPAddr.new(prefix)
      [ address.ipv4? ? 0 : 1, address.to_i, address.prefix ]
    end
end
