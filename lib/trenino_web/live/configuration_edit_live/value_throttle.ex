defmodule TreninoWeb.ConfigurationEditLive.ValueThrottle do
  @moduledoc """
  Limits how often live input values reach the configuration page.

  A controller can send a moving or noisy analog input 250 times a second, and each
  value used to re-render the page. The first value after a quiet spell is shown at
  once; values that follow within `interval_ms/0` are held, the newest per pin winning,
  and shown together when the page calls `flush/2`. The page only passes analog
  values through here: buttons change rarely and are shown as they arrive.

  A pin is *throttled* when a held value was replaced by a newer one before it could be
  shown. It stays so for `label_ms/0` after the last time that happened, so the label
  does not flicker.
  """

  @default_interval_ms 100
  @label_ms 1_000

  @type pin :: non_neg_integer()

  @type t :: %__MODULE__{
          running: boolean(),
          pending: %{pin() => integer()},
          dropped: MapSet.t(pin()),
          throttled_at: %{pin() => integer()}
        }

  defstruct running: false, pending: %{}, dropped: MapSet.new(), throttled_at: %{}

  @doc "Time between two updates of the page, in ms."
  @spec interval_ms() :: pos_integer()
  def interval_ms,
    do: Application.get_env(:trenino, :input_value_display_interval_ms, @default_interval_ms)

  @doc "How long a pin stays marked as throttled after its last dropped value, in ms."
  @spec label_ms() :: pos_integer()
  def label_ms, do: @label_ms

  @spec new() :: t()
  def new, do: %__MODULE__{}

  @doc """
  Takes one value. `:show` means show it now and call `flush/2` after `interval_ms/0`;
  `:hold` means it will come out of the next flush.
  """
  @spec push(t(), pin(), integer()) :: {:show | :hold, t()}
  def push(%__MODULE__{running: false} = throttle, _pin, _value),
    do: {:show, %{throttle | running: true}}

  def push(%__MODULE__{pending: pending} = throttle, pin, value) do
    dropped =
      if is_map_key(pending, pin),
        do: MapSet.put(throttle.dropped, pin),
        else: throttle.dropped

    {:hold, %{throttle | pending: Map.put(pending, pin, value), dropped: dropped}}
  end

  @doc """
  Ends an interval. Returns the held values to show (newest per pin), the pins to mark
  as throttled, and the throttle. Call `flush/2` again after `interval_ms/0` while
  `running?/1` is true.
  """
  @spec flush(t(), integer()) :: {%{pin() => integer()}, MapSet.t(pin()), t()}
  def flush(%__MODULE__{} = throttle, now_ms) do
    throttled_at =
      throttle.dropped
      |> Enum.reduce(throttle.throttled_at, &Map.put(&2, &1, now_ms))
      |> Map.filter(fn {_pin, at} -> now_ms - at < @label_ms end)

    values = throttle.pending

    throttle = %{
      throttle
      | running: values != %{} or throttled_at != %{},
        pending: %{},
        dropped: MapSet.new(),
        throttled_at: throttled_at
    }

    {values, MapSet.new(Map.keys(throttled_at)), throttle}
  end

  @doc """
  Forgets the held value of one pin, for when something newer than it (a sensor
  failure) is already on the page.
  """
  @spec discard(t(), pin()) :: t()
  def discard(%__MODULE__{} = throttle, pin) do
    %{
      throttle
      | pending: Map.delete(throttle.pending, pin),
        dropped: MapSet.delete(throttle.dropped, pin)
    }
  end

  @doc """
  Forgets every held value and label, for when the controller changes or goes away.
  A flush that is already due stays due, so the caller never runs two timers.
  """
  @spec reset(t()) :: t()
  def reset(%__MODULE__{running: running}), do: %__MODULE__{running: running}

  @doc "True while a flush is due."
  @spec running?(t()) :: boolean()
  def running?(%__MODULE__{running: running}), do: running
end
