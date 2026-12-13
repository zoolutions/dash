# Changes how many containers of a role run, at runtime, at the version already running -
# no build and no deploy. The count is in containers across the role's hosts, like Heroku
# dynos, spread evenly within each host's `replicas` bounds. A later deploy keeps it,
# because a deploy boots as many replicas as are running.
#
# A role with `scale:` also spans hosts: when its hosts are full, pool members join (see
# Dash::Cli::Scale::Join), and they leave again before the baseline gives up a container
# (Dash::Cli::Scale::HostPlan).
class Dash::Cli::Scale < Dash::Cli::Base
  desc "set ROLE COUNT", "Run COUNT containers of ROLE across its hosts, within its replicas bounds (and scale bounds, joining or removing pool members)"
  option :keep_on_failure, type: :boolean, default: false, desc: "Leave a member that failed to join powered on, for debugging"
  def set(role_name, count)
    role = scalable_role(role_name)
    count = Integer(count, 10)
    ensure_within_bounds(role, count)

    modify(lock: true) do
      next scale_across_hosts(role, count) if role.scaled?

      running = running_replicas(role)
      placement = Dash::Cli::Scale::Placement.new(running: running.transform_values(&:keys), target: count, max: role.replicas.max)

      if placement.additions.empty? && placement.removals.empty?
        say "#{role} already runs #{count} containers", :magenta
      else
        scale_out(role, placement.additions, running, count) if placement.additions.any?
        scale_in(role, placement.removals, running, count) if placement.removals.any?
        say "#{role} now runs #{count} containers", :magenta
      end
    end
  end

  desc "workers ROLE COUNT", "Run COUNT worker processes in every container of ROLE, with the app server's signals (or a re-boot at the running version); COUNT auto goes back to the computed count"
  option :timeout, type: :numeric, default: Dash::Cli::Scale::WorkersSignal::DEFAULT_TIMEOUT, desc: "Seconds to wait for a container to reach COUNT before its host is re-booted instead"
  def workers(role_name, count)
    role = scalable_role(role_name)
    return forget_workers(role) if count == "auto"

    count = Integer(count, 10)
    ensure_workers_within_bounds(role, count)
    ensure_workers_not_hand_set(role)
    raise ArgumentError, "--timeout must be 0 or more seconds, not #{options[:timeout]}" if options[:timeout].negative?

    modify(lock: true) do
      hosts = in_scope(role.hosts)
      running = running_replicas(role, hosts: hosts).reject { |_host, replicas| replicas.empty? }
      raise Dash::Cli::BootError, "Nothing of #{role} runs on #{hosts.join(", ")} to change, deploy it first" if running.empty?

      change_workers(role, count, running, timeout: options[:timeout], reboot: true)
      say "#{role} now runs #{count} #{"worker".pluralize(count)} per container on #{running.size} #{"host".pluralize(running.size)}", :magenta
    end
  end

  desc "status [ROLE]", "Show the containers of each role per host (or one role)"
  option :json, type: :boolean, default: false, desc: "Print the status as JSON"
  def status(role_name = nil)
    roles = role_name ? [ scalable_role(role_name) ] : DASH.config.roles
    scale = -> { Dash::Diagnostics::Scale.new(roles: roles).to_h }

    if options[:json]
      puts_json(&scale)
    else
      pre_connect_if_required
      scale.call[:roles].each { |role| print_status(role) }
    end
  end

  no_commands do
    # Run a sub-command on one host and role. Sub-commands read the run's scope from DASH,
    # not from their own --hosts/--roles once DASH is configured, so the scope is set here.
    def narrowed_to(host, role)
      hosts, roles = DASH.specific_hosts, DASH.specific_roles&.map(&:name)
      DASH.specific_hosts = [ host ]
      DASH.specific_roles = [ role.name ]
      yield
    ensure
      DASH.specific_roles = roles
      DASH.specific_hosts = hosts
    end

    def invoke_narrowed(command, cli_class, **command_options)
      invoke command, [], options.except("keep_on_failure").merge(command_options)
      reset_invocation(cli_class)
    end

    def on_hosts(hosts, &block)
      on(hosts, &block)
    end

    def report(message, color = nil)
      say message, color
    end

    # Takes out a started member that no longer answers SSH, under the deploy lock, without
    # a command reaching it (see Dash::Cli::Scale::Leave). Its run directory is never
    # ensured: acquiring the lock would otherwise SSH to every host of the app, it included.
    # `count` is the role's container count, for the scale-in hooks.
    def replace_unreachable(role, member, count:)
      skipped = !role.baseline_hosts.include?(member.host) && !DASH.run_directory_ensured_on.include?(member.host)
      DASH.run_directory_ensured_on << member.host if skipped

      modify(lock: true) do
        Dash::Cli::Scale::Leave.new(role, member, self, running: {}, count: count, reachable: false).run
      end
    ensure
      # The same host may come back as a powered-on member, whose run directory is then real.
      DASH.run_directory_ensured_on.delete(member.host) if skipped
    end

    # The autoscaler's worker ladder (Dash::Autoscale::Controller): every container on each
    # host of `targets` ({ host => workers per container }) to its count, under the deploy
    # lock, by signal only. A host that does not reach its count fails the change, naming
    # it: a re-boot would bring back the old and new overlap the ladder exists to avoid.
    # The hosts in `forget` are back at the count a deploy computes, so their record goes.
    def autoscale_workers(role, targets, forget: [])
      raise ArgumentError, "#{role}'s workers take no signals (signals: false), so the autoscaler cannot change them" unless role.workers&.signals?

      modify(lock: true) do
        running = running_replicas(role, hosts: targets.keys).reject { |_host, replicas| replicas.empty? }
        if (empty = targets.keys - running.keys).any?
          raise Dash::Cli::BootError, "Nothing of #{role} runs on #{empty.join(", ")} any more, so its workers cannot change"
        end

        targets.group_by(&:last).each do |count, pairs|
          change_workers(role, count, running.slice(*pairs.map(&:first)), timeout: Dash::Cli::Scale::WorkersSignal::DEFAULT_TIMEOUT, reboot: false, forget: forget)
          say "#{role} now runs #{count} #{"worker".pluralize(count)} per container on #{pairs.map(&:first).join(", ")}", :magenta
        end
      end
    end

    # The version names the image, so a container a boot renamed out of the way
    # (`<version>_replaced_<hex>`) still runs `<version>`.
    def host_version(role, replicas)
      version = replicas[1] || replicas.values.first || raise(Dash::Cli::BootError, "Nothing of #{role} runs on a host to scale from, deploy it first")
      version.sub(/_replaced_\h{16}\z/, "")
    end

    def using_version(version)
      old_version = DASH.config.version
      DASH.config.version = version
      yield
    ensure
      DASH.config.version = old_version
    end

    def deploy_loadbalancer(except: nil)
      targets = DASH.loadbalancer_config.target_hosts - Array(except)

      on(DASH.config.proxy.effective_loadbalancer) do |host|
        Dash::Cli::Proxy::LoadbalancerDeploy.new(host, self, targets: targets).run
      end
    end
  end

  private
    def scalable_role(role_name)
      DASH.config.role(role_name) || raise(ArgumentError, "No role named #{role_name}, expected one of #{DASH.config.roles.map(&:name).join(", ")}")
    end

    def ensure_within_bounds(role, count)
      return ensure_within_scale_bounds(role, count) if role.scaled?

      hosts = role.hosts.size
      bounds = (hosts * role.replicas.min)..(hosts * role.replicas.max)

      unless bounds.cover?(count)
        raise ArgumentError, "#{role} runs #{bounds.min} to #{bounds.max} containers on its #{hosts} #{"host".pluralize(hosts)} " \
          "(replicas min #{role.replicas.min}, max #{role.replicas.max} per host), not #{count}"
      end
    end

    # Every container on the `running` hosts ({ host => { replica => version } }) to `count`
    # workers: the memory preflight, the pre-hook, the signals, then - for a host that did
    # not answer them, or every host with `signals: false` - a re-boot when `reboot`, else a
    # failure naming the hosts; then the post-hook.
    def change_workers(role, count, running, timeout:, reboot:, forget: [])
      containers = running.to_h { |host, replicas| [ host, replicas.to_h { |replica, version| [ role.replica_name(replica, version), version ] } ] }
      Dash::Cli::Scale::WorkersPreflight.new(self, role, count: count).run!(containers)
      signal = Dash::Cli::Scale::WorkersSignal.new(self, role, count: count, timeout: timeout, forget: forget) if role.workers.signals?

      run_hook "pre-scale-workers", role: role.name, hosts: running.keys.join(","), workers: count.to_s

      unanswered = signal ? signal.run(containers) : running.keys

      if unanswered.any? && !reboot
        forget_unanswered(role, unanswered & signal.lowering) if signal
        raise Dash::Cli::BootError, "#{role} did not reach #{count} #{"worker".pluralize(count)} per container on #{unanswered.join(", ")} " \
          "by signal within #{timeout}s, and the autoscaler never re-boots for workers"
      elsif unanswered.any?
        say "Re-booting #{role} on #{unanswered.join(", ")}: #{signal ? "it did not answer its signals" : "signals: false"}", :yellow
        Dash::Cli::Scale::WorkersReboot.new(self, role, count: count).run(unanswered.to_h { |host| [ host, host_version(role, running[host]) ] })
      end

      run_hook "post-scale-workers", role: role.name, hosts: running.keys.join(","), workers: count.to_s
    end

    # A host that did not reach a lower count by signal still gets there once its worker
    # exits (a slow request), so the higher count recorded before no longer says what runs:
    # it goes, and the next deploy sizes the host afresh. A missed raise keeps the record,
    # which still holds what ran before.
    def forget_unanswered(role, hosts)
      on(hosts) { |host| Dash::Cli::App::WorkersRecord.remove(self, DASH.app(role: role, host: host), role: role, host: host) }
    end

    def ensure_workers_within_bounds(role, count)
      workers = ensure_workers(role)

      unless count >= workers.min && (workers.max.nil? || count <= workers.max)
        raise ArgumentError, "#{role} runs #{workers.min} to #{workers.max || "any number of"} workers per container, not #{count}"
      end
    end

    def ensure_workers(role)
      role.workers || raise(ArgumentError, "#{role} has no workers: block in deploy.yml, so dash does not know which variable sets its worker count")
    end

    # A count set by hand in the role's env wins over the one dash sets, so a change would
    # not hold past the next re-boot or deploy.
    def ensure_workers_not_hand_set(role)
      if (host = in_scope(role.hosts).find { |host| role.hand_set_workers(host) })
        raise ArgumentError, "#{role.workers.env} is set in the env of #{role} on #{host}, which wins over dash scale workers: remove it from env first"
      end
    end

    # `dash scale workers ROLE auto`: removes the recorded count, so the next deploy sizes
    # each host from its CPUs and memory again. The running containers keep what they run.
    def forget_workers(role)
      ensure_workers(role)
      ensure_workers_not_hand_set(role)

      modify(lock: true) do
        hosts = in_scope(role.hosts)
        on(hosts) { |host| execute *DASH.app(role: role, host: host).remove_workers_record }
        say "#{role}'s next deploy sizes the workers of #{hosts.join(", ")} from its CPUs and memory", :magenta
      end
    end

    # The run's --hosts, read directly: DASH.hosts would expand every role's hosts.
    def in_scope(hosts)
      DASH.specific_hosts ? hosts & DASH.specific_hosts : hosts
    end

    def ensure_within_scale_bounds(role, count)
      scale, replicas = role.scale, role.replicas
      bounds = (scale.min * replicas.min)..(scale.max * replicas.max)

      unless bounds.cover?(count)
        raise ArgumentError, "#{role} runs #{bounds.min} to #{bounds.max} containers on #{scale.min} to #{scale.max} hosts " \
          "(replicas min #{replicas.min}, max #{replicas.max} per host), not #{count}"
      end
    end

    # Joins first, so the count never dips on the way; then the slots on the hosts that
    # stay, adds before removals; members leave between the two, so a scale-in empties
    # members before the baseline gives anything up.
    def scale_across_hosts(role, count)
      if DASH.config.pool.degraded?(role)
        raise ArgumentError, "the #{role} pool could not be read, so dash scale set cannot count the containers it runs; " \
          "try again once the provider answers"
      end

      running = running_replicas(role)
      members = role.active_members
      plan = Dash::Cli::Scale::HostPlan.new(baseline: role.baseline_hosts, members: members.map(&:host), target: count,
        replicas_min: role.replicas.min, replicas_max: role.replicas.max, hosts_min: role.scale.min, hosts_max: role.scale.max)

      ensure_members_can_move(role, members, plan)
      joined = join_members(role, plan, running, count)
      running = running_replicas(role) if joined.any?

      counts = plan.counts.merge(joined.zip(plan.join_counts).to_h)
      changes = counts.to_h { |host, target| [ host, Dash::Cli::Scale::HostPlan.slot_changes(running.fetch(host, {}).keys, target) ] }
      additions = changes.transform_values(&:first).reject { |_, slots| slots.empty? }
      removals = changes.transform_values(&:last).reject { |_, slots| slots.empty? }

      if joined.empty? && plan.leaving.empty? && additions.empty? && removals.empty?
        return say "#{role} already runs #{count} containers", :magenta
      end

      scale_out(role, additions, running, count) if additions.any?
      plan.leaving.each do |host|
        Dash::Cli::Scale::Leave.new(role, members.find { |member| member.host == host }, self, running: running.fetch(host, {}), count: count).run
      end
      scale_in(role, removals, running, count) if removals.any?

      say "#{role} now runs #{count} containers on #{counts.size} #{"host".pluralize(counts.size)}", :magenta
    end

    def ensure_members_can_move(role, members, plan)
      return if plan.joins.zero? && plan.leaving.empty?

      if role.scale.power? && (stopped = role.members.count(&:stopped?)) < plan.joins
        raise ArgumentError, "#{role} needs #{plan.joins} more #{"host".pluralize(plan.joins)} but has #{stopped} stopped " \
          "#{"member".pluralize(stopped)} to power on (see dash doctor for the labels a member carries)"
      end
    end

    def join_members(role, plan, running, count)
      return [] if plan.joins.zero?

      version = join_version(role, running)
      stopped = role.members.select(&:stopped?)

      plan.joins.times.map do |index|
        Dash::Cli::Scale::Join.new(role, self, member: (stopped[index] if role.scale.power?), version: version, count: count,
          keep_on_failure: options[:keep_on_failure]).run
      end
    end

    # The version the role runs, baseline first - never this checkout's version.
    def join_version(role, running)
      replicas = role.hosts.lazy.map { |host| running.fetch(host, {}) }.find(&:any?)
      raise Dash::Cli::BootError, "No running version of #{role} to join a member at; run dash deploy first" unless replicas

      host_version(role, replicas)
    end

    # { host => { replica => version } } for every running container of the role, one
    # `docker ps` per host. Hosts run in parallel threads, so the hash is guarded.
    # Only `hosts` are asked (all the role's by default), so a host out of scope that does
    # not answer cannot block a scoped change.
    def running_replicas(role, hosts: role.hosts)
      running = {}
      mutex = Mutex.new

      on(hosts) do |host|
        names = capture_with_info(*DASH.app(role: role, host: host).active_containers).lines.map(&:strip)
        replicas = names.filter_map { |name| [ role.replica_from_name(name), role.version_from_name(name) ] if role.replica_from_name(name) }.reverse.to_h

        mutex.synchronize { running[host.to_s] = replicas }
      end

      hosts.to_h { |host| [ host, running.fetch(host, {}) ] }
    end

    # New replicas boot at the version their host already runs. Hosts are grouped by that
    # version because the image a container runs comes from the one shared config.
    def scale_out(role, additions, running, count)
      hosts = role.hosts & additions.keys
      run_hook "pre-scale-out", role: role.name, hosts: hosts.join(","), replicas: count.to_s

      hosts.group_by { |host| host_version(role, running[host]) }.each do |version, group|
        using_version(version) do
          on(group) do |host|
            Dash::Cli::Scale::ReplicaJoin.new(host, role, additions.fetch(host.to_s), self, running: running[host.to_s].keys).run
          end
        end

        group.each { |host| additions[host].each { |replica| say "Added #{role.replica_name(replica, version)} on #{host}" } }
      end

      run_hook "post-scale-out", role: role.name, hosts: hosts.join(","), replicas: count.to_s
    end

    def scale_in(role, removals, running, count)
      hosts = role.hosts & removals.keys
      run_hook "pre-scale-in", role: role.name, hosts: hosts.join(","), replicas: count.to_s

      on(hosts) do |host|
        leaving = removals.fetch(host.to_s).to_h { |replica| [ replica, running[host.to_s][replica] ] }
        Dash::Cli::Scale::ReplicaLeave.new(host, role, leaving, self, running: running[host.to_s].keys).run
      end

      removals.each { |host, replicas| replicas.each { |replica| say "Removed #{role.replica_name(replica, running[host][replica])} on #{host}" } }

      run_hook "post-scale-in", role: role.name, hosts: hosts.join(","), replicas: count.to_s
    end

    def print_status(role)
      return say("#{role[:role]}: #{role[:error]}", :red) if role[:error]

      hosts = " on #{role[:scale][:min]} to #{role[:scale][:max]} hosts" if role[:scale]
      say "#{role[:role]}: #{role[:total]} #{"container".pluralize(role[:total])} (replicas min #{role[:min]}, max #{role[:max]} per host#{hosts})"

      role[:hosts].each do |host, replicas|
        say format("  %-20s %-3s %s", host, "-", "no replicas running") if replicas.empty?

        replicas.each do |replica|
          workers = "  #{replica[:workers] || "?"} #{"worker".pluralize(replica[:workers] || 2)}#{puma_status(replica)}" if role[:workers]
          say format("  %-20s %-3s %-20s %s%s", host, replica[:replica], replica[:version], replica[:status], workers)
        end
      end

      print_workers(role[:workers]) if role[:workers]
      role[:unread].each { |host| say format("  %-20s %-3s %s", host[:host], "-", "could not read (#{host[:error]})"), :red }
      Array(role[:members]).each { |member| print_member(member) }
    end

    # What a fresh dash-puma file says of a replica: booted (of Puma's target in cluster
    # mode, which a worker change moves first), busy threads, backlog, largest PSS.
    def puma_status(replica)
      return unless replica[:booted]

      target = " of Puma's target #{replica[:target]}" if replica[:target]
      pss = ", pss max #{Dash::Utils.human_bytes(replica[:pss_max])}" if replica[:pss_max]
      " (booted #{replica[:booted]}#{target}, busy #{replica[:busy]}/#{replica[:max]}, backlog #{replica[:backlog]}#{pss})"
    end

    def print_workers(workers)
      workers[:hosts].each do |host, plan|
        facts = [ ("#{plan[:cpus]} CPUs" if plan[:cpus]), ("fit #{plan[:fit]}" if plan[:fit]) ].compact.join(", ")
        source = [ (Dash::Cli::App::WorkerPlan::SOURCES[plan[:source]] unless plan[:source] == "computed"), "computed #{plan[:computed]}" ].compact.join(", ")
        say format("  %-20s %s", host, "#{workers[:env]}: a deploy boots #{plan[:target] || "?"} (#{source}#{", #{facts}" if facts.present?})")
      end
    end

    def print_member(member)
      orphan = " - orphan: started, but runs nothing of the role" if member[:orphan]
      say format("  member %-12s %-20s %s%s", member[:id] || "?", member[:host], member[:state], orphan), (:yellow if member[:orphan])
    end
end
