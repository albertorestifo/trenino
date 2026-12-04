defmodule Trenino.Hardware.InputFaults do
  @moduledoc """
  The wiring faults of the inputs on one connected controller, for the current session.

  A fault comes from two places:

    * the device (`Trenino.Serial.Protocol.InputFault`): an analog pin with nothing on
      it (`:open`), or an angle sensor that stopped answering (`:no_response`);
    * the values themselves: a calibrated ADC input that reads the very end of the
      ADC range, well outside the range it was calibrated over. A pot whose ground
      wire is off reads the top rail (`:stuck_high`); one whose 5 V wire is off reads
      0 (`:stuck_low`). Only a value that stays there for `confirm_ms/0` counts, and
      values out there are held back meanwhile, so a broken wire never moves a lever
      to its end. A lever cannot reach those values while wired, because they lie
      past the ends of its calibrated travel.

  A faulty input is disabled for the session: its values are dropped. It is
  `recovered` once its signal looks right again (the device reports it works, or a
  value inside the range arrives), and then the user can re-enable it. Reconnecting
  the controller or applying its configuration starts over.

  Pure data; `Trenino.Hardware.ConfigurationManager` keeps one per port.
  """

  alias Trenino.Hardware.Input
  alias Trenino.Hardware.Input.Calibration

  @confirm_ms 300
  # Counts from the end of the ADC range that count as "at the rail".
  @rail 3
  # A rail is only watched when the calibrated range stays this far from it.
  @margin 30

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
  end

  # limits: pin => %{low: rail value or nil, high: rail value or nil}
  @type limits :: %{integer() => %{low: integer() | nil, high: integer() | nil}}

  @type t :: %__MODULE__{
          faults: %{integer() => Fault.t()},
          suspects: %{integer() => :stuck_high | :stuck_low},
          limits: limits() | nil
        }

  defstruct faults: %{}, suspects: %{}, limits: nil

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

  @doc "Forget the rail limits, for a new calibration or configuration."
  @spec clear_limits(t()) :: t()
  def clear_limits(%__MODULE__{} = faults), do: %{faults | limits: nil, suspects: %{}}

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
        limits = limits_for(cal, Input.max_raw_value(input)),
        limits != %{low: nil, high: nil},
        into: %{} do
      {input.pin, limits}
    end
  end

  defp limits_for(%Calibration{} = cal, max_hw) do
    max_hw = cal.max_hardware_value || max_hw
    lo = min(cal.min_value, cal.max_value)
    hi = max(cal.min_value, cal.max_value)

    %{
      low: if(lo >= @margin, do: @rail),
      high: if(hi <= max_hw - @margin, do: max_hw - @rail)
    }
  end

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
        if Fault.device_reported?(fault), do: recover(state, fault), else: {state, false}

      _ ->
        {state, false}
    end
  end

  def device_report(%__MODULE__{} = state, pin, reason) do
    case Map.fetch(state.faults, pin) do
      {:ok, %Fault{reason: ^reason, recovered: false}} ->
        {state, false}

      _ ->
        fault = %Fault{pin: pin, reason: reason}

        {%{
           state
           | faults: Map.put(state.faults, pin, fault),
             suspects: Map.delete(state.suspects, pin)
         }, true}
    end
  end

  @doc """
  A value arrived for `pin`. Returns:

    * `{:pass, state}` - use it;
    * `{:drop, state, changed?}` - the input is disabled (`changed?` when this value
      showed it recovered);
    * `{:suspect, state, reason, new?}` - at a rail: hold it back, and when `new?`
      check again after `confirm_ms/0` with `confirm/3`.

  `checks?` false skips the rail check (while the input is being calibrated).
  """
  @spec value(t(), integer(), integer(), boolean()) ::
          {:pass, t()}
          | {:drop, t(), boolean()}
          | {:suspect, t(), :stuck_high | :stuck_low, boolean()}
  def value(%__MODULE__{} = state, pin, value, checks? \\ true) do
    case Map.fetch(state.faults, pin) do
      {:ok, %Fault{} = fault} ->
        if not fault.recovered and not Fault.device_reported?(fault) and
             rail(state, pin, value) == nil do
          {state, changed} = recover(state, fault)
          {:drop, state, changed}
        else
          {:drop, state, false}
        end

      :error ->
        rail = if checks?, do: rail(state, pin, value)
        check_rail(state, pin, rail)
    end
  end

  defp check_rail(state, pin, nil),
    do: {:pass, %{state | suspects: Map.delete(state.suspects, pin)}}

  defp check_rail(state, pin, reason) do
    new? = Map.get(state.suspects, pin) != reason
    {:suspect, %{state | suspects: Map.put(state.suspects, pin, reason)}, reason, new?}
  end

  @doc """
  `confirm_ms/0` after a value at a rail: a fault if the input is still there.
  Returns the new state and whether the faults changed.
  """
  @spec confirm(t(), integer(), :stuck_high | :stuck_low) :: {t(), boolean()}
  def confirm(%__MODULE__{} = state, pin, reason) do
    if Map.get(state.suspects, pin) == reason and not faulty?(state, pin) do
      fault = %Fault{pin: pin, reason: reason}

      {%{
         state
         | faults: Map.put(state.faults, pin, fault),
           suspects: Map.delete(state.suspects, pin)
       }, true}
    else
      {state, false}
    end
  end

  @doc "Re-enable a recovered input."
  @spec reenable(t(), integer()) :: {:ok, t()} | {:error, :not_faulty | :still_faulty}
  def reenable(%__MODULE__{} = state, pin) do
    case Map.fetch(state.faults, pin) do
      {:ok, %Fault{recovered: true}} -> {:ok, %{state | faults: Map.delete(state.faults, pin)}}
      {:ok, %Fault{}} -> {:error, :still_faulty}
      :error -> {:error, :not_faulty}
    end
  end

  defp recover(state, %Fault{} = fault) do
    {%{state | faults: Map.put(state.faults, fault.pin, %{fault | recovered: true})}, true}
  end

  defp rail(%__MODULE__{limits: limits}, pin, value) when is_map(limits) do
    case Map.get(limits, pin) do
      %{low: low} when is_integer(low) and value <= low -> :stuck_low
      %{high: high} when is_integer(high) and value >= high -> :stuck_high
      _ -> nil
    end
  end

  defp rail(_state, _pin, _value), do: nil
end
