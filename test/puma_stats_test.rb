require "test_helper"

class PumaStatsTest < ActiveSupport::TestCase
  WRITTEN_AT = 1797069602 # 2026-12-12T10:00:02Z, the `at` of every fixture

  test "reads a cluster file of schema 1" do
    stats = parse(:cluster, now: WRITTEN_AT + 2)

    assert stats.cluster?
    assert_equal [ "8.2.0", 1, 0, 3, 3 ], [ stats.puma, stats.pid, stats.phase, stats.workers_target, stats.booted_workers ]
    assert_equal 30, stats.shutdown_budget
    assert_equal [ 2, 3, 0 ], [ stats.busy_threads, stats.max_threads, stats.backlog ]
    assert_in_delta 2.0 / 3, stats.utilization
    assert_equal 301000000, stats.max_worker_pss
    assert_in_delta 1.75, stats.age
    assert stats.fresh?
    assert_equal [ { index: 0, pid: 12, phase: 0, booted: true, shutting_down: false, last_checkin: "2026-12-12T10:00:00.000Z",
      busy_threads: 2, max_threads: 3, backlog: 0, requests_count: 1042, rss_bytes: 512000000, pss_bytes: 301000000 } ], stats.workers
  end

  test "sums only the workers that serve: booted and not shutting down; pool numbers are null before a check-in" do
    stats = parse(:cluster_booting, now: WRITTEN_AT)

    assert_equal [ 3, 1 ], [ stats.workers_target, stats.booted_workers ]
    assert_equal [ 5, 5, 2 ], [ stats.busy_threads, stats.max_threads, stats.backlog ]
    assert_equal 1.0, stats.utilization
    assert_equal 410000000, stats.max_worker_pss, "the largest PSS of any worker, the one shutting down included"
    assert_equal 25, stats.shutdown_budget
    assert_nil stats.workers[1][:busy_threads]
  end

  test "a single-mode server has no worker shutdown budget, and memory may be left out" do
    stats = parse(:single, now: WRITTEN_AT)

    assert_not stats.cluster?
    assert_nil stats.shutdown_budget
    assert_nil stats.max_worker_pss
    assert_equal [ 1, 5, 0.2 ], [ stats.busy_threads, stats.max_threads, stats.utilization ]
    assert_nil stats.workers.first[:pss_bytes]
  end

  test "no serving worker with numbers has no utilization rather than a division by zero" do
    stats = Dash::PumaStats.parse(JSON.generate(fixture(:cluster).merge("booted_workers" => 0, "workers" => [])), now: WRITTEN_AT)

    assert_equal [ 0, 0, 0 ], [ stats.busy_threads, stats.max_threads, stats.backlog ]
    assert_nil stats.utilization
    assert_nil stats.max_worker_pss
  end

  test "a file older than 30 seconds against the host's clock is stale" do
    assert parse(:cluster, now: WRITTEN_AT + 30).fresh?
    assert_not parse(:cluster, now: WRITTEN_AT + 31).fresh?
  end

  test "rejects a file of another schema, naming it" do
    error = assert_raises(Dash::PumaStats::Error) { Dash::PumaStats.parse(File.read(path(:schema_2)), now: WRITTEN_AT) }

    assert_equal "the dash-puma stats file is schema 2, this dash reads schema 1: upgrade dash", error.message
  end

  test "rejects what is not a stats file" do
    assert_raises(Dash::PumaStats::Error) { Dash::PumaStats.parse("not json", now: WRITTEN_AT) }
    assert_raises(Dash::PumaStats::Error) { Dash::PumaStats.parse("[1]", now: WRITTEN_AT) }
    assert_raises(Dash::PumaStats::Error) { Dash::PumaStats.parse(JSON.generate(fixture(:cluster).except("workers")), now: WRITTEN_AT) }
    assert_raises(Dash::PumaStats::Error) { Dash::PumaStats.parse(JSON.generate(fixture(:cluster).merge("at" => "yesterday")), now: WRITTEN_AT) }
  end

  test "capture reads one host's answer: its clock, then a stats file or nothing per container" do
    output = "#{WRITTEN_AT + 40}\napp-web-999\t#{compact(:cluster)}\napp-web.2-999\t\napp-web.3-999\t{\"schema\":2}\n"

    readings = Dash::PumaStats.capture(output)

    assert_equal [ "app-web-999", "app-web.2-999", "app-web.3-999" ], readings.keys
    assert_equal [ "stale", "absent", "invalid" ], readings.values.map(&:state)
    assert_equal 3, readings["app-web-999"].stats.booted_workers
    assert_nil readings["app-web-999"].fresh, "a stale file counts as absent"
    assert_match "schema 2", readings["app-web.3-999"].error
    assert_equal "fresh", Dash::PumaStats.capture("#{WRITTEN_AT}\napp-web-999\t#{compact(:cluster)}\n")["app-web-999"].state
  end

  test "a count that is not a whole number, or bytes that are not UTF-8, read as an invalid file" do
    assert_raises(Dash::PumaStats::Error) { Dash::PumaStats.parse(JSON.generate(fixture(:cluster).merge("workers_target" => "3")), now: WRITTEN_AT) }

    garbage = Dash::PumaStats.capture("#{WRITTEN_AT}\napp-web-999\t\xff\xfe\x00garbage\n".b)["app-web-999"]
    assert_equal "invalid", garbage.state

    inside = JSON.generate(fixture(:cluster).merge("puma" => "8.2.0-\xff".b.force_encoding("UTF-8").scrub)).sub("\uFFFD", "\xff".b.force_encoding("UTF-8")).b
    reading = Dash::PumaStats.capture("#{WRITTEN_AT}\napp-web-999\t".b + inside + "\n".b)["app-web-999"]
    assert_equal "fresh", reading.state
    assert JSON.generate(reading.stats.to_h), "a bad byte inside a string must not break --json"
  end

  test "a shutdown of the wrong type, or a negative one, is left out rather than raised" do
    assert_nil Dash::PumaStats.parse(JSON.generate(fixture(:cluster).merge("shutdown" => "30")), now: WRITTEN_AT).shutdown_budget
    assert_nil Dash::PumaStats.parse(JSON.generate(fixture(:cluster).merge("shutdown" => { "worker_shutdown_timeout" => -5 })), now: WRITTEN_AT).shutdown_budget
  end

  test "a negative count, or a worker field of the wrong type, reads as an invalid file" do
    worker = fixture(:cluster)["workers"].first
    { "workers_target" => -1, "booted_workers" => -2 }.each do |field, value|
      error = assert_raises(Dash::PumaStats::Error) { Dash::PumaStats.parse(JSON.generate(fixture(:cluster).merge(field => value)), now: WRITTEN_AT) }
      assert_equal "the dash-puma stats file's #{field} is #{value}, not a whole number", error.message
    end

    [ { "pss_bytes" => "big" }, { "busy_threads" => -1 }, { "max_threads" => 2.5 }, { "booted" => "yes" }, { "last_checkin" => 5 } ].each do |bad|
      assert_raises(Dash::PumaStats::Error, bad.inspect) { Dash::PumaStats.parse(JSON.generate(fixture(:cluster).merge("workers" => [ worker.merge(bad) ])), now: WRITTEN_AT) }
    end

    assert_equal "the dash-puma stats file's workers[1].pid is \"12\", not a whole number",
      assert_raises(Dash::PumaStats::Error) { Dash::PumaStats.parse(JSON.generate(fixture(:cluster).merge("workers" => [ worker, worker.merge("pid" => "12") ])), now: WRITTEN_AT) }.message
    assert parse(:cluster_booting, now: WRITTEN_AT).fresh?, "null pool numbers before a check-in are valid"
  end

  test "a file dated within the clock's second is zero seconds old; one further ahead is never fresh" do
    within = parse(:cluster, now: WRITTEN_AT)
    assert_equal [ 0, true, false ], [ within.age, within.fresh?, within.ahead? ]

    assert parse(:cluster, now: WRITTEN_AT - 1).fresh?, "one whole second ahead, as the booted-file wait allows"

    ahead = parse(:cluster, now: WRITTEN_AT - 2)
    assert_equal [ 0, false, true ], [ ahead.age, ahead.fresh?, ahead.ahead? ]
    assert_equal [ "stale", true ], Dash::PumaStats.capture("#{WRITTEN_AT - 2}\napp-web-999\t#{compact(:cluster)}\n")["app-web-999"].then { |reading| [ reading.state, reading.stats.to_h[:ahead] ] }
  end

  test "a cluster file without Puma's target or booted count gives nothing to count from" do
    { "workers_target" => nil, "booted_workers" => nil }.each do |field, value|
      reading = Dash::PumaStats.capture("#{WRITTEN_AT}\napp-web-999\t#{JSON.generate(fixture(:cluster).merge(field => value))}\n")["app-web-999"]
      assert_equal "fresh", reading.state
      assert_nil reading.countable, field
    end
    assert Dash::PumaStats.capture("#{WRITTEN_AT}\napp-web-999\t#{compact(:cluster)}\n")["app-web-999"].countable
  end

  test "capture is nil when the containers could not be listed, and empty when none run" do
    assert_nil Dash::PumaStats.capture("#{WRITTEN_AT}\n--unreadable--\n")
    assert_equal({}, Dash::PumaStats.capture("#{WRITTEN_AT}\n"))
  end

  test "capture without the host's clock judges no file fresh" do
    reading = Dash::PumaStats.capture("\napp-web-999\t#{compact(:cluster)}\n")["app-web-999"]

    assert_equal "stale", reading.state
    assert_nil reading.stats.age
  end

  test "the files' paths come from the role's env, as dash-puma reads them" do
    assert_equal [ "/tmp/dash-puma/stats.json", "/tmp/dash-puma/booted" ], Dash::PumaStats.paths({})
    assert_equal [ "/var/run/app/stats.json", "/var/run/app/booted" ], Dash::PumaStats.paths("DASH_PUMA_STATS" => "/var/run/app/stats.json")
    assert_equal [ "/tmp/dash-puma/stats.json", "/run/booted" ], Dash::PumaStats.paths("DASH_PUMA_STATS" => " ", "DASH_PUMA_BOOTED" => "/run/booted")
  end

  test "to_h is the summary and the workers, for JSON" do
    summary = parse(:cluster, now: WRITTEN_AT + 2).to_h

    assert_equal [ "8.2.0", "cluster", 3, 3, 30, 2, 3, 0, 301000000, 1.8 ],
      summary.values_at(:puma, :mode, :workers_target, :booted_workers, :shutdown_budget, :busy_threads, :max_threads, :backlog, :max_worker_pss, :age)
    assert_equal 1, summary[:workers].size
  end

  private
    def path(name) = File.expand_path("fixtures/puma_stats/#{name}.json", __dir__)

    def fixture(name) = JSON.parse(File.read(path(name)))

    def compact(name) = JSON.generate(fixture(name))

    def parse(name, now:) = Dash::PumaStats.parse(File.read(path(name)), now: now)
end
