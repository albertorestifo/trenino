defmodule Trenino.Hardware.InputFaults do
  @moduledoc """
  The wiring faults of the inputs on one connected controller, for the current session.

  A fault comes from two places:

    * the device (`Trenino.Serial.Protocol.InputFault`): an analog pin with nothing on
      it (`:open`), or an angle sensor that stopped answering (`:no_response`);
    * the values themselves: a calibrated ADC input that reads the very end of the
      ADC range, well outside the range it was calibrated over. A pot whose ground
      wire is off reads the top rail (`:stuck_high`); one whose 5 V wire is off reads
      0 (`:stuck_low`).

  Any value past the calibrated end (plus a small tolerance) on a watched side is
  held back while it is checked, because the device's filter ramps towards the rail
  over several values. After `confirm_ms/0`:

    * still at the rail: a fault. The values from just before the episode tell where
      the lever was, so consumers can be put back there (`confirm/3` returns it);
    * past the end but not at the rail: the lever really goes further than it was
      calibrated to. The latest value is released, and values past that end pass
      until the input is back inside its range.

  A faulty input is disabled for the session: its values are dropped. It is
  `recovered` once its signal looks right again (the device reports it works, or a
  value inside the range arrives), and then the user can re-enable it. A rail fault
  can be re-enabled at once (the calibration may be partial): its rails are then no
  longer watched until the next calibration, apply or reconnect.

  Pure data; `Trenino.Hardware.ConfigurationManager` keeps one per port.
  """

  alias Trenino.Hardware.Input
  alias Trenino.Hardware.Input.Calibration

  @confirm_ms 300
  # Counts from the end of the ADC range that count as "at the rail". Wide, because the
  # device's filter can settle a few counts short of the rail (heavy smoothing stops
  # at 1017-1019); a watched calibration ends at least @margin from it anyway.
  # Counts for a 10-bit ADC; scaled to the input's range.
  @rail 50
  # A rail is only watched when the calibrated range stays this far from it, which
  # leaves at least 100 counts past the calibrated end for a lever that goes further.
  @margin @rail + 100
  # Counts past a calibrated end that still count as inside the range.
  @tolerance 20
  # How far back, before an episode starts, the restore value is taken from, and how
  # long passed values are kept for it (ms).
  @anchor_ms 150
  @history_ms 250

  defmodule Fault do
    @moduledoc "One disabled input."

    @type reason :: :open | :no_response | :stuck_high | :stuck_low | :unknown

    @type t :: %__MODULE__{pin: integer(), reason: reason(), recovered: boolean()}

    @enforce_keys [:pin, :reason]
    defstruct [:pin, :reason, recovered: false]

    @doc "True for faults the device reports (as opposed to ones read from the values)."
    @spec device_reported?(t()) :: boolean()
    def device_reported?(%__MODULE__{reason: reason}),
      do: reason in [:open, :no_response, :unknown]

    @doc "True when the user can re-enable the input now."
    @spec reenablable?(t()) :: boolean()
    def reenablable?(%__MODULE__{} = fault), do: fault.recovered or not device_reported?(fault)
  end

  defmodule Suspect do
    @moduledoc false
    # One episode of values past the calibrated end, being checked.
    # skipped: its timer fired during a calibration, so the next value starts over.
    @type t :: %__MODULE__{
            token: reference(),
            since: integer(),
            value: integer(),
            skipped: boolean()
          }
    @enforce_keys [:token, :since, :value]
    defstruct [:token, :since, :value, skipped: false]
  end

  # pin => calibrated range and the rails watched (nil: not watched)
  @type limit :: %{
          lo: integer(),
          hi: integer(),
          low_rail: integer() | nil,
          high_rail: integer() | nil
        }
  @type limits :: %{integer() => limit()}

  @type zone :: :stuck_high | :stuck_low | :beyond_high | :beyond_low | nil

  @type t :: %__MODULE__{
          faults: %{integer() => Fault.t()},
          suspects: %{integer() => Suspect.t()},
          history: %{integer() => [{integer(), integer()}]},
          dropped: %{integer() => integer()},
          released: MapSet.t(integer()),
          unwatched: MapSet.t(integer()),
          limits: limits() | nil
        }

  defstruct faults: %{},
            suspects: %{},
            history: %{},
            dropped: %{},
            released: MapSet.new(),
            unwatched: MapSet.new(),
            limits: nil

  @doc "How long a value must stay at a rail to count as a fault."
  @spec confirm_ms() :: pos_integer()
  def confirm_ms, do: @confirm_ms

  @spec new() :: t()
  def new, do: %__MODULE__{}

  @doc "Rail limits are loaded (they are loaded lazily, per port)."
  @spec limits_loaded?(t()) :: boolean()
  def limits_loaded?(%__MODULE__{limits: limits}), do: limits != nil

  @spec put_limits(t(), limits()) :: t()
  def put_limits(%__MODULE__{} = faults, limits), do: %{faults | limits: limits}

  @doc "Forget the rail limits and the checks in progress, for a new calibration."
  @spec clear_limits(t()) :: t()
  def clear_limits(%__MODULE__{} = faults),
    do: %{
      faults
      | limits: nil,
        suspects: %{},
        history: %{},
        released: MapSet.new(),
        unwatched: MapSet.new()
    }

  @doc """
  The rails watched for each input, from inputs with their calibration preloaded. Only
  calibrated ADC inputs without rollover qualify.
  """
  @spec rail_limits([Input.t()]) :: limits()
  def rail_limits(inputs) do
    for %Input{input_type: :analog, sensor: :adc, calibration: %Calibration{} = cal} = input <-
          inputs,
        not cal.has_rollover and not cal.circular,
        is_integer(cal.min_value) and is_integer(cal.max_value),
        limit = limit_for(cal, Input.max_raw_value(input)),
        limit.low_rail != nil or limit.high_rail != nil,
        into: %{} do
      {input.pin, limit}
    end
  end

  defp limit_for(%Calibration{} = cal, max_hw) do
    max_hw = cal.max_hardware_value || max_hw
    lo = min(cal.min_value, cal.max_value)
    hi = max(cal.min_value, cal.max_value)

    %{
      lo: lo,
      hi: hi,
      low_rail: if(lo >= scaled(@margin, max_hw), do: scaled(@rail, max_hw)),
      high_rail: if(hi <= max_hw - scaled(@margin, max_hw), do: max_hw - scaled(@rail, max_hw))
    }
  end

  defp scaled(counts, max_hw), do: div(counts * max_hw, 1023)

  @doc "Faults by pin."
  @spec faults(t()) :: %{integer() => Fault.t()}
  def faults(%__MODULE__{faults: faults}), do: faults

  @spec faulty?(t(), integer()) :: boolean()
  def faulty?(%__MODULE__{faults: faults}, pin), do: Map.has_key?(faults, pin)

  @doc """
  The device reported `reason` for `pin` (`:ok` when it works again). Returns the new
  state and whether the faults changed.
  """
  @spec device_report(t(), integer(), :ok | Fault.reason()) :: {t(), boolean()}
  def device_report(%__MODULE__{} = state, pin, :ok) do
    case Map.fetch(state.faults, pin) do
      {:ok, %Fault{recovered: false} = fault} ->
        if Fault.device_reported?(fault),
          do: set_recovered(state, fault, true),
          else: {state, false}

      _ ->
        {state, false}
    end
  end

  def device_report(%__MODULE__{} = state, pin, reason) do
    case Map.fetch(state.faults, pin) do
      {:ok, %Fault{reason: ^reason, recovered: false}} ->
        {state, false}

      _ ->
        {put_fault(state, %Fault{pin: pin, reason: reason}), true}
    end
  end

  @doc """
  A value arrived for `pin` at `now` (monotonic ms). Returns:

    * `{:pass, state}` - use it;
    * `{:drop, state, changed?}` - the input is disabled (`changed?` when this value
      changed whether it looks recovered);
    * `{:suspect, state, token}` - past the calibrated end: hold it back. When `token`
      is a reference a new check started: call `confirm/3` with it after
      `confirm_ms/0`.

  `checks?` false skips the rail check (while the input is being calibrated).
  """
  @spec value(t(), integer(), integer(), integer(), boolean()) ::
          {:pass, t()} | {:drop, t(), boolean()} | {:suspect, t(), reference() | nil}
  def value(%__MODULE__{} = state, pin, value, now, checks? \\ true) do
    case Map.fetch(state.faults, pin) do
      {:ok, %Fault{} = fault} -> faulty_value(state, fault, value)
      :error -> healthy_value(state, pin, value, now, checks?)
    end
  end

  # A rail fault looks recovered while the values are inside the range, and not
  # while they are past it.
  defp faulty_value(state, %Fault{} = fault, value) do
    state = %{state | dropped: Map.put(state.dropped, fault.pin, value)}

    if Fault.device_reported?(fault) do
      {:drop, state, false}
    else
      inside? = zone(state.limits, fault.pin, value) == nil

      if inside? != fault.recovered do
        {state, changed} = set_recovered(state, fault, inside?)
        {:drop, state, changed}
      else
        {:drop, state, false}
      end
    end
  end

  defp healthy_value(state, pin, value, now, checks?) do
    zone =
      if checks? and not MapSet.member?(state.unwatched, pin),
        do: zone(state.limits, pin, value)

    cond do
      zone == nil ->
        state = %{
          state
          | suspects: Map.delete(state.suspects, pin),
            released: MapSet.delete(state.released, pin)
        }

        {:pass, remember(state, pin, value, now)}

      zone in [:beyond_high, :beyond_low] and MapSet.member?(state.released, pin) ->
        # Not remembered: a restore value comes from inside the range.
        {:pass, state}

      true ->
        suspect(state, pin, value, now)
    end
  end

  defp suspect(state, pin, value, now) do
    case Map.fetch(state.suspects, pin) do
      # A check is under way (one whose timer was skipped is started over).
      {:ok, %Suspect{skipped: false} = suspect} ->
        suspects = Map.put(state.suspects, pin, %{suspect | value: value})
        {:suspect, %{state | suspects: suspects}, nil}

      _ ->
        token = make_ref()
        suspect = %Suspect{token: token, since: now, value: value}
        {:suspect, %{state | suspects: Map.put(state.suspects, pin, suspect)}, token}
    end
  end

  # Passed values inside the range of watched pins, newest first, for the restore value.
  defp remember(%__MODULE__{limits: limits} = state, pin, value, now)
       when is_map_key(limits, pin) do
    kept =
      state.history
      |> Map.get(pin, [])
      |> Enum.take_while(fn {at, _} -> at >= now - @history_ms end)

    %{state | history: Map.put(state.history, pin, [{now, value} | kept])}
  end

  defp remember(state, _pin, _value, _now), do: state

  @doc """
  `confirm_ms/0` after the check `token` of `pin` started. Returns:

    * `{:fault, state, restore}` - the input stays at the rail: it is now faulty.
      `restore` is the value from just before the episode (nil when unknown), to put
      consumers back where the lever was;
    * `{:release, state, value}` - past the end but not at the rail: pass `value`;
    * `{:none, state}` - the check is over (the value came back, or a newer check runs).
  """
  @spec confirm(t(), integer(), reference()) ::
          {:fault, t(), integer() | nil} | {:release, t(), integer()} | {:none, t()}
  def confirm(%__MODULE__{} = state, pin, token) do
    case Map.fetch(state.suspects, pin) do
      {:ok, %Suspect{token: ^token} = suspect} ->
        state = %{state | suspects: Map.delete(state.suspects, pin)}

        case zone(state.limits, pin, suspect.value) do
          reason when reason in [:stuck_high, :stuck_low] ->
            restore = restore_value(Map.get(state.history, pin, []), suspect.since)
            state = put_fault(state, %Fault{pin: pin, reason: reason})
            {:fault, state, restore}

          _ ->
            state = %{state | released: MapSet.put(state.released, pin)}
            {:release, state, suspect.value}
        end

      _ ->
        {:none, state}
    end
  end

  # The oldest passed value from the last @anchor_ms before the episode, or the last
  # one passed when they are all older. The filter's ramp towards the rail passes a
  # few values inside the range before it gets past the end; this skips them.
  defp restore_value([], _since), do: nil

  defp restore_value([{_, newest} | _] = history, since) do
    case Enum.filter(history, fn {at, _} -> at >= since - @anchor_ms end) do
      [] -> newest
      recent -> recent |> List.last() |> elem(1)
    end
  end

  @doc "The timer of check `token` fired while checks were held: start over on the next value."
  @spec skip_check(t(), integer(), reference()) :: t()
  def skip_check(%__MODULE__{} = state, pin, token) do
    case Map.fetch(state.suspects, pin) do
      {:ok, %Suspect{token: ^token} = suspect} ->
        %{state | suspects: Map.put(state.suspects, pin, %{suspect | skipped: true})}

      _ ->
        state
    end
  end

  @doc """
  Re-enable an input: a recovered one, or one with a rail fault (whose rails are then
  no longer watched until the limits are reloaded). Returns the last value dropped
  while it was disabled, if any.
  """
  @spec reenable(t(), integer()) ::
          {:ok, t(), integer() | nil} | {:error, :not_faulty | :still_faulty}
  def reenable(%__MODULE__{} = state, pin) do
    case Map.fetch(state.faults, pin) do
      {:ok, %Fault{recovered: true}} ->
        reenabled(state, pin)

      {:ok, %Fault{} = fault} ->
        if Fault.device_reported?(fault) do
          {:error, :still_faulty}
        else
          reenabled(%{state | unwatched: MapSet.put(state.unwatched, pin)}, pin)
        end

      :error ->
        {:error, :not_faulty}
    end
  end

  # Also returns the last value dropped, so it can be used at once: the device only
  # repeats an unchanged value every 2 s.
  defp reenabled(state, pin) do
    {last, dropped} = Map.pop(state.dropped, pin)
    {:ok, %{state | faults: Map.delete(state.faults, pin), dropped: dropped}, last}
  end

  defp put_fault(state, %Fault{pin: pin} = fault) do
    %{
      state
      | faults: Map.put(state.faults, pin, fault),
        suspects: Map.delete(state.suspects, pin),
        history: Map.delete(state.history, pin),
        dropped: Map.delete(state.dropped, pin),
        released: MapSet.delete(state.released, pin)
    }
  end

  defp set_recovered(state, %Fault{} = fault, recovered) do
    {%{state | faults: Map.put(state.faults, fault.pin, %{fault | recovered: recovered})}, true}
  end

  @spec zone(limits() | nil, integer(), integer()) :: zone()
  defp zone(limits, pin, value) when is_map(limits) do
    case Map.get(limits, pin) do
      nil -> nil
      limit -> limit_zone(limit, value)
    end
  end

  defp zone(_limits, _pin, _value), do: nil

  defp limit_zone(%{low_rail: low} = _limit, value) when is_integer(low) and value <= low,
    do: :stuck_low

  defp limit_zone(%{high_rail: high} = _limit, value) when is_integer(high) and value >= high,
    do: :stuck_high

  defp limit_zone(%{low_rail: low, lo: lo}, value)
       when is_integer(low) and value < lo - @tolerance,
       do: :beyond_low

  defp limit_zone(%{high_rail: high, hi: hi}, value)
       when is_integer(high) and value > hi + @tolerance,
       do: :beyond_high

  defp limit_zone(_limit, _value), do: nil
end
