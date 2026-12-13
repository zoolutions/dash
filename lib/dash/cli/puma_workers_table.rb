# The human table for `dash app workers`: per role and host, each container's dash-puma
# summary and a row per worker. The JSON is Dash::Diagnostics::PumaWorkers' own `to_h`.
module Dash::Cli::PumaWorkersTable
  COLUMNS = "    %-6s %-8s %-5s %-8s %-8s %-7s %-9s %s".freeze
  INSTALL = "install dash-puma for worker state and queue time"

  module_function

  # `role` is one entry of PumaWorkers#to_h's `roles`.
  def lines(role)
    return [ "#{role[:role]}: #{role[:error]}" ] if role[:error]

    role[:hosts].flat_map do |host|
      heading = "#{role[:role]} on #{host[:host]}"
      next [ heading, "  ERROR #{host[:error]}" ] if host[:error]
      next [ heading, "  no containers running" ] if host[:containers].empty?

      [ heading, *host[:containers].flat_map { |container| container_lines(container) } ]
    end
  end

  def container_lines(container)
    case container[:state]
    when "absent" then [ "  #{container[:name]}: no dash-puma stats file (#{INSTALL})" ]
    when "invalid" then [ "  #{container[:name]}: #{container[:error]}" ]
    else [ "  #{container[:name]}: #{summary(container[:stats])}", format(COLUMNS, "WORKER", "PID", "PHASE", "BOOTED", "BUSY/MAX", "BACKLOG", "REQUESTS", "PSS"),
      *container[:stats][:workers].map { |worker| row(worker) } ]
    end
  end

  def summary(stats)
    written = if stats[:ahead] then "dated ahead of the host's clock"
    elsif stats[:age] then "written #{stats[:age]}s ago"
    else "the host's clock could not be read"
    end
    written = "stale: #{written}" unless stats[:fresh]

    "puma #{stats[:puma]} #{stats[:mode]}, phase #{stats[:phase]}: #{stats[:booted_workers]} of #{stats[:workers_target]} " \
      "#{"worker".pluralize(stats[:workers_target] || 2)} booted (#{written})"
  end

  def row(worker)
    booted = worker[:shutting_down] ? "stopping" : (worker[:booted] ? "yes" : "no")
    busy = worker[:max_threads] ? "#{worker[:busy_threads] || "-"}/#{worker[:max_threads]}" : "-"

    format COLUMNS, worker[:index], worker[:pid], worker[:phase], booted, busy, worker[:backlog] || "-", worker[:requests_count] || "-",
      worker[:pss_bytes] ? Dash::Utils.human_bytes(worker[:pss_bytes]) : "-"
  end
end
