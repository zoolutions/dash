require "test_helper"
require "json"

# Pins the Takt test image (.devcontainer/, takt.yml). Without them Takt builds
# the root Dockerfile, the production image, as the test image: no tzdata, so
# every ActiveSupport::TimeZone test errors on a Linux worker, no docs/ bundle,
# and the gem baked in. The devcontainer is tools only; the checkout is mounted
# at run time.
class TaktDevcontainerTest < ActiveSupport::TestCase
  include SSHKit::DSL

  ROOT = File.expand_path("..", __dir__)
  ROOT_CD = 'root=$(git rev-parse --show-toplevel) && cd "$root"'

  def read(path) = File.read(File.join(ROOT, path))
  def dockerfile = read(".devcontainer/Dockerfile")
  def takt = YAML.safe_load(read("takt.yml"))

  def code_lines(text)
    text.lines.reject { |line| line.lstrip.start_with?("#") }.join
  end

  test "takt.yml runs jobs in the devcontainer, never the production Dockerfile" do
    assert_equal ".devcontainer", takt.fetch("image")
    assert_equal({ "build" => { "dockerfile" => "Dockerfile" } }, JSON.parse(read(".devcontainer/devcontainer.json")))
  end

  test "the devcontainer runs the Ruby the production image is built on" do
    production = read("Dockerfile")[/^FROM ruby:(\d+\.\d+)/, 1]

    assert_equal production, dockerfile[/^ARG RUBY_VERSION=(\d+\.\d+)$/, 1]
    assert_match(/^FROM docker\.io\/library\/ruby:\$\{RUBY_VERSION\}-slim$/, dockerfile)
  end

  test "the devcontainer installs tzdata and a Docker CLI, and reads UTF-8" do
    assert_match(/^\s+tzdata\b/, dockerfile)
    assert_match(/^\s+docker-cli\b/, dockerfile)
    assert_match(/^ENV LANG=C\.UTF-8$/, dockerfile)
  end

  test "gems live in a volume, so they outlive each job" do
    assert_match(%r{^VOLUME \["/usr/local/bundle"\]$}, dockerfile)
  end

  test "the devcontainer names no CPU architecture, so it builds on arm64 and amd64 alike" do
    assert_no_match(/x86_64|amd64|aarch64|arm64/, code_lines(dockerfile))
  end

  # Without its platform in the lockfile, prepare's bundle install re-resolves
  # and fails on an arm64 worker (nokogiri has no match for every platform).
  # The committed lockfile, which Takt ships: CI deletes Gemfile.lock and
  # resolves afresh before the suite runs.
  test "Gemfile.lock resolves for both Linux architectures the fleet runs" do
    lockfile = IO.popen(%w[ git show HEAD:Gemfile.lock ], chdir: ROOT, &:read)
    platforms = lockfile[/^PLATFORMS\n((?:  \S+\n)+)/, 1].split

    assert_includes platforms, "aarch64-linux"
    assert_includes platforms, "x86_64-linux"
  end

  test "prepare installs the gem's bundle and the docs/ bundle from the repository root" do
    prepare = takt.fetch("prepare")

    assert prepare.start_with?("#{ROOT_CD} && ")
    assert_includes prepare, "BUNDLE_GEMFILE=docs/Gemfile bundle install"
  end

  test "docker and the Docker-backed full suite stay in the agent's session" do
    assert_includes takt.fetch("local"), "docker"
    assert_includes takt.fetch("local"), "bin/test"
  end

  # SSHKit names the local host's user from $USER, $LOGNAME or $USERNAME. A Takt
  # job (or cron) sets none, and the CLI tests that expect "as <user>@localhost"
  # failed there and nowhere else.
  test "local commands print a user even when the environment names none" do
    names = %w[ USER LOGNAME USERNAME ]
    saved = names.to_h { |name| [ name, ENV.delete(name) ] }

    output = capture(:stdout) { run_locally { execute :true } }

    assert_match(/Running \/usr\/bin\/env true as \S+@localhost/, output)
  ensure
    saved.each { |name, value| ENV[name] = value }
  end

  test "names the unit, test, docs and lint jobs, each stopping at 15 minutes" do
    jobs = takt.fetch("jobs")

    assert_equal %w[ docs lint test unit ], jobs.keys.sort
    assert_includes jobs.dig("unit", "run"), "grep_v(/integration/)"
    assert_includes jobs.dig("test", "run"), "${TEST:?"
    assert_equal [ "15m" ], jobs.values.map { |job| job.fetch("timeout") }.uniq
  end

  # A job starts in the caller's subdirectory of the shipped checkout. From
  # docs/, the unit job's relative Dir glob matched nothing and passed having
  # run no test.
  test "every job starts from the repository root" do
    takt.fetch("jobs").each do |name, job|
      assert_match(/\A#{Regexp.escape(ROOT_CD.delete_suffix('"'))}(\/docs)?" && /, job.fetch("run"), "#{name} must cd from the repository root first")
    end
  end

  # cd "$(git rev-parse …)" is cd "" when git fails, which succeeds and stays
  # put; the job would pass in the wrong directory again.
  test "the root cd fails outside a git checkout instead of staying put" do
    Dir.mktmpdir do |dir|
      # Nothing from the caller may point git back at a checkout.
      env = { "GIT_DIR" => nil, "GIT_WORK_TREE" => nil, "GIT_CEILING_DIRECTORIES" => File.dirname(dir) }

      assert_not system(env, "sh", "-c", "#{ROOT_CD} && true", chdir: dir, err: File::NULL)
    end
  end
end
