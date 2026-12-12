class Dash::Mcp::Tools::AutoscaleDecisionsTool < Dash::Mcp::BaseTool
  tool_name "autoscale_decisions"
  title "Autoscale decisions"
  description <<~DESC
    The autoscale controller's decision log, oldest first: each time a role's action or reasons changed, and every scale action,
    with the counts (containers, or workers per container for scale_out_workers and scale_in_workers, each host's target in
    inputs.workers_targets), reason codes, error (lock_busy, action_failed) and every input the policy used.
  DESC
  input_schema properties: {
    role: { type: "string", description: "Only this role's decisions" },
    lines: { type: "integer", minimum: 1, maximum: Dash::Diagnostics::Lines::MAX, description: "How many decisions (default 50)" }
  }, additionalProperties: false

  def self.call(server_context:, role: nil, lines: Dash::Diagnostics::AutoscaleDecisions::DEFAULT_LINES)
    answer(server_context) do
      scope = Dash::Mcp::Tools::AutoscaleExplainTool
      scope.ensure_state_host_in_scope
      roles = role ? [ scope.scoped_role(role).name ] : scope.role_names_in_scope

      Dash::Diagnostics::AutoscaleDecisions.new(roles: roles, lines: lines).to_h
    end
  end
end
