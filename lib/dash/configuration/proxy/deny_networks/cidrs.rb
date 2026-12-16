# The fewest CIDR blocks that cover exactly the addresses a list covers, per
# family. An ASN announces hundreds of overlapping and adjacent prefixes; the
# lock and the deny rules document carry the union, never anything wider.
module Dash::Configuration::Proxy::DenyNetworks::Cidrs
  FAMILIES = [ [ Socket::AF_INET, 32 ], [ Socket::AF_INET6, 128 ] ].freeze

  extend self

  # IPv4 first, then IPv6, each ascending. Every block carries its prefix
  # length, a single address included.
  def collapse(list)
    addresses = list.map { |entry| IPAddr.new(entry.to_s) }

    FAMILIES.flat_map do |family, bits|
      ranges = addresses.select { |address| address.family == family }.map { |address| range(address, bits) }
      merge(ranges).flat_map { |first, last| blocks(first, last, family, bits) }
    end
  end

  private
    def range(address, bits)
      first = address.to_i
      [ first, first + 2**(bits - address.prefix) - 1 ]
    end

    # Overlapping and adjacent ranges become one.
    def merge(ranges)
      ranges.sort.each_with_object([]) do |(first, last), merged|
        if merged.any? && first <= merged.last[1] + 1
          merged.last[1] = [ merged.last[1], last ].max
        else
          merged << [ first, last ]
        end
      end
    end

    # The largest aligned block that starts at `first` and ends inside the
    # range, then the rest of the range the same way.
    def blocks(first, last, family, bits)
      result = []

      while first <= last
        size = first.zero? ? 2**bits : first & -first
        size >>= 1 while first + size - 1 > last

        result << "#{IPAddr.new(first, family)}/#{bits - size.bit_length + 1}"
        first += size
      end

      result
    end
end
