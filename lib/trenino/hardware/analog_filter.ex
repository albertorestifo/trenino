defmodule Trenino.Hardware.AnalogFilter do
  @moduledoc """
  The analog input filter of firmware 3.5.0, and how the app chooses its strength.

  The firmware averages each analog input into 4 ms ticks and runs every tick value
  through a filter core with two parameters: `hysteresis` (1..64 counts) and `smoothing`
  (0..6). `run/3` is a bit-exact copy of that core (the shared reference is
  `test/support/fixtures/analog_filter_reference.py`; `analog_filter_vectors.json` beside it holds its
  vectors), so the app can replay a capture of raw ticks and see exactly what the
  controller would send.

  Calibration captures the input at rest for 2 s, replays the capture through every
  level of `ladder/0` and keeps the lightest level that stays silent, plus
  2 levels of margin (`choose_level/1`). An input that was never measured uses
  `default/0`.

  All filter maths is integer maths on Q8 fixed point values, as in the firmware.
  """

  import Bitwise

  alias Trenino.Hardware.AngleSensor

  @settle_ticks 38
  @keepalive_ticks 500
  @fast_shift 2
  @margin_levels 2
  @default_level 4
  @max_ticks 65_535

  @ladder [{1, 2}, {2, 3}, {2, 4}, {3, 5}, {4, 5}, {6, 5}, {8, 6}, {12, 6}, {16, 6}, {24, 6}]

  @mad_to_sigma 1.4826

  @typedoc "Counts the filter output must move before a value is sent (1..64)."
  @type hysteresis :: 1..64
  @typedoc "How heavily the output is smoothed at rest (0..6, a shift)."
  @type smoothing :: 0..6
  @typedoc "Filter parameters: `{hysteresis, smoothing}`."
  @type params :: {hysteresis(), smoothing()}
  @typedoc "A filter level, 1 (lightest) to 10 (heaviest)."
  @type level :: 1..10
  @typedoc "0 for a linear sensor, the number of counts in a turn for a circular one."
  @type modulus :: non_neg_integer()

  defmodule Core do
    @moduledoc """
    State of one filter core (see `Trenino.Hardware.AnalogFilter.update/2`).

    `fast` and `y` are Q8 (counts × 256); `last_sent` is in counts.
    """

    @type t :: %__MODULE__{
            hysteresis: pos_integer(),
            smoothing: non_neg_integer(),
            modulus: non_neg_integer(),
            primed: boolean(),
            fast: integer(),
            y: integer(),
            last_sent: integer(),
            ticks: non_neg_integer()
          }

    @enforce_keys [:hysteresis, :smoothing, :modulus]
    defstruct [
      :hysteresis,
      :smoothing,
      :modulus,
      primed: false,
      fast: 0,
      y: 0,
      last_sent: 0,
      ticks: 0
    ]
  end

  defmodule Measurement do
    @moduledoc """
    The result of a noise check (`Trenino.Hardware.AnalogFilter.measure/1`).

    `sigma` is the robust noise estimate in counts (2 places), `peak_to_peak` the spread
    of the capture, `level` the chosen filter level with its `hysteresis` and
    `smoothing`, and `saturated` is true when even the heaviest level was not silent.
    """

    @type t :: %__MODULE__{
            sigma: float(),
            peak_to_peak: non_neg_integer(),
            level: 1..10,
            saturated: boolean(),
            hysteresis: 1..64,
            smoothing: 0..6
          }

    @enforce_keys [:sigma, :peak_to_peak, :level, :saturated, :hysteresis, :smoothing]
    defstruct @enforce_keys
  end

  defmodule Summary do
    @moduledoc """
    How an input's filtering reads in the UI (`Trenino.Hardware.Input.filtering_summary/1`).

    `measured` is false until calibration measured the noise (the defaults apply);
    `noise` is the measured noise amplitude in counts (`±noise`), when known.
    """

    @type t :: %__MODULE__{
            measured: boolean(),
            level: 1..10 | nil,
            label: String.t(),
            noise: pos_integer() | nil
          }

    defstruct measured: false, level: nil, label: "Default", noise: nil
  end

  @doc "The filter parameters of levels 1 to 10, lightest first."
  @spec ladder() :: [params()]
  def ladder, do: @ladder

  @doc "The parameters used for an input that was never measured (level #{@default_level})."
  @spec default() :: params()
  def default, do: params_for_level(@default_level)

  @doc "The level used for an input that was never measured."
  @spec default_level() :: level()
  def default_level, do: @default_level

  @doc "The parameters of a level (1..10)."
  @spec params_for_level(level()) :: params()
  def params_for_level(level) when level in 1..10, do: Enum.at(@ladder, level - 1)

  @doc """
  The ladder level of a pair of parameters, or `nil` when the pair is not on the ladder.
  Two `nil`s (an input that was never measured) are the default level.
  """
  @spec level_for(hysteresis() | nil, smoothing() | nil) :: level() | nil
  def level_for(nil, nil), do: @default_level

  def level_for(hysteresis, smoothing) do
    case Enum.find_index(@ladder, &(&1 == {hysteresis, smoothing})) do
      nil -> nil
      index -> index + 1
    end
  end

  @doc """
  The parameters to use for stored filter values: the stored pair, or `default/0` when
  either is missing.
  """
  @spec effective(hysteresis() | nil, smoothing() | nil) :: params()
  def effective(hysteresis, smoothing) when is_integer(hysteresis) and is_integer(smoothing),
    do: {hysteresis, smoothing}

  def effective(_hysteresis, _smoothing), do: default()

  @doc "User-facing name of a level: Light (1-4), Medium (5-7) or Heavy (8-10)."
  @spec label(level()) :: String.t()
  def label(level) when level in 1..4, do: "Light"
  def label(level) when level in 5..7, do: "Medium"
  def label(level) when level in 8..10, do: "Heavy"

  @doc "The resolution at rest: the filter settles on changes of this many counts."
  @spec fine(hysteresis()) :: pos_integer()
  def fine(hysteresis), do: max(1, div(hysteresis, 2))

  # Filter core

  @doc "A fresh filter core."
  @spec new(params(), modulus()) :: Core.t()
  def new({hysteresis, smoothing}, modulus \\ 0)
      when hysteresis in 1..64 and smoothing in 0..6 and is_integer(modulus) and modulus >= 0,
      do: %Core{hysteresis: hysteresis, smoothing: smoothing, modulus: modulus}

  @doc """
  Feeds one tick value (counts) into the core. Returns the value the firmware would send
  for this tick (or `nil`) and the new core.
  """
  @spec update(Core.t(), integer()) :: {integer() | nil, Core.t()}
  def update(%Core{primed: false} = core, x) do
    xq = x <<< 8
    {x, %{core | primed: true, fast: xq, y: xq, last_sent: x, ticks: 0}}
  end

  def update(%Core{hysteresis: h, smoothing: s} = core, x) do
    xq = x <<< 8
    fast = norm(core, core.fast + shr(wrap(core, xq - core.fast), min(@fast_shift, s)))
    e = wrap(core, fast - core.y)

    y =
      if abs(e) >= h <<< 8,
        do: fast,
        else: norm(core, core.y + shr(e, s))

    ticks = min(core.ticks + 1, @max_ticks)
    core = %{core | fast: fast, y: y, ticks: ticks}
    dq = abs(wrap(core, y - (core.last_sent <<< 8)))
    fine_q = fine(h) <<< 8

    cond do
      dq >= h <<< 8 or (dq >= fine_q and ticks >= @settle_ticks) ->
        v = round_q8(core, y)
        {v, %{core | last_sent: v, ticks: 0}}

      ticks >= @keepalive_ticks ->
        # The keep-alive repeats the last sent value, so a resting input never changes.
        {core.last_sent, %{core | ticks: 0}}

      true ->
        {nil, core}
    end
  end

  @doc """
  Runs tick values through a fresh filter core. Returns what the firmware sends, as
  `{tick_index, value}` pairs.
  """
  @spec run(params(), modulus(), [integer()]) :: [{non_neg_integer(), integer()}]
  def run(params, modulus, ticks) do
    {out, _core} =
      ticks
      |> Enum.with_index()
      |> Enum.reduce({[], new(params, modulus)}, fn {x, i}, {acc, core} ->
        case update(core, x) do
          {nil, core} -> {acc, core}
          {v, core} -> {[{i, v} | acc], core}
        end
      end)

    Enum.reverse(out)
  end

  @doc """
  Value changes the filter sends while replaying a still capture (linear values).

  The capture is played twice and only the second pass counts, so the filter starts
  settled and the whole capture is judged. A keep-alive that repeats the value is not
  chatter.
  """
  @spec chatter(hysteresis(), smoothing(), [integer()]) :: non_neg_integer()
  def chatter(hysteresis, smoothing, xs) do
    n = length(xs)

    {count, _last, _core} =
      (xs ++ xs)
      |> Enum.with_index()
      |> Enum.reduce({0, nil, new({hysteresis, smoothing}, 0)}, fn {x, i}, {count, last, core} ->
        case update(core, x) do
          {nil, core} -> {count, last, core}
          {v, core} when i >= n and v != last -> {count + 1, v, core}
          {v, core} -> {count, v, core}
        end
      end)

    count
  end

  @doc """
  Chooses a level for a still capture (linear values: unwrap circular captures first).

  Returns `{level, saturated}`: #{@margin_levels} levels above the lightest level that is
  silent on the capture, at most 10; `saturated` when even level 10 is not silent.
  """
  @spec choose_level([integer(), ...]) :: {level(), boolean()}
  def choose_level([_ | _] = xs) do
    top = length(@ladder)

    @ladder
    |> Enum.with_index(1)
    |> Enum.find_value({top, true}, fn {{h, s}, level} ->
      if chatter(h, s, xs) == 0, do: {min(level + @margin_levels, top), false}
    end)
  end

  defp shr(d, shift) when d >= 0, do: d >>> shift
  defp shr(d, shift), do: -(-d >>> shift)

  # Shortest signed distance in Q8 for circular sensors.
  defp wrap(%Core{modulus: 0}, d), do: d

  defp wrap(%Core{modulus: m}, d) do
    mq = m <<< 8
    d = Integer.mod(d, mq)
    if d >= div(mq, 2), do: d - mq, else: d
  end

  defp norm(%Core{modulus: 0}, v), do: v
  defp norm(%Core{modulus: m}, v), do: Integer.mod(v, m <<< 8)

  defp round_q8(%Core{modulus: 0}, y), do: (y + 128) >>> 8
  defp round_q8(%Core{modulus: m}, y), do: Integer.mod((y + 128) >>> 8, m)

  # Still-capture analysis

  @doc """
  Measures a still capture (linear values: unwrap circular captures first) and chooses
  its filter level. Check `moved?/2` and `disturbed?/1` first: a capture of a moving or
  bumped lever measures the movement, not the noise.
  """
  @spec measure([integer()]) :: Measurement.t()
  def measure([_ | _] = xs) do
    {level, saturated} = choose_level(xs)
    {hysteresis, smoothing} = params_for_level(level)

    %Measurement{
      sigma: robust_sigma(xs),
      peak_to_peak: peak_to_peak(xs),
      level: level,
      saturated: saturated,
      hysteresis: hysteresis,
      smoothing: smoothing
    }
  end

  @doc """
  The noise of a measurement as users read it: half the peak-to-peak spread, rounded up,
  at least 1 (a clean pot flickering between two codes is "±1").
  """
  @spec noise_amplitude(non_neg_integer()) :: pos_integer()
  def noise_amplitude(peak_to_peak), do: max(1, div(peak_to_peak + 1, 2))

  @doc """
  The median as the reference computes it: the middle value, or the floored mean of the
  two middle values.
  """
  @spec median([integer()]) :: integer()
  def median([_ | _] = xs) do
    sorted = Enum.sort(xs)
    n = length(sorted)
    mid = div(n, 2)

    if rem(n, 2) == 1,
      do: Enum.at(sorted, mid),
      else: Integer.floor_div(Enum.at(sorted, mid - 1) + Enum.at(sorted, mid), 2)
  end

  @doc "Robust noise estimate in counts: 1.4826 × the median absolute deviation, 2 places."
  @spec robust_sigma([integer()]) :: float()
  def robust_sigma([_ | _] = xs) do
    m = median(xs)
    mad = xs |> Enum.map(&abs(&1 - m)) |> median()
    Float.round(@mad_to_sigma * mad, 2)
  end

  @doc "Highest minus lowest value."
  @spec peak_to_peak([integer()]) :: non_neg_integer()
  def peak_to_peak([_ | _] = xs) do
    {lo, hi} = Enum.min_max(xs)
    hi - lo
  end

  @doc """
  True when a still capture shows the lever moved: the medians of its first and last
  `window` samples differ by more than `max(3, 3 × sigma)` counts.

  Here sigma comes from the differences between neighbouring samples, so a move in the
  middle of the capture does not pass as noise.
  """
  @spec moved?([integer()], pos_integer()) :: boolean()
  def moved?(xs, window \\ 100) do
    first = xs |> Enum.take(window) |> median()
    last = xs |> Enum.take(-window) |> median()
    abs(last - first) > max(3, 3 * step_sigma(xs))
  end

  @doc """
  True when a still capture was disturbed by something other than noise: a bump that
  returned, or a single spike. Its peak-to-peak spread is more than `max(6, 8 × sigma)`
  counts, where sigma is the larger of `robust_sigma/1` and `step_sigma/1`.

  Gaussian noise spans about 6 sigma over 500 samples, so it is not disturbed; a clean
  pot (two codes) never is.
  """
  @spec disturbed?([integer(), ...]) :: boolean()
  def disturbed?([_ | _] = xs) do
    sigma = max(robust_sigma(xs), step_sigma(xs))
    peak_to_peak(xs) > max(6, 8 * sigma)
  end

  @doc """
  Noise estimate from the differences between neighbouring samples: 1.4826 × their
  median absolute value / sqrt(2). A slow move or a step in the middle of a capture
  barely changes it.
  """
  @spec step_sigma([integer(), ...]) :: float()
  def step_sigma([_]), do: 0.0

  # The difference of two samples has sqrt(2) times the noise of one.
  def step_sigma([_ | _] = xs) do
    steps = xs |> Enum.chunk_every(2, 1, :discard) |> Enum.map(fn [a, b] -> abs(b - a) end)
    @mad_to_sigma * median(steps) / :math.sqrt(2)
  end

  @doc """
  Unwraps circular values (positions on a turn of `modulus` counts) into one continuous
  scale that starts at the first value, adding the shortest step between neighbours.
  With modulus 0 the values are returned as they are.
  """
  @spec unwrap([integer()], modulus()) :: [integer()]
  def unwrap(xs, 0), do: xs
  def unwrap([], _modulus), do: []

  def unwrap([first | rest], modulus) do
    {out, _prev, _pos} =
      Enum.reduce(rest, {[first], first, first}, fn x, {acc, prev, pos} ->
        pos = pos + AngleSensor.shortest_delta(prev, x, modulus)
        {[pos | acc], x, pos}
      end)

    Enum.reverse(out)
  end
end
