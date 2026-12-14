# frozen_string_literal: true

# Sizing the forked worker processes of an app server (Puma, Unicorn, Pitchfork) per host,
# the deploy's memory preflight, and changing the count at runtime with signals. Key-by-key
# detail lives in the generated Roles reference; this page explains how the pieces fit.
class Views::Docs::Pages::WorkerProcesses < DocsUI::Page
  title "Worker processes"
  eyebrow "Deploying"

  def lead = "Size the app server's workers per host from its CPUs and memory, and change them without a redeploy."

  def content
    why
    sizing
    preflight
    runtime
    autoscaling
    dash_puma
    reading_it
  end

  private

  def why
    DocsUI::Section("Why one env var is not enough") do
      md <<~'MD'
        `replicas` and `dash scale set` change how many containers run. The
        processes inside a container, the cluster workers Puma, Unicorn and
        Pitchfork fork from a preloaded master, are a plain env var
        (`WEB_CONCURRENCY` by convention). That has three costs:

        - **One value per role.** Every host gets the same count, whatever its size.
        - **No memory model.** A count that suits the CPUs can still exhaust the
          RAM during a deploy, when the old and the new container both run for
          the whole boot-and-drain window. On a host with no swap that stalls the
          host: workers miss their check-ins, logs back up, health checks hang.
        - **Redeploy to change it.** A new count needs a deploy, which runs that
          overlap again on every host.

        The `workers:` block on a role fixes all three. Without it nothing
        changes: the variable is whatever `env` says.
      MD
    end
  end

  def sizing
    DocsUI::Section("Sizing per host") do
      md <<~'MD'
        dash reads each host's online CPUs and `MemTotal` before it boots there,
        and sets the count with `--env` on that host's `docker run`:

        ```
        count  = clamp(min(floor(cpus × per_cpu), fit), min, max)
        usable = MemTotal × (1 − headroom)
        steady = base_memory + count × memory
        boot   = base_memory + count × boot_memory
        need   = replicas × (overlap ? steady + boot : steady)
        fit    = the largest count with need ≤ usable
        ```

        `memory` is what one worker costs after warm-up (its private memory, not
        what `ps` shows shared with the master); `base_memory` is the master and
        its preloaded heap, counted once per container. Without `memory` only the
        CPUs count.

        An app that recycles a worker past a size (a memory watcher with a high
        cap) sets `memory` to the cap and `boot_memory` to what a worker weighs
        in a freshly booted container: during a deploy the new container sits
        beside the old one at boot size, not at the cap. `boot_memory` defaults
        to `memory` and can be no more than it.

        `fit` assumes the role has the host's memory to itself, so roles that
        share a host need a `headroom` that leaves room for each other.
        Every deploy sizes each host afresh, unless `dash scale workers` recorded a
        count there (below). The deploy names each host's count and where it came from:

        ```
        Booting web on 10.0.0.11 with 3 workers in WEB_CONCURRENCY (computed; 4 CPUs, 7.6 GiB, fit 3)
        ```

        A `WEB_CONCURRENCY` you set yourself in `env` still wins, with a warning,
        so an existing deploy.yml keeps working until you remove it.
      MD
      DocsUI::Code(<<~YAML, filename: "config/deploy.yml", lexer: :yaml)
        servers:
          web:
            hosts: [ 10.0.0.11, 10.0.0.12 ]
            workers:
              memory: 900M        # per worker, after warm-up (its cap)
              boot_memory: 400M   # per worker in a freshly booted container
              base_memory: 700M   # the master and its preloaded heap
              min: 1
              max: 8
      YAML
    end
  end

  def preflight
    DocsUI::Section("The memory preflight") do
      md <<~'MD'
        Right before `docker run` on each host, the deploy reads the host's
        `MemAvailable`, which already counts the containers running now. When
        the new containers need more than that, less the headroom, the host fails
        before it starts anything, and the message names the numbers:

        ```
        web on 10.0.0.11 needs 2.4 GiB for 1 container of 2 workers (700 MiB base + 2 × 900 MiB),
        but 1.4 GiB is free: 2.0 GiB available less 15% headroom (614 MiB of 4.0 GiB)
        ```

        The new containers count at `boot_memory` a worker, since the old ones
        stop once they are up (`… (700 MiB base + 2 × 400 MiB at boot)`). A
        replica that `dash scale set` adds, or a rollout target, runs beside
        containers that stay, and counts at `memory`. A rollout target's count
        comes from a fit with both versions at `memory`; with `boot_memory`
        under the overlap, either one also fits beside the running containers
        at the workers they run.

        A role that boots after the primary, on a host the primary shares, reads
        `MemAvailable` again once the primary's new container is up.
        `boot/memory_check: warn` (top level, or on the role's own `boot`)
        prints the same line and boots anyway. `dash doctor` runs the same check
        per host, under **Workers**, so you can see it before a deploy.
      MD
    end
  end

  def runtime
    DocsUI::Section("Changing the count at runtime") do
      md <<~'MD'
        `dash scale workers web 3` takes the deploy lock and changes every
        running container of the role in place: it sends the master
        `signals/up` (TTIN) or `signals/down` (TTOU), once per worker of
        difference, then waits on the host until `docker top` shows the count
        (with dash-puma, until Puma targets and has the count booted).
        No second container starts, so the host never holds old and new at once.
        Before any signal, it checks that the workers it adds fit what each host
        has free, the same way and with the same `boot/memory_check` as a deploy.

        Each host that reaches the count records it, and every later deploy
        boots with it, clamped to `min`, `max` and the fit.
        `dash scale workers web auto` forgets the recorded count, so deploys size
        each host from its CPUs and memory again; the running containers keep
        what they run until then. A role whose `env` sets the variable by hand is
        refused: that value would win at the next re-boot.

        A signal changes the running server, not the container's env, so a
        container that restarts on its own (a crash under the restart policy, a
        Docker or host restart) comes back with the count it booted with, until
        the next deploy. The record is per host: a host that joins later, or a
        pool member started after the change, boots its computed count, and one
        that was down when you ran `auto` keeps its record.

        Puma, Unicorn and Pitchfork all answer TTIN and TTOU, but a supervisor
        such as Thruster or tini does not pass them on. With `master: auto`, the
        default, dash reads PID 1's name through `/proc` inside the container
        each time it signals. When it is not a supervisor (`thrust`, `thruster`,
        `tini`, `dumb-init`, `docker-init`), PID 1 gets the signal. When it is,
        the candidates are the children of every supervisor reached from PID 1
        through supervisors only: a supervisor child is descended into, never
        signalled. A Rails image's `CMD ["./bin/thrust", "./bin/rails", "server"]`,
        `docker run --init`, or both at once, need nothing set. Set
        `master: child` for a supervisor dash does not know by name: its
        candidates are the children of PID 1.

        A supervisor at PID 1 also adopts every orphan in the container, so it
        often has other children: a daemon the boot script left behind, or a
        child that exited and was never reaped. Both skip a zombie, a process with
        an empty command line and a process with no handler for the signal. Of the
        rest, depth first (each supervisor's children by PID, a supervisor child's
        own children in its place), the first that is the parent of a
        `process_pattern` process (the master forks the workers) gets the signal,
        else the first.
        When none qualifies, the host's warning names each candidate and why it
        was skipped. `auto` and `child` need `sh` in the image to
        read the process tree; an image without it sets `master: pid1`, which
        signals PID 1 with `docker kill` and so works only when the app server
        itself is PID 1.
        `auto` and `child` send nothing to a process that does not catch the
        signal, since it would stop or kill a wrapper; that host is re-booted.
        `process_pattern` is the text dash counts workers by (Puma's
        `cluster worker` by default).

        A host whose container cannot be counted, does not take the signal, or
        does not reach the count within `--timeout` seconds is re-booted
        instead, at the version it runs, with the new count. `signals: false`
        always re-boots, one host at a time. A re-boot brings back the old and new
        overlap for that host, so the memory preflight runs first.
      MD
    end
  end

  def autoscaling
    DocsUI::Section("Autoscaling: workers before containers") do
      md <<~'MD'
        A role with both `workers:` (signals on) and a `scale/signal` is a
        worker ladder: `dash autoscale run` adds a worker to every container
        before it adds a container. A forked worker comes from the master's
        preloaded, copy-on-write memory in seconds, with no image pull and no
        old-plus-new overlap, so it is the cheapest capacity a host has.

        - **Scale-out.** Above the band for `up/for`, outside `cooldown/up`,
          with no `hold_when` guard over its bound, each host below its
          ceiling steps up by `workers/step` (default 1). The ceiling is
          `workers/max`, or the overlap-aware fit when lower, so the ladder
          never records a count a deploy cannot boot next to the old container.
          It is never below the host's base, the count a deploy boots anyway: a
          host whose fit is under its base has no worker rung to climb.
          Containers (and pool members) are added only once every host is at
          its ceiling (`workers_at_ceiling`).
        - **Scale-in, in reverse.** Below the band for `down/for`, outside
          `cooldown/down`, containers go first, down to the floor; then each
          host above its base (the count a deploy computes there) steps down by
          `workers/step`. A host back at its base forgets its record, so deploys
          size it afresh (when removing the record fails, dash warns and the
          next deploy boots the recorded count).
        - **Memory.** With `workers/memory` set, the workers a step adds must
          fit what the host has free now, as `dash scale workers` checks;
          `boot/memory_check: warn` skips this, as it does for a deploy. A host
          that lacks it stays at its count while the others step; when every
          host below its ceiling lacks it, the role holds
          (`workers_below_ceiling`, naming the hosts) rather than add
          containers.
        - **No re-boot.** The controller signals only. A host that does not
          reach the count within 30 seconds fails the step (`action_failed`,
          naming the host): a re-boot would bring back the overlap the ladder
          avoids. The cooldown starts anyway, since some workers may have
          changed, so the next tick never steps again from a half-changed count.
          On a step down that host's record goes too (the slow worker still
          exits), so its next deploy sizes it afresh; a missed step up keeps the
          record of what ran before. When a record cannot be removed, dash warns
          and the next deploy boots the recorded count.
        - **Uneven containers.** Every container of a host goes to one count, so
          a host left with different counts by a failed step moves toward one:
          its lowest up on scale-out, its highest down on scale-in.

        Both rungs share the band, the guards, the cooldowns, the warmup and the
        decision log. Workers that cannot be counted, or a host whose CPUs (or
        memory, with `workers/memory` set) cannot be read, so it has no base or
        ceiling, hold the role (`missing_data`). The controller owns the count:
        a manual `dash scale workers` stays until the controller's next step on
        that host moves it, which waits on the band, the cooldowns and the
        guards like any other step, and never comes while the role is paused.
        A ladder role must set `workers/max`, and must not set the
        `workers/env` variable in `env`.

        **Upgrading.** A role that already has `workers:` and a `scale/signal`
        becomes a ladder on its own, since `signals` defaults on. Without
        `workers/max`, or with the variable set by hand in `env`, deploy.yml no
        longer loads until you fix it. A role whose app server does not answer
        the signals (a supervisor at PID 1 that `master` cannot see past, a
        `process_pattern` that matches nothing) would hold at the worker rung
        and never add containers: check it with `dash scale workers` first (an
        unanswered signal there falls back to a re-boot of that host, so run it
        when a re-boot is acceptable), or set `workers/signals: false` to keep
        autoscaling by containers only.

        The decisions are `scale_out_workers` and `scale_in_workers`, counted in
        workers per container with each host's target in
        `inputs.workers_targets`. `dash autoscale explain` prints each host's
        live workers, base, ceiling and room; the metrics endpoint serves
        `dash_autoscale_workers{role,host}`; `dash autoscale simulate` replays
        the rung from the worker counts a `--record` file holds. A recording
        without them replays as if every host ran its base with no room above
        it: containers only.
      MD
    end
  end

  def dash_puma
    DocsUI::Section("Booted workers with dash-puma") do
      md <<~'MD'
        Without help, dash counts workers by process title in `docker top`, which
        cannot tell a worker that is booting from one that serves. The
        [dash-puma](https://github.com/zoolutions/dash-puma) gem has Puma's master
        keep a stats file in the container, which dash reads with one
        `docker exec … cat` per container:

        ```ruby
        # Gemfile
        gem "dash-puma"

        # config/puma.rb
        plugin :dash
        ```

        While a container's file is fresh (written in the last 30 seconds, by the
        host's clock) and Puma runs in cluster mode, dash:

        - counts the **booted** workers, so `dash scale status`, its `--json`, the
          MCP `scale_status` tool see what serves, not what was forked. The
          autoscaler's worker ladder steps from Puma's worker target, the count
          the signals move, so a step taken while a worker boots or exits is
          never applied twice;
        - sends `dash scale workers` signals by Puma's own worker target, so a
          worker still booting or exiting is never signalled twice, and waits until
          Puma has the count booted. A worker that boots the app itself (no
          `preload_app`) can take longer than the 30-second default: give
          `--timeout` enough to cover a worker's boot, or the host is re-booted
          instead. The autoscaler always waits 30 seconds, and a step that misses
          it counts as failed (the workers still arrive);
        - adds each replica's booted workers, Puma's target, busy and total
          threads, backlog and largest worker PSS to `dash scale status`. A file
          dated more than a second ahead of the host's clock is never fresh.

        `dash app workers [ROLE]` (and `--json`, and the MCP `puma_workers` tool)
        shows every container's file: a summary, then each worker's pid, phase,
        booted state, busy threads, backlog, requests and PSS. The file sits at
        `DASH_PUMA_STATS` (default `/tmp/dash-puma/stats.json`), the one-line booted
        file beside it or at `DASH_PUMA_BOOTED`: set either in the role's `env`
        `clear`, never as a secret, since dash reads the path from there.

        `dash doctor` checks, under **Puma**:

        - that `stop_timeout` covers Puma's `worker_shutdown_timeout` plus 5
          seconds, since `docker stop` kills a container that has not stopped in
          time, in-flight requests and all. Without `stop_timeout`, a proxied role
          gets its `options/stop-timeout` or docker's 10 seconds, and a role
          without the proxy its `drain_timeout`. A deploy drains a proxied role
          through dash-proxy first, but `dash app stop` and a host shutdown do
          not;
        - with `workers/memory`, that no worker's PSS exceeds it, since the memory
          fit would then over-pack the host;
        - a stale, future-dated or malformed file, or one of a schema this dash
          does not read;
        - a container without the file beside one that has it, since the checks
          above then see only part of the host.

        A proxied role without the file gets a hint to install dash-puma. Without the
        gem, with a stale file or in single mode, scaling, `dash scale status` and
        the autoscaler count process titles as before; `dash app workers` and
        `dash doctor` report the file's state instead.
      MD
    end
  end

  def reading_it
    DocsUI::Section("Reading it") do
      md <<~'MD'
        - `dash scale status web` shows each container's live workers and, per
          host, what a deploy would boot there; `--json` and the MCP
          `scale_status` tool carry the same under `workers`.
        - `dash doctor` reports the fit per host: ok, a warning where even `min`
          workers cannot fit old and new containers together, and a failure where
          a deploy now would fail its preflight.
        - `dash app workers` shows each container's Puma workers, with dash-puma.
        - The hooks `pre-scale-workers` and `post-scale-workers` get
          `DASH_ROLE`, `DASH_HOSTS` and `DASH_WORKERS`.

        Every key is in the [Roles](/docs/role) reference.
      MD
    end
  end
end
