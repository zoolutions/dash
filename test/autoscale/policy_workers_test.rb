require "test_helper"

# payments as a worker ladder: workers 1-6 per container, step 1; replicas 1-2 on 1 to 3
# hosts (1 to 6 containers), a Sidekiq signal held between 2 and 10 seconds (up after 30s,
# down after 600s), container step 2, cooldown up 60 / down 600, a Postgres guard above 180.
class AutoscalePolicyWorkersTest < ActiveSupport::TestCase
  NOW = Time.utc(2026, 10, 6, 12, 0)

  setup do
    @scale = { "min" => 1, "max" => 3, "step" => 2, "warmup" => 300, "cooldown" => { "up" => 60, "down" => 600 },
      "signal" => { "source" => "sidekiq", "queues" => [ "default" ] },
      "up" => { "above" => 10, "for" => 30 }, "down" => { "below" => 2, "for" => 600 },
      "hold_when" => [ { "source" => "postgres", "query" => "SELECT count(*) FROM pg_stat_activity", "above" => 180 } ] }
    @workers = { "memory" => "500M", "min" => 1, "max" => 6 }
  end

  test "above the band, a host below its ceiling gets more workers before any container is added" do
    decision = above(current: 2, workers: { "1.1.1.3" => host([ 2, 2 ], ceiling: 4) })

    assert_equal [ "scale_out_workers", 2, 3, [ "above_threshold", "workers_below_ceiling" ] ], tuple(decision)
    assert_equal({ "1.1.1.3" => 3 }, decision.inputs[:workers_targets])
    assert_equal 2, decision.inputs[:current]
    assert_equal "payments: scale_out_workers 2 -> 3 workers per container (above_threshold: 20 > 10 for 45s, " \
      "workers_below_ceiling: 1.1.1.3 2 -> 3 of 4)", decision.summary
  end

  test "every host steps by workers/step toward its own ceiling" do
    @workers["step"] = 2
    decision = above(current: 2, workers: { "1.1.1.3" => host([ 2 ], ceiling: 3), "10.0.0.22" => host([ 1 ], ceiling: 5) })

    assert_equal({ "1.1.1.3" => 3, "10.0.0.22" => 3 }, decision.inputs[:workers_targets])
    assert_equal [ 1, 3 ], [ decision.from, decision.to ]
  end

  test "once every host is at its ceiling, the container rung moves, and says why" do
    decision = above(current: 2, workers: { "1.1.1.3" => host([ 4, 4 ], ceiling: 4) })

    assert_equal [ "scale_out", 2, 4, [ "above_threshold", "workers_at_ceiling" ] ], tuple(decision)
  end

  test "a host above its ceiling (a container step lowered the fit) counts as at it: never a worker sent away on scale-out" do
    decision = above(current: 2, workers: { "1.1.1.3" => host([ 5, 5 ], ceiling: 3) })

    assert_equal "scale_out", decision.action
  end

  test "at max containers with every host at its ceiling it holds at_max" do
    assert_equal [ "hold", [ "at_max" ] ], tuple(above(current: 6, workers: { "1.1.1.3" => host([ 4 ], ceiling: 4) })).values_at(0, 3)
  end

  test "a host refused by the growth check holds at its count while the others step" do
    decision = above(current: 2, workers: { "1.1.1.3" => host([ 2, 2 ], ceiling: 4, room: 1), "10.0.0.22" => host([ 2 ], ceiling: 4) })

    assert_equal "scale_out_workers", decision.action
    assert_equal({ "10.0.0.22" => 3 }, decision.inputs[:workers_targets])
    assert_equal({ "1.1.1.3" => { target: 3, added: 2, room: 1 } }, decision.inputs[:workers_refused])
    assert_match "1.1.1.3 held at 2: 2 more workers, 1 fits free memory", decision.summary
  end

  test "every host below its ceiling refused by the growth check: it holds, naming them, rather than add containers" do
    decision = above(current: 2, workers: { "1.1.1.3" => host([ 2 ], ceiling: 4, room: 0), "10.0.0.22" => host([ 4 ], ceiling: 4) })

    assert_equal [ "hold", 2, 2, [ "workers_below_ceiling" ] ], tuple(decision)
    assert_equal({ "1.1.1.3" => { target: 3, added: 1, room: 0 } }, decision.inputs[:workers_refused])
    assert_equal "payments: hold at 2 (workers_below_ceiling: 1.1.1.3 held at 2: 1 more worker, 0 fit free memory)", decision.summary
  end

  test "a guard holds the worker rung too" do
    decision = above(current: 2, workers: { "1.1.1.3" => host([ 2 ], ceiling: 4) }, guards: [ guard(195) ])

    assert_equal [ "hold", [ "held_by_guard" ] ], [ decision.action, decision.reasons ]
  end

  test "cooldown/up spans both rungs: a container scale-out holds the worker rung and the other way round" do
    decision = above(current: 2, workers: { "1.1.1.3" => host([ 2 ], ceiling: 4) }, history: { last_scale_out_at: NOW - 20 })

    assert_equal [ "hold", [ "cooldown" ] ], [ decision.action, decision.reasons ]
    assert_equal NOW + 40, decision.eligible_at
  end

  test "workers that could not be counted hold the role with missing_data, naming the hosts" do
    decision = above(current: 2, workers: { "1.1.1.3" => host(nil), "10.0.0.22" => host([ 2, 0 ]) })

    assert_equal [ "hold", [ "missing_data" ] ], [ decision.action, decision.reasons ]
    assert_equal "the workers of payments on 1.1.1.3, 10.0.0.22 could not be read (a worker count, the CPUs or the memory), or Puma is still booting or stopping one", decision.error
  end

  test "no worker reading at all holds with missing_data too" do
    decision = above(current: 2, workers: nil)

    assert_equal [ "hold", [ "missing_data" ] ], [ decision.action, decision.reasons ]
    assert_equal "the workers of payments could not be read (a worker count, the CPUs or the memory)", decision.error
  end

  test "a host whose CPUs were not read has no base: the role holds rather than size it down to min" do
    decision = below(current: 1, workers: { "1.1.1.3" => host([ 4 ], base: nil, ceiling: nil) })

    assert_equal [ "hold", [ "missing_data" ] ], [ decision.action, decision.reasons ]
  end

  test "on a multi-host step the headline spans every host: lowest to highest out, highest to lowest in" do
    out = above(current: 2, workers: { "1.1.1.3" => host([ 3 ], ceiling: 5), "10.0.0.22" => host([ 2 ], ceiling: 5) })
    assert_equal [ 2, 4 ], [ out.from, out.to ]

    down = below(current: 1, workers: { "1.1.1.3" => host([ 4 ], base: 2), "10.0.0.22" => host([ 3 ], base: 2) })
    assert_equal [ "scale_in_workers", 4, 2 ], tuple(down).first(3)
    assert_match "workers_above_base: 1.1.1.3 4 -> 3, base 2; 10.0.0.22 3 -> 2, base 2", down.summary
  end

  test "below the band, containers above the floor go first" do
    decision = below(current: 4, workers: { "1.1.1.3" => host([ 4, 4 ], base: 2), "10.0.0.22" => host([ 4, 4 ], base: 2) })

    assert_equal [ "scale_in", 4, 2, [ "below_threshold" ] ], tuple(decision)
  end

  test "at the container floor, hosts above their base give workers back by workers/step" do
    decision = below(current: 1, workers: { "1.1.1.3" => host([ 4 ], base: 2) })

    assert_equal [ "scale_in_workers", 4, 3, [ "below_threshold", "workers_above_base" ] ], tuple(decision)
    assert_equal({ "1.1.1.3" => 3 }, decision.inputs[:workers_targets])
    assert_match "workers_above_base: 1.1.1.3 4 -> 3, base 2", decision.summary
  end

  test "at the floor and at base it holds at_target" do
    decision = below(current: 1, workers: { "1.1.1.3" => host([ 2 ], base: 2) })

    assert_equal [ "hold", [ "at_target" ] ], [ decision.action, decision.reasons ]
  end

  test "below the band for less than down.for it holds, with workers above base too" do
    decision = below(current: 1, since: NOW - 60, workers: { "1.1.1.3" => host([ 4 ], base: 2) })

    assert_equal [ "hold", [ "below_threshold" ] ], [ decision.action, decision.reasons ]
  end

  test "cooldown/down spans both rungs, and a warming member holds the worker rung too" do
    workers = { "1.1.1.3" => host([ 4 ], base: 2) }

    cooling = below(current: 1, workers: workers, history: { last_scale_out_at: NOW - 30 })
    assert_equal [ "hold", [ "cooldown" ] ], [ cooling.action, cooling.reasons ]

    warming = below(current: 1, workers: workers, warming: { "10.0.0.22" => NOW - 10 })
    assert_equal [ "hold", [ "warming_up" ] ], [ warming.action, warming.reasons ]
  end

  test "the per-host workers ride in the inputs, JSON-safe" do
    inputs = above(current: 2, workers: { "1.1.1.3" => host([ 2, 2 ], ceiling: 4, room: 3) }).to_h[:inputs]

    assert_equal({ "1.1.1.3" => { live: [ 2, 2 ], base: 2, ceiling: 4, room: 3 } }, inputs[:workers])
    assert_equal 1, inputs[:workers_step]
  end

  test "a role without workers decides exactly as before, and records no workers" do
    @workers = nil
    decision = above(current: 2, workers: nil)

    assert_equal [ "scale_out", 2, 4, [ "above_threshold" ] ], tuple(decision)
    assert_not decision.inputs.key?(:workers)
  end

  test "a role whose workers take no signals (signals: false) is no ladder" do
    @workers["signals"] = false

    assert_equal [ "scale_out", 2, 4, [ "above_threshold" ] ], tuple(above(current: 2, workers: nil))
  end

  test "a schedule floor scales containers out at once, whatever the workers" do
    @scale["schedule"] = [ { "cron" => "0 12 * * *", "for" => "1h", "min" => 4 } ]
    decision = decide(current: 2, value: 5, workers: { "1.1.1.3" => host([ 2 ], ceiling: 4) })

    assert_equal [ "scale_out", 2, 4, [ "at_min" ] ].first(3), tuple(decision).first(3)
  end

  private
    def above(current:, workers:, **inputs)
      decide(current: current, value: 20, above_since: NOW - 45, workers: workers, **inputs)
    end

    def below(current:, workers:, since: NOW - 700, **inputs)
      decide(current: current, value: 1, below_since: since, workers: workers, **inputs)
    end

    def decide(current:, value:, workers:, above_since: nil, below_since: nil, guards: [], **inputs)
      Dash::Autoscale::Policy.new(role: role, now: NOW, time_zone: ActiveSupport::TimeZone["UTC"], current: current,
        signal: Dash::Autoscale::Sample.new(value: value, at: NOW), guards: guards,
        breach: { above_since: above_since, below_since: below_since }, workers: workers, **inputs).decide
    end

    def host(live, base: 2, ceiling: 4, room: nil)
      { live: live, base: base, ceiling: ceiling, room: room }
    end

    def guard(value)
      Dash::Autoscale::Guard::Reading.new(index: 0, source: "postgres", above: 180, sample: Dash::Autoscale::Sample.new(value: value, at: NOW))
    end

    def tuple(decision)
      [ decision.action, decision.from, decision.to, decision.reasons ]
    end

    def role
      payments = { "hosts" => [ "1.1.1.3" ], "cmd" => "bundle exec sidekiq", "healthcheck" => false,
        "replicas" => { "min" => 1, "max" => 2 }, "scale" => @scale }
      payments["workers"] = @workers if @workers

      Dash::Configuration.new({
        service: "app", image: "dhh/app", registry: { "username" => "dhh", "password" => "secret" }, builder: { "arch" => "amd64" },
        servers: { "web" => [ "1.1.1.1" ], "payments" => payments },
        autoscale: { "provider" => { "upcloud" => { "username" => "u", "password" => "p" } },
          "redis" => { "url" => "redis://cache:6379" }, "postgres" => { "url" => "postgres://db/app" } }
      }).role(:payments)
    end
end
