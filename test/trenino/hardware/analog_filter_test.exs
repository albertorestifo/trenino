defmodule Trenino.Hardware.AnalogFilterTest do
  use ExUnit.Case, async: true

  alias Trenino.Hardware.AnalogFilter

  @vectors "test/support/fixtures/analog_filter_vectors.json"
           |> File.read!()
           |> Jason.decode!()

  describe "constants" do
    test "match the reference" do
      assert Enum.map(AnalogFilter.ladder(), &Tuple.to_list/1) == @vectors["ladder"]
      assert AnalogFilter.default_level() == @vectors["default_level"]
      assert AnalogFilter.default() == {3, 5}
    end
  end

  describe "run/3 matches every reference vector" do
    for %{"name" => name} = vector <- @vectors["cases"] do
      @vector vector
      test name do
        %{
          "hysteresis" => h,
          "smoothing" => s,
          "modulus" => m,
          "input" => input,
          "output" => output
        } = @vector

        expected = Enum.map(output, fn [tick, value] -> {tick, value} end)
        assert AnalogFilter.run({h, s}, m, input) == expected
      end
    end
  end

  describe "choose_level/1 matches every reference capture" do
    for %{"name" => name} = capture <- @vectors["levels"] do
      @capture capture
      test name do
        %{"input" => input, "level" => level, "saturated" => saturated} = @capture
        assert AnalogFilter.choose_level(input) == {level, saturated}
      end
    end
  end

  describe "chatter/3" do
    test "a constant capture never chatters" do
      assert AnalogFilter.chatter(1, 2, List.duplicate(512, 500)) == 0
    end

    test "a two-code flicker chatters at the lightest level only" do
      xs = for i <- 0..499, do: 511 + rem(i, 2)
      assert AnalogFilter.chatter(1, 0, xs) > 0
      assert AnalogFilter.chatter(2, 3, xs) == 0
    end
  end

  describe "levels" do
    test "params_for_level/1 and level_for/2 are inverse" do
      for level <- 1..10 do
        {h, s} = AnalogFilter.params_for_level(level)
        assert AnalogFilter.level_for(h, s) == level
      end

      assert AnalogFilter.level_for(nil, nil) == 4
      assert AnalogFilter.level_for(5, 1) == nil
    end

    test "effective/2 falls back to the defaults" do
      assert AnalogFilter.effective(nil, nil) == {3, 5}
      assert AnalogFilter.effective(12, 6) == {12, 6}
    end

    test "labels" do
      assert Enum.map(1..10, &AnalogFilter.label/1) ==
               List.duplicate("Light", 4) ++
                 List.duplicate("Medium", 3) ++ List.duplicate("Heavy", 3)
    end

    test "fine/1" do
      assert AnalogFilter.fine(1) == 1
      assert AnalogFilter.fine(3) == 1
      assert AnalogFilter.fine(24) == 12
    end
  end

  describe "still-capture analysis" do
    test "median/1 floors the mean of the middle pair" do
      assert AnalogFilter.median([3, 1, 2]) == 2
      assert AnalogFilter.median([1, 2]) == 1
      assert AnalogFilter.median([-3, -2]) == -3
    end

    test "robust_sigma/1 and peak_to_peak/1" do
      xs = [500, 501, 499, 500, 502, 498, 500]
      assert AnalogFilter.robust_sigma(xs) == 1.48
      assert AnalogFilter.peak_to_peak(xs) == 4
      assert AnalogFilter.robust_sigma(List.duplicate(7, 10)) == 0.0
    end

    test "moved?/2 sees a drift but not noise" do
      noise = for i <- 0..499, do: 500 + rem(i * 7, 5) - 2
      refute AnalogFilter.moved?(noise)

      settled_late = List.duplicate(500, 400) ++ List.duplicate(510, 100)
      assert AnalogFilter.moved?(settled_late)

      # A move in the middle of the capture is not mistaken for noise.
      assert AnalogFilter.moved?(List.duplicate(500, 250) ++ List.duplicate(600, 250))

      # At most 3 counts is never movement.
      refute AnalogFilter.moved?(List.duplicate(500, 250) ++ List.duplicate(503, 250))
    end

    test "unwrap/2 follows a circular capture across zero" do
      assert AnalogFilter.unwrap([16_382, 16_383, 0, 1, 0, 16_383], 16_384) ==
               [16_382, 16_383, 16_384, 16_385, 16_384, 16_383]

      assert AnalogFilter.unwrap([1, 0, 16_383], 16_384) == [1, 0, -1]
      assert AnalogFilter.unwrap([5, 6], 0) == [5, 6]
    end
  end
end
