class Dash::Mcp::Tools::ScaleStatusTool < Dash::Mcp::BaseTool
  tool_name "scale_status"
  title "Scale status"
  description "Per role: its replicas bounds (min, max per host), how many containers run in total, and each host's replica slots with version and docker status. Hosts that could not be read are listed under unread. A role with scale also has its host bounds and its pool members (orphan: started but running nothing of the role). A role with workers also has each replica's live worker count (Puma's booted workers from a fresh dash-puma stats file, else the processes docker top counts) with booted, target (Puma's worker target, cluster mode only), busy, max (threads), backlog and pss_max (bytes) from that file, null without one, and, per host under workers/hosts, the count a deploy would boot (target; null when a secret sets it), where it comes from (source: env, secret, recorded or computed), the count dash scale workers recorded (recorded, null when none), the count computed from the host's CPUs and memory, the most that fit with old and new containers, and the CPUs and memory read."
  input_schema properties: SCOPE, additionalProperties: false

  def self.call(server_context:, hosts: nil, roles: nil)
    answer(server_context, hosts: hosts, roles: roles) { Dash::Diagnostics::Scale.new.to_h }
  end
end
