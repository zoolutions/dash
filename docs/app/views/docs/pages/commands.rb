# frozen_string_literal: true

# The CLI reference — every visible command, from the Thor descriptions.
class Views::Docs::Pages::Commands < DocsUI::Page
  title "Commands"
  eyebrow "Reference"

  def lead = "The full dash CLI surface. Every command also answers --help."

  MAIN = [
    [ "dash setup", "Setup all accessories, push the env, and deploy app to servers" ],
    [ "dash deploy", "Deploy app to servers" ],
    [ "dash redeploy", "Deploy app without bootstrapping servers, starting the proxy, or pruning" ],
    [ "dash rollback [VERSION]", "Rollback app to VERSION" ],
    [ "dash details", "Show details about all containers" ],
    [ "dash audit", "Show audit log from servers; --json parses each line" ],
    [ "dash config", "Show combined config (including secrets!); --json adds the topology" ],
    [ "dash docs [SECTION]", "Show dash configuration documentation" ],
    [ "dash doctor", "Diagnose deploy readiness of servers, registry, proxy, ports, DNS, certificates, per-role readiness gates, and proxy drift; --json exits 1 on a failure" ],
    [ "dash mcp", "Serve read-only diagnostics to an AI agent over stdio (Model Context Protocol) — see Debugging" ],
    [ "dash init", "Create config stub in config/deploy.yml and secrets stub in .dash" ],
    [ "dash remove", "Remove the proxy, app, accessories, and registry session from servers" ],
    [ "dash migrate", "Move this project's .kamal directory to .dash" ],
    [ "dash upgrade", "Upgrade from Kamal 1.x to 2.0" ],
    [ "dash version", "Show dash version" ]
  ].freeze

  APP = [
    [ "boot", "Boot app on servers (or reboot app if already running)" ],
    [ "start / stop", "Start or stop existing app containers on servers" ],
    [ "exec [CMD...]", "Execute a custom command on servers within the app container" ],
    [ "logs", "Show log lines from app on servers" ],
    [ "details", "Show details about app containers" ],
    [ "containers / images", "Show app containers / images on servers; containers --json for every slot as a document" ],
    [ "stale_containers", "Detect app stale containers" ],
    [ "stats", "Show CPU, memory, network and block I/O of the app containers; --json" ],
    [ "workers [ROLE]", "Show each container's Puma workers from its dash-puma stats file; --json" ],
    [ "live / maintenance", "Switch the app between live and maintenance mode" ],
    [ "rollout <deploy|set|stop>", "Manage a canary rollout of a new version through the proxy — see Canary rollout" ],
    [ "remove", "Remove app containers and images from servers" ],
    [ "version", "Show app version currently running on servers" ]
  ].freeze

  PROXY = [
    [ "boot", "Boot proxy on servers" ],
    [ "boot_config <set|get|reset>", "Manage proxy boot configuration" ],
    [ "reboot", "Reboot proxy on servers (stop, remove, start new container)" ],
    [ "start / stop / restart", "Manage the existing proxy container on servers" ],
    [ "details", "Show details about proxy container from servers" ],
    [ "services", "Show what dash-proxy routes for this deploy per proxy host and on the load balancer; --json" ],
    [ "drift", "Compare the running containers with the proxy and load balancer targets; --json" ],
    [ "logs", "Show log lines from proxy on servers" ],
    [ "loadbalancer <info|start|stop|logs|deploy>", "Manage the load balancer" ],
    [ "cache <stats|purge>", "Manage the response cache" ],
    [ "domains <refresh|list|stats>", "Manage dynamic TLS domains" ],
    [ "networks refresh", "Fetch the prefixes of the ASNs proxy/deny_networks names into .dash/deny_networks.lock.yml" ],
    [ "export_certs LOCAL_PATH", "Export the TLS certificate store to a local archive (contains private keys)" ],
    [ "import_certs", "Import certificates from a Traefik acme.json or an exported archive" ],
    [ "remove", "Remove proxy container and image from servers" ]
  ].freeze

  ACCESSORY = [
    [ "boot [NAME]", "Boot new accessory service on host (NAME=all boots all)" ],
    [ "reboot [NAME]", "Reboot existing accessory on host" ],
    [ "start / stop / restart [NAME]", "Manage the existing accessory container" ],
    [ "details [NAME]", "Show details about accessory on host" ],
    [ "exec [NAME] [CMD...]", "Execute a custom command within the accessory container" ],
    [ "logs [NAME]", "Show log lines from accessory on host" ],
    [ "stats [NAME]", "Show CPU, memory, network and block I/O of an accessory (NAME=all for every one); --json" ],
    [ "remove [NAME]", "Remove accessory container, image and data directory from host" ],
    [ "upgrade", "Upgrade accessories from Kamal 1.x to 2.0" ]
  ].freeze

  BUILD = [
    [ "deliver", "Build app and push app image to registry then pull image on servers" ],
    [ "push / pull", "Build and push the image to the registry / pull it onto servers" ],
    [ "create / remove / details", "Manage the buildx build setup" ],
    [ "dev", "Build the working directory, tag it as dirty, push to the local image store" ]
  ].freeze

  SCALE = [
    [ "set ROLE COUNT", "Run COUNT containers of ROLE across its hosts, within its replicas bounds" ],
    [ "workers ROLE COUNT", "Run COUNT worker processes in every container of ROLE with the app server's signals, or a re-boot at the running version when signals: false or a container does not answer, and keep COUNT for later deploys; auto forgets it, so the next deploy computes again (running containers keep theirs); --timeout, --hosts" ],
    [ "status [ROLE]", "Show the containers of each role per host, and live and computed workers; --json for a document" ]
  ].freeze

  AUTOSCALE = [
    [ "run", "Run the controller: every interval, scale each role with a scale/schedule or scale/signal toward its target; --once, --dry-run, --metrics-port, --record, --takeover" ],
    [ "explain ROLE", "Evaluate ROLE as the next tick would, with every input, without acting; --json" ],
    [ "signal ROLE", "Read one live sample of ROLE's signal and each guard, with latencies, from this machine; --json" ],
    [ "simulate --samples FILE", "Replay a --record file with deploy.yml's thresholds now: every simulated action, a summary per role; --roles, --json" ],
    [ "history [ROLE]", "Show the controller's last decisions; --lines, --json" ],
    [ "status", "Show which controller runs, when it last ticked, and the paused roles; --json" ],
    [ "pause ROLE", "Keep the controller off ROLE, for good or --for a while (30m, 2h, 1d)" ],
    [ "resume ROLE", "Let the controller scale ROLE again" ]
  ].freeze

  OTHERS = [
    [ "dash server bootstrap", "Set up Docker to run dash apps" ],
    [ "dash server exec", "Run a custom command on the server" ],
    [ "dash server stats", "Show load, memory, swap, disk and uptime of the servers; --json" ],
    [ "dash registry <setup|remove|login|logout>", "Manage the local registry or remote registry sessions" ],
    [ "dash lock <status|acquire|release>", "Manage the deploy lock; --server targets the shared server lock instead; status --json" ],
    [ "dash prune <all|images|containers>", "Prune old application images and stopped containers" ],
    [ "dash secrets <fetch|extract|print>", "Helpers for extracting secrets from a vault" ],
    [ "dash report [--last N] [--json]", "Print the last saved deploy report, or a trend over the last N; --json for the reports themselves" ],
    [ "dash report path", "Print the directory saved reports are written to" ]
  ].freeze

  def content
    everyday
    app_commands
    proxy_commands
    accessory_commands
    build_commands
    scale_commands
    autoscale_commands
    other_commands
    deploy_lock
  end

  private

  def everyday
    DocsUI::Section("Main commands") do
      command_table MAIN
      md <<~'MD'
        `setup` for the first deploy, `deploy` for every one after,
        `rollback` when it goes wrong, `doctor` when you are not sure it will
        go right. `dash docs` prints the same configuration reference the
        [Configuration](/docs/configuration) pages here are generated from.
        `migrate` renames a kamal project's `.kamal/` to `.dash/` — see
        [From kamal](/docs/from-kamal). The `--json` flags and `dash mcp` are
        covered in [Debugging](/docs/debugging).

        `--rolling` on `upgrade`, `proxy reboot`, and `proxy upgrade` walks the
        hosts one at a time instead of in parallel — see
        [Rolling restarts](/docs/worker-roles#rolling-restarts).
      MD
    end
  end

  def app_commands
    DocsUI::Section("dash app", description: "Manage application containers.") do
      subcommand_table APP
    end
  end

  def proxy_commands
    DocsUI::Section("dash proxy", description: "Manage the proxy and its dash-only features.") do
      subcommand_table PROXY
      md <<~'MD'
        The `loadbalancer`, `cache`, `domains`, and `export_certs`/`import_certs`
        commands are dash-only — see [Load balancing](/docs/load-balancing),
        [Response caching](/docs/caching), and
        [SAN batching & wildcards](/docs/certificates).
      MD
    end
  end

  def accessory_commands
    DocsUI::Section("dash accessory", description: "Manage accessories (db/redis/search).") do
      subcommand_table ACCESSORY
    end
  end

  def build_commands
    DocsUI::Section("dash build", description: "Build the application image.") do
      subcommand_table BUILD
    end
  end

  def scale_commands
    DocsUI::Section("dash scale", description: "Change how many containers of a role run, without a deploy.") do
      subcommand_table SCALE
      md <<~'MD'
        The count is in containers across the role's hosts, spread evenly
        within each host's `replicas` bounds, at the version already running.
        It takes the deploy lock, and the next deploy keeps it. dash-only — see
        [Replicas](/docs/worker-roles#replicas). `dash scale workers` changes the
        worker processes inside each container instead — see
        [Worker processes](/docs/worker-processes).
      MD
    end
  end

  def autoscale_commands
    DocsUI::Section("dash autoscale", description: "Hold each scheduled or signalled role at its target, and read what the controller decided.") do
      subcommand_table AUTOSCALE
      md <<~'MD'
        The controller scales through `dash scale set`, under the deploy lock,
        and keeps its heartbeat, decision log and pauses on one host
        (`autoscale.controller`, or the primary host without it), so every
        operator's checkout reads the same state. How to run it, and
        the keys it reads, are in [Autoscale](/docs/autoscale) and under
        `scale` in [Roles](/docs/role). dash-only.
      MD
    end
  end

  def other_commands
    DocsUI::Section("server, registry, lock, prune, secrets, report") do
      command_table OTHERS
    end
  end

  def deploy_lock
    DocsUI::Section("The deploy lock", description: "One deploy per destination at a time, and how to clear a lock a cancelled job left behind.") do
      md <<~'MD'
        Every locked command (`deploy`, `redeploy`, `rollback`, `scale`, …)
        creates `.dash/lock-<service>-<destination>` (`.dash/lock-<service>`
        without a destination) on the primary host and
        removes it on the way out: on success, on an error, and on `Ctrl-C`
        (`SIGINT`) or a `SIGTERM`. A release that fails after the command
        failed is printed; the original error still decides the exit status.

        A CI runner that cancels or times out a job sends `SIGINT`, then
        `SIGTERM`, then `SIGKILL` a few seconds later. A release still in
        flight when the next signal lands does not finish, and the lock stays.
        Add a step that runs after a cancelled or timed-out deploy and
        releases the lock only if this run took it:

        ```bash
        lock=$(dash lock status --json -d staging | jq .lock)
        if [ "$(jq -r .held <<<"$lock")" = true ] &&
           [ "$(jq -r .version <<<"$lock")" = "$VERSION" ] &&
           [ "$(jq -r .message <<<"$lock")" = "Automatic deploy lock" ]; then
          dash lock release -d staging
        fi
        ```

        `$VERSION` is the `--version` the deploy used. A lock with another
        version or message belongs to someone else: leave it. The version and
        message name a revision, not a run, so this is only safe when no other
        run can deploy that destination meanwhile: put every deploy job for a
        destination in one `concurrency:` group with `cancel-in-progress:
        false`, and run the step in the same job.

        Commands that touch the proxy, and `dash prune`, also hold the shared
        server lock, which is released first, so a cancel can leave it too.
        The proxy commands that hold it take it on the load balancer host as
        well, except `dash proxy boot --skip-loadbalancer`. It is shared by
        every app and destination on those hosts and `--json` does not report
        it: read `dash lock status --server`, and run
        `dash lock release --server` only when nothing that takes it is
        running on those hosts: no deploy, proxy command or prune, for any app
        or destination.

        A cancel that lands inside the acquire itself can leave the lock
        directory without its details. `dash lock status` then reports it
        held with the message *No lock details, an acquire was interrupted*,
        and `--json` shows `held: true` with no version, so the guarded step
        above leaves it alone and `--lock-wait` fails at once instead of
        waiting. Check that no deploy is running, then `dash lock release`.
        The shared server lock can be left the same way; `dash lock status
        --server` shows it per host, and `dash lock release --server` clears it.
      MD
    end
  end

  def command_table(rows)
    DocsUI::Table(
      [ "Command", "What it does" ],
      rows.map { |command, description| [ [ :code, command ], description ] }
    )
  end

  def subcommand_table(rows)
    DocsUI::Table(
      [ "Subcommand", "What it does" ],
      rows.map { |command, description| [ [ :code, command ], description ] }
    )
  end
end
