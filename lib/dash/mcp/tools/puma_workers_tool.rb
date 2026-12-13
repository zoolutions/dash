class Dash::Mcp::Tools::PumaWorkersTool < Dash::Mcp::BaseTool
  tool_name "puma_workers"
  title "Puma workers"
  description <<~DESC
    Per role, host and running container, what the app's dash-puma stats file says of its Puma server: state (fresh, stale when
    older than 30s against the host's clock or dated more than 1s ahead of it, absent when the app does not run dash-puma, invalid
    with error for another schema or a malformed file),
    and under stats the puma version, mode, phase, workers_target, booted_workers, threads, shutdown_budget (worker_shutdown_timeout,
    null in single mode), busy_threads and max_threads and backlog summed over the workers that serve, utilization, max_worker_pss,
    age in seconds (never below zero), ahead (true when the file's whole second is more than 1s past the host's clock), and per worker its index, pid, phase, booted, shutting_down, busy_threads, max_threads, backlog, requests_count,
    rss_bytes and pss_bytes (null before its first check-in, or where /proc could not be read). Reads only: one docker exec cat per container.
  DESC
  input_schema properties: SCOPE, additionalProperties: false

  def self.call(server_context:, hosts: nil, roles: nil)
    answer(server_context, hosts: hosts, roles: roles) { Dash::Diagnostics::PumaWorkers.new.to_h }
  end
end
