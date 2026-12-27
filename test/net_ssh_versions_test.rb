require "test_helper"
require "yaml"

# dash supports two majors of net-ssh. Gemfile.lock pins one, so without these the other
# could fall out of the gemspec or out of CI and every local run would stay green.
class NetSshVersionsTest < ActiveSupport::TestCase
  ROOT = File.expand_path("..", __dir__)

  test "the gemspec allows net-ssh 7.3 and 8, and nothing older or newer" do
    requirement = Gem::Specification.load("#{ROOT}/dash.gemspec").dependencies.find { |dependency| dependency.name == "net-ssh" }.requirement

    %w[ 7.3.0 7.3.11 8.0.0 8.3.1 ].each { |version| assert requirement.satisfied_by?(Gem::Version.new(version)), "net-ssh #{version} must be allowed" }
    %w[ 7.2.3 9.0.0 ].each { |version| assert_not requirement.satisfied_by?(Gem::Version.new(version)), "net-ssh #{version} must not be allowed" }
  end

  test "CI runs net-ssh 7 on the oldest and newest Ruby of the matrix" do
    matrix = YAML.load_file("#{ROOT}/.github/workflows/ci.yml").dig("jobs", "tests", "strategy", "matrix")
    rubies = matrix.fetch("include", []).filter_map { |leg| leg["ruby-version"] if leg["gemfile"] == "gemfiles/net_ssh_7.gemfile" }

    assert_equal matrix.fetch("ruby-version").minmax_by { |version| Gem::Version.new(version) }, rubies
  end
end
