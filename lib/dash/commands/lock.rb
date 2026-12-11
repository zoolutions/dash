require "active_support/duration"
require "time"
require "base64"

class Dash::Commands::Lock < Dash::Commands::Base
  # The deploy lock is scoped to service+destination, so two destinations can
  # deploy at once. Server-scoped resources — above all the single dash-proxy
  # container a host runs for every destination on it — need a lock that every
  # destination contends for, hence :server.
  SCOPES = %i[ destination server ].freeze

  # What status reads for a lock directory with no details: an acquire cut off between its
  # mkdir and its details write. Plain ASCII with no shell metacharacters: it is echoed
  # inside double quotes, followed by the release command for this lock's scope.
  MISSING_DETAILS = "No lock details, an acquire was interrupted"

  attr_reader :scope

  def initialize(config, scope: :destination)
    raise ArgumentError, "Unknown lock scope: #{scope}" unless SCOPES.include?(scope)

    super(config)
    @scope = scope
  end

  def acquire(message, version)
    combine \
      [ :mkdir, lock_dir ],
      write_lock_details(message, version)
  end

  # The directory is the lock, so it goes whether or not its details were written. A
  # missing directory still fails with "No such file or directory": no lock to release.
  def release
    [ :rm, "-r", lock_dir ]
  end

  # The directory alone blocks every acquire's mkdir, so it reads as held even when its
  # details are missing or empty. Without the fallback the read printed nothing and exited
  # 0 (a pipeline exits with base64's status), which every reader took for no lock. The
  # fallback stats the directory again: a lock released after the first stat must fail with
  # "No such file or directory" (no lock, retry) rather than read as interrupted.
  def status
    combine \
      stat_lock_dir,
      [ "(", *any(read_lock_details, group(stat_lock_dir, [ :echo, "\"Message: #{missing_details}\"" ])), ")" ]
  end

  def ensure_locks_directory
    [ :mkdir, "-p", locks_dir ]
  end

  private
    def missing_details
      "#{MISSING_DETAILS}. Check that no deploy is running, then run #{release_command}"
    end

    def release_command
      [ "dash lock release", ("--server" if scope == :server), ("-d #{config.destination}" if config.destination) ].compact.join(" ")
    end

    def write_lock_details(message, version)
      write \
        [ :echo, "\"#{Base64.encode64(lock_details(message, version))}\"" ],
        lock_details_file
    end

    # A redirect, not `cat | base64`: a details file removed mid-read fails the read instead
    # of piping nothing into a base64 that exits 0.
    def read_lock_details
      combine \
        [ :test, "-s", lock_details_file ],
        [ :base64, "-d", "<", lock_details_file ]
    end

    def stat_lock_dir
      write \
        [ :stat, lock_dir ],
        "/dev/null"
    end

    def lock_dir
      File.join(config.run_directory, lock_dir_name)
    end

    # A server-scoped lock deliberately carries neither service nor destination:
    # every deploy reaching this host must collide on the same directory.
    def lock_dir_name
      case scope
      when :server      then "lock-server"
      when :destination then [ "lock", config.service, config.destination ].compact.join("-")
      end
    end

    def lock_details_file
      File.join(lock_dir, "details")
    end

    def lock_details(message, version)
      <<~DETAILS.strip
        Locked by: #{locked_by} at #{Time.now.utc.iso8601}
        Version: #{version}
        Message: #{message}
      DETAILS
    end

    def locked_by
      Dash::Git.user_name
    rescue Errno::ENOENT
      "Unknown"
    end
end
