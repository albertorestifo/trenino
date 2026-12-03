defmodule TreninoWeb.ConfigurationEditLive.ValueThrottleTest do
  use ExUnit.Case, async: true

  alias TreninoWeb.ConfigurationEditLive.ValueThrottle

  test "the first value is shown at once, later ones are held until the flush" do
    {:show, throttle} = ValueThrottle.push(ValueThrottle.new(), 3, 100)
    assert ValueThrottle.running?(throttle)

    {:hold, throttle} = ValueThrottle.push(throttle, 3, 101)
    {:hold, throttle} = ValueThrottle.push(throttle, 4, 7)

    {values, throttled, throttle} = ValueThrottle.flush(throttle, 0)
    assert values == %{3 => 101, 4 => 7}
    # One held value per pin is a short delay, not throttling.
    assert MapSet.size(throttled) == 0
    assert ValueThrottle.running?(throttle)

    # A quiet interval ends it; the next value shows at once again.
    {values, _throttled, throttle} = ValueThrottle.flush(throttle, 100)
    assert values == %{}
    refute ValueThrottle.running?(throttle)
    assert {:show, _} = ValueThrottle.push(throttle, 3, 102)
  end

  test "a pin whose held value was replaced is throttled, and the newest value wins" do
    {:show, throttle} = ValueThrottle.push(ValueThrottle.new(), 3, 0)

    throttle =
      Enum.reduce(1..25, throttle, fn value, throttle ->
        {:hold, throttle} = ValueThrottle.push(throttle, 3, value)
        throttle
      end)

    {:hold, throttle} = ValueThrottle.push(throttle, 4, 1)

    {values, throttled, _throttle} = ValueThrottle.flush(throttle, 0)
    assert values == %{3 => 25, 4 => 1}
    assert throttled == MapSet.new([3])
  end

  test "the throttled mark outlives the burst by label_ms, then the throttle stops" do
    {:show, throttle} = ValueThrottle.push(ValueThrottle.new(), 3, 0)
    {:hold, throttle} = ValueThrottle.push(throttle, 3, 1)
    {:hold, throttle} = ValueThrottle.push(throttle, 3, 2)
    {_values, throttled, throttle} = ValueThrottle.flush(throttle, 1_000)
    assert throttled == MapSet.new([3])

    {values, throttled, throttle} =
      ValueThrottle.flush(throttle, 1_000 + ValueThrottle.label_ms() - 1)

    assert values == %{}
    assert throttled == MapSet.new([3])
    assert ValueThrottle.running?(throttle)

    {_values, throttled, throttle} =
      ValueThrottle.flush(throttle, 1_000 + ValueThrottle.label_ms())

    assert MapSet.size(throttled) == 0
    refute ValueThrottle.running?(throttle)
  end

  test "discard forgets the held value of one pin only" do
    {:show, throttle} = ValueThrottle.push(ValueThrottle.new(), 3, 0)
    {:hold, throttle} = ValueThrottle.push(throttle, 3, 1)
    {:hold, throttle} = ValueThrottle.push(throttle, 3, 2)
    {:hold, throttle} = ValueThrottle.push(throttle, 4, 9)

    {values, throttled, _throttle} =
      throttle |> ValueThrottle.discard(3) |> ValueThrottle.flush(0)

    assert values == %{4 => 9}
    assert MapSet.size(throttled) == 0
  end

  test "reset forgets held values and labels but keeps the flush that is due" do
    {:show, throttle} = ValueThrottle.push(ValueThrottle.new(), 3, 0)
    {:hold, throttle} = ValueThrottle.push(throttle, 3, 1)
    {:hold, throttle} = ValueThrottle.push(throttle, 3, 2)
    {_values, _throttled, throttle} = ValueThrottle.flush(throttle, 0)
    {:hold, throttle} = ValueThrottle.push(throttle, 3, 3)

    throttle = ValueThrottle.reset(throttle)
    # Still running: the caller's timer is pending, so a new value must not start another.
    assert {:hold, throttle} = ValueThrottle.push(throttle, 3, 4)

    {values, throttled, throttle} = throttle |> ValueThrottle.reset() |> ValueThrottle.flush(10)
    assert values == %{}
    assert MapSet.size(throttled) == 0
    refute ValueThrottle.running?(throttle)
  end
end
