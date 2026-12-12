require "test_helper"
require "tmpdir"

# test/fixtures/autoscale/ladder.jsonl replayed with deploy_with_scale_workers.yml: web as a
# worker ladder (1.1.1.1 runs 2 workers, base 2, ceiling 4), one container recorded
# throughout, a tick every 30 seconds from T, the proxy signal at 80ms until T + 180, then 5ms
# until T + 2400. Band 25-50ms, up after 30s, down after 10m, container step 2, cooldown up
# 60 / down 600.
class AutoscaleSimulationWorkersTest < ActiveSupport::TestCase
  T = Time.utc(2026, 10, 15, 2, 0, 0)
  FIXTURE = File.expand_path("../fixtures/autoscale/ladder.jsonl", __dir__)

  setup do
    @dir = Dir.mktmpdir
  end

  teardown do
    FileUtils.rm_rf(@dir)
  end

  test "workers step up to the ceiling, then a container is added; on the way down containers go first, then workers to base" do
    assert_equal [ [ 30, "scale_out_workers", 2, 3 ], [ 90, "scale_out_workers", 3, 4 ], [ 150, "scale_out", 1, 3 ],
      [ 810, "scale_in", 3, 1 ], [ 1410, "scale_in_workers", 4, 3 ], [ 2010, "scale_in_workers", 3, 2 ] ], actions(replay(FIXTURE))
  end

  test "the summary counts the worker steps apart from the container ones" do
    web = web(replay(FIXTURE))

    assert_equal({ scale_outs: 1, scale_ins: 1, worker_scale_outs: 2, worker_scale_ins: 2, peak: 3, minimum: 1, container_seconds: 3720 }, web[:simulated])
    assert_equal({ scale_outs: 0, scale_ins: 0, worker_scale_outs: 0, worker_scale_ins: 0, peak: 1, minimum: 1, container_seconds: 2400 }, web[:recorded])
  end

  test "a recording without worker data replays as if every host ran its base with no room above it: containers only" do
    result = replay(lines { |inputs| inputs.delete("workers") })

    assert_equal [ [ 30, "scale_out", 1, 3 ], [ 90, "scale_out", 3, 5 ], [ 150, "scale_out", 5, 6 ],
      [ 810, "scale_in", 6, 4 ], [ 1410, "scale_in", 4, 2 ], [ 2010, "scale_in", 2, 1 ] ], actions(result)
    assert_equal [ "above_threshold", "workers_at_ceiling" ], web(result)[:actions].first[:reasons]
  end

  test "recorded workers that could not be counted hold the replay, as they held live" do
    result = replay(lines { |inputs| inputs["workers"]["1.1.1.1"]["live"] = [ nil ] })

    assert_empty actions(result)
  end

  test "a recorded host whose entry is not an object holds the replay instead of ending it" do
    [ nil, "2", [ 2 ] ].each do |read|
      result = replay(lines { |inputs| inputs["workers"]["1.1.1.1"] = read })

      assert_empty actions(result), read.inspect
    end

    result = replay(lines { |inputs| inputs["workers"]["1.1.1.1"]["base"] = "2" })
    assert_empty actions(result)

    [ "2", 2, true ].each do |live|
      result = replay(lines { |inputs| inputs["workers"]["1.1.1.1"]["live"] = live })

      assert_empty actions(result), live.inspect
    end
  end

  test "a recorded worker step counts workers, never containers, in the recorded summary" do
    result = replay(lines do |inputs, decision, index|
      decision.merge!("action" => "scale_out_workers", "from" => 2, "to" => 3) if index == 1
    end)

    assert_equal({ scale_outs: 0, scale_ins: 0, worker_scale_outs: 1, worker_scale_ins: 0, peak: 1, minimum: 1, container_seconds: 2400 }, web(result)[:recorded])
  end

  test "the free memory a host had caps the replayed steps by what the simulated workers took of it" do
    result = replay(lines { |inputs| inputs["workers"]["1.1.1.1"]["room"] = 1 })

    assert_equal [ [ 30, "scale_out_workers", 2, 3 ] ], actions(result).first(1)
    assert_not actions(result).any? { |_, action, from| action == "scale_out_workers" && from == 3 }, "the second step finds no room left"
  end

  private
    def lines
      File.readlines(FIXTURE).each_with_index.map do |line, index|
        tick = JSON.parse(line)
        decision = tick["decisions"].first
        yield decision["inputs"], decision, index
        JSON.generate(tick)
      end
    end

    def replay(source)
      path = source.is_a?(String) ? source : File.join(@dir, "record.jsonl").tap { |file| File.write(file, source.join("\n") + "\n") }
      Dash::Autoscale::Simulation.new(path: path, config: Dash::Configuration.create_from(config_file: Pathname.new(File.expand_path("../fixtures/deploy_with_scale_workers.yml", __dir__)))).run
    end

    def web(result)
      result[:roles].find { |role| role[:role] == "web" }
    end

    def actions(result)
      web(result).to_h.fetch(:actions, []).map { |decision| [ Time.iso8601(decision[:at]) - T, decision[:action], decision[:from], decision[:to] ] }
    end
end
