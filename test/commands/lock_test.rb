require "test_helper"
require "open3"

class CommandsLockTest < ActiveSupport::TestCase
  setup do
    @config = {
      service: "app", image: "dhh/app", registry: { "username" => "dhh", "password" => "secret" }, servers: [ "1.1.1.1" ],
      builder: { "arch" => "amd64" }
    }
  end

  test "status" do
    assert_equal \
      "stat .dash/lock-app-production > /dev/null && ( test -s .dash/lock-app-production/details && base64 -d < .dash/lock-app-production/details || ( stat .dash/lock-app-production > /dev/null && echo \"Message: No lock details, an acquire was interrupted. Check that no deploy is running, then run dash lock release -d production\" ) )",
      new_command.status.join(" ")
  end

  test "acquire" do
    assert_match \
      %r{mkdir \.dash/lock-app-production && echo ".*" > \.dash/lock-app-production/details}m,
      new_command.acquire("Hello", "123").join(" ")
  end

  test "acquire encodes non-ASCII lock details for shell" do
    Dash::Git.stubs(:user_name).returns("Сергей Федоров")

    command = new_command.acquire("Hello", "123").join(" ")
    encoded_details = command.match(/echo "(.*)" > \.dash\/lock-app-production\/details/m)[1]

    assert_predicate command, :ascii_only?
    assert_includes Base64.decode64(encoded_details).force_encoding(Encoding::UTF_8), "Locked by: Сергей Федоров"
  end

  test "release" do
    assert_equal \
      "rm -r .dash/lock-app-production",
      new_command.release.join(" ")
  end

  test "server-scoped lock omits service and destination so every deploy collides" do
    assert_equal \
      "stat .dash/lock-server > /dev/null && ( test -s .dash/lock-server/details && base64 -d < .dash/lock-server/details || ( stat .dash/lock-server > /dev/null && echo \"Message: No lock details, an acquire was interrupted. Check that no deploy is running, then run dash lock release --server -d production\" ) )",
      new_command(scope: :server).status.join(" ")
  end

  test "server-scoped acquire and release target the shared directory" do
    assert_match \
      %r{mkdir \.dash/lock-server && echo ".*" > \.dash/lock-server/details}m,
      new_command(scope: :server).acquire("Hello", "123").join(" ")

    assert_equal \
      "rm -r .dash/lock-server",
      new_command(scope: :server).release.join(" ")
  end

  test "a second destination shares the server lock but not the deploy lock" do
    other = Dash::Configuration.new(@config, version: "123", destination: "staging")

    assert_equal \
      Dash::Commands::Lock.new(other, scope: :server).acquire("Hi", "1").first(2),
      new_command(scope: :server).acquire("Hi", "1").first(2)

    refute_equal \
      Dash::Commands::Lock.new(other).acquire("Hi", "1").first(2),
      new_command.acquire("Hi", "1").first(2)
  end

  # A cancel between the acquire's mkdir and its details write leaves a directory with no
  # details. Every deploy's mkdir still fails on it, so it must read as held and release cleanly.
  # The commands run in a real sh: their precedence and exit statuses are the point.
  test "a lock directory without details reads as held and releases" do
    status, release = new_command.status, new_command.release

    in_scratch_directory do
      FileUtils.mkdir_p(".dash/lock-app-production")

      assert_equal "Message: No lock details, an acquire was interrupted. Check that no deploy is running, then run dash lock release -d production\n", sh(status)

      File.write(".dash/lock-app-production/details", "")
      assert_equal "Message: No lock details, an acquire was interrupted. Check that no deploy is running, then run dash lock release -d production\n", sh(status)

      sh release
      assert_not File.exist?(".dash/lock-app-production")
    end
  end

  # A release landing between status's first stat and its details read: the fallback
  # stats again, so a lock that is gone fails as missing rather than reading as interrupted.
  test "the fallback reads a lock released mid-status as missing, not interrupted" do
    command = new_command.status
    fallback = command[(command.index("(") + 1)...-1]

    in_scratch_directory do
      _, error, exit_status = Open3.capture3("sh", "-c", fallback.join(" "))
      assert_not exit_status.success?
      assert_match "No such file or directory", error
    end
  end

  test "an acquired lock reads back its details, and a missing one fails like before" do
    Dash::Git.stubs(:user_name).returns("Jane")
    acquire, status, release = new_command.acquire("Hello", "123"), new_command.status, new_command.release

    in_scratch_directory do
      FileUtils.mkdir_p(".dash")
      sh acquire

      assert_match(/\ALocked by: Jane at \S+\nVersion: 123\nMessage: Hello\z/, sh(status))

      sh release
      [ status, release ].each do |command|
        _, error, exit_status = Open3.capture3("sh", "-c", command.join(" "))
        assert_not exit_status.success?
        assert_match "No such file or directory", error
      end
    end
  end

  test "unknown scope is rejected" do
    assert_raises(ArgumentError) { new_command(scope: :galaxy) }
  end

  private
    # Commands are built before the chdir: building one outside a git checkout shells out to git.
    def in_scratch_directory(&block)
      Dir.mktmpdir { |dir| Dir.chdir(dir, &block) }
    end

    def sh(command)
      output, error, status = Open3.capture3("sh", "-c", command.join(" "))
      assert status.success?, "#{command.join(" ")} failed: #{error}"
      output
    end

    def new_command(scope: :destination)
      Dash::Commands::Lock.new(
        Dash::Configuration.new(@config, version: "123", destination: "production"), scope: scope)
    end
end
