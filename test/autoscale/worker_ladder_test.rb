require "test_helper"

class AutoscaleWorkerLadderTest < ActiveSupport::TestCase
  test "a host below its ceiling steps up by step, never past the ceiling" do
    ladder = ladder({ "a" => host([ 2, 2 ], ceiling: 4), "b" => host([ 3 ], ceiling: 4) }, step: 2)

    assert_equal({ "a" => 4, "b" => 4 }, ladder.out_targets)
    assert_equal({}, ladder.refused)
  end

  test "a host at or above its ceiling stays where it is (a container step lowers the fit under its workers)" do
    ladder = ladder({ "a" => host([ 4 ], ceiling: 4), "b" => host([ 5, 5 ], ceiling: 3), "c" => host([ 2 ], ceiling: 3) })

    assert_equal({ "c" => 3 }, ladder.out_targets)
  end

  test "a host whose containers run different counts (a step that half failed) steps its lowest up, never one down" do
    assert_equal({ "a" => 3 }, ladder({ "a" => host([ 2, 3 ], ceiling: 5) }).out_targets)
    assert_equal({ "a" => 3 }, ladder({ "a" => host([ 2, 3 ], ceiling: 3) }).out_targets, "the container at 3 is not stranded below a ceiling of 3")
    assert_equal({ "a" => 5 }, ladder({ "a" => host([ 2, 5 ], ceiling: 5) }).out_targets)
    assert_equal({}, ladder({ "a" => host([ 2, 6 ], ceiling: 5) }).out_targets, "a container above the ceiling is never sent a worker away on scale-out")
  end

  test "a host without the free memory for the workers a step adds is refused, the others step" do
    ladder = ladder({ "a" => host([ 2, 2 ], ceiling: 4, room: 1), "b" => host([ 2 ], ceiling: 4, room: 1), "c" => host([ 2 ], ceiling: 4) })

    assert_equal({ "b" => 3, "c" => 3 }, ladder.out_targets)
    assert_equal({ "a" => { target: 3, added: 2, room: 1 } }, ladder.refused)
  end

  test "a host above its base steps down by step, never below base" do
    ladder = ladder({ "a" => host([ 4, 4 ], base: 2), "b" => host([ 3 ], base: 2), "c" => host([ 2 ], base: 2) }, step: 2)

    assert_equal({ "a" => 2, "b" => 2 }, ladder.in_targets)
  end

  test "a host whose containers run different counts steps its highest down, never one up past base" do
    assert_equal({ "a" => 4 }, ladder({ "a" => host([ 4, 5 ], base: 2) }).in_targets)
    assert_equal({ "a" => 2 }, ladder({ "a" => host([ 2, 3 ], base: 2) }).in_targets, "the container at 3 is not stranded above base")
    assert_equal({ "a" => 2 }, ladder({ "a" => host([ 1, 3 ], base: 2) }).in_targets)
  end

  test "a host with a container whose workers could not be counted is unread; a host with no containers is left out" do
    ladder = ladder({ "a" => host(nil), "b" => host([ 2, 0 ]), "c" => host([]), "d" => host([ 2 ]) })

    assert_equal [ "a", "b" ], ladder.unread
    assert_equal({ "d" => 3 }, ladder.out_targets)
  end

  test "a host whose CPUs or memory could not be read has no base or ceiling: unread, never sized down to min" do
    ladder = ladder({ "a" => host([ 3 ], base: nil, ceiling: nil), "b" => host([ 3 ]), "c" => host([ 3 ], base: nil), "d" => host([ 3 ], ceiling: nil) })

    assert_equal [ "a", "c", "d" ], ladder.unread
    assert_equal({ "b" => 2 }, ladder.in_targets)
  end

  test "no hosts: nothing to step either way" do
    ladder = ladder({})

    assert_equal [ {}, {}, [] ], [ ladder.out_targets, ladder.in_targets, ladder.unread ]
  end

  private
    def ladder(hosts, step: 1)
      Dash::Autoscale::WorkerLadder.new(hosts, step: step)
    end

    def host(live, base: 2, ceiling: 4, room: nil)
      { live: live, base: base, ceiling: ceiling, room: room }
    end
end
