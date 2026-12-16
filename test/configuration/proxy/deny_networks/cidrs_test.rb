require "test_helper"

class ConfigurationProxyDenyNetworksCidrsTest < ActiveSupport::TestCase
  Cidrs = Dash::Configuration::Proxy::DenyNetworks::Cidrs

  test "adjacent and contained IPv4 networks collapse into one" do
    assert_equal [ "10.0.0.0/23" ], Cidrs.collapse([ "10.0.0.0/24", "10.0.1.0/24", "10.0.0.128/25" ])
  end

  test "adjacent and contained IPv6 networks collapse into one" do
    assert_equal [ "2001:db8::/47" ], Cidrs.collapse([ "2001:db8::/48", "2001:db8:1::/48", "2001:db8:0:1::/64" ])
  end

  test "a union that is not one aligned block stays as the fewest exact blocks" do
    # 10.0.1.0 - 10.0.2.255 is not a /23 (it is not aligned on one), so it takes two.
    assert_equal [ "10.0.1.0/24", "10.0.2.0/24" ], Cidrs.collapse([ "10.0.2.0/24", "10.0.1.0/24" ])
  end

  test "never wider than the input" do
    assert_equal [ "10.0.0.0/24", "10.0.2.0/24" ], Cidrs.collapse([ "10.0.0.0/24", "10.0.2.0/24" ])
  end

  test "a bare address becomes a single-address network" do
    assert_equal [ "198.51.100.7/32", "2001:db8::1/128" ], Cidrs.collapse([ "2001:db8::1", "198.51.100.7" ])
  end

  test "sorted IPv4 first, then IPv6, each ascending" do
    assert_equal [ "10.0.0.0/8", "192.0.2.0/24", "2001:db8::/32", "2a03:2880::/32" ],
      Cidrs.collapse([ "2a03:2880::/32", "192.0.2.0/24", "2001:db8::/32", "10.0.0.0/8" ])
  end

  test "host bits in the input are masked off" do
    assert_equal [ "203.0.113.0/24" ], Cidrs.collapse([ "203.0.113.9/24" ])
  end

  test "duplicates collapse" do
    assert_equal [ "203.0.113.0/24" ], Cidrs.collapse([ "203.0.113.0/24", "203.0.113.0/24" ])
  end

  test "an empty list collapses to nothing" do
    assert_equal [], Cidrs.collapse([])
  end
end
