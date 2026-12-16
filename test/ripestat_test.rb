require "test_helper"
require "net/http"

class RipestatTest < ActiveSupport::TestCase
  setup do
    @requests = []
  end

  test "fetches an ASN's holder and its announced prefixes, collapsed" do
    stub_ok "announced-prefixes", 64496, { prefixes: [ { prefix: "192.0.2.0/25" }, { prefix: "192.0.2.128/25" }, { prefix: "2001:db8::/32" } ] }
    stub_ok "as-overview", 64496, { holder: "EXAMPLE-NET - Example" }

    assert_equal({ "holder" => "EXAMPLE-NET - Example", "prefixes" => [ "192.0.2.0/24", "2001:db8::/32" ] }, Dash::Ripestat.new.fetch(64496))
  end

  test "asks RIPEstat with a generic user agent and both timeouts at 10 seconds" do
    stub_ok "announced-prefixes", 64496, { prefixes: [ { prefix: "192.0.2.0/24" } ] }
    stub_ok "as-overview", 64496, { holder: "EXAMPLE-NET" }
    http = Net::HTTP.new("stat.ripe.net", 443)
    Net::HTTP.stubs(:new).with("stat.ripe.net", 443).returns(http)

    Dash::Ripestat.new.fetch(64496)

    assert_equal [ "/data/announced-prefixes/data.json?resource=AS64496", "/data/as-overview/data.json?resource=AS64496" ], @requests.map(&:path)
    assert_equal [ "dash" ], @requests.map { |request| request["User-Agent"] }.uniq
    assert http.use_ssl?
    assert_equal 10, http.open_timeout
    assert_equal 10, http.read_timeout
  end

  test "an ASN that announces nothing is an error naming it" do
    stub_ok "announced-prefixes", 64500, { prefixes: [] }
    stub_ok "as-overview", 64500, { holder: "" }

    error = assert_raises(Dash::Ripestat::Error) { Dash::Ripestat.new.fetch(64500) }
    assert_match "AS64500 announces no prefixes", error.message
  end

  test "an answer whose prefixes are not a list of prefix entries is an error" do
    [ { prefixes: nil }, { prefixes: "192.0.2.0/24" }, { prefixes: [ "192.0.2.0/24" ] }, { prefixes: [ { prefix: nil } ] } ].each do |data|
      stub_ok "announced-prefixes", 64496, data
      stub_ok "as-overview", 64496, { holder: "EXAMPLE-NET" }

      error = assert_raises(Dash::Ripestat::Error, data.inspect) { Dash::Ripestat.new.fetch(64496) }
      assert_match "AS64496", error.message
    end
  end

  # The lock refuses these, so writing one would break every later load.
  test "an IPv4-mapped or zoned prefix is an error" do
    [ "::ffff:192.0.2.0/120", "fe80::/64%eth0" ].each do |prefix|
      stub_ok "announced-prefixes", 64496, { prefixes: [ { prefix: prefix } ] }
      stub_ok "as-overview", 64496, { holder: "EXAMPLE-NET" }

      assert_raises(Dash::Ripestat::Error, prefix) { Dash::Ripestat.new.fetch(64496) }
    end
  end

  test "an HTTP error is an error naming the ASN" do
    stub_response "announced-prefixes", 64496, 503, "unavailable"

    error = assert_raises(Dash::Ripestat::Error) { Dash::Ripestat.new.fetch(64496) }
    assert_match "AS64496", error.message
    assert_match "HTTP 503", error.message
  end

  test "a status other than ok is an error" do
    stub_response "announced-prefixes", 64496, 200, { status: "error", messages: [ [ "error", "bad resource" ] ] }

    assert_raises(Dash::Ripestat::Error) { Dash::Ripestat.new.fetch(64496) }
  end

  test "a body that is not JSON is an error" do
    stub_response "announced-prefixes", 64496, 200, "<html>"

    assert_raises(Dash::Ripestat::Error) { Dash::Ripestat.new.fetch(64496) }
  end

  test "a prefix that is not a network is an error" do
    stub_ok "announced-prefixes", 64496, { prefixes: [ { prefix: "not-a-prefix" } ] }
    stub_ok "as-overview", 64496, { holder: "EXAMPLE-NET" }

    assert_raises(Dash::Ripestat::Error) { Dash::Ripestat.new.fetch(64496) }
  end

  test "a network failure is an error naming the ASN" do
    Net::HTTP.any_instance.stubs(:request).raises(Net::OpenTimeout, "execution expired")

    error = assert_raises(Dash::Ripestat::Error) { Dash::Ripestat.new.fetch(64496) }
    assert_match "AS64496", error.message
  end

  private
    def stub_ok(endpoint, asn, data)
      stub_response endpoint, asn, 200, { status: "ok", data: data }
    end

    def stub_response(endpoint, asn, code, body)
      response = Net::HTTPResponse::CODE_TO_OBJ[code.to_s].new("1.1", code.to_s, "")
      response.stubs(:body).returns(body.is_a?(String) ? body : JSON.generate(body))
      path = "/data/#{endpoint}/data.json?resource=AS#{asn}"

      Net::HTTP.any_instance.stubs(:request).with { |request| request.path == path && (@requests << request) }.returns(response)
    end
end
