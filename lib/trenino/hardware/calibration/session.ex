defmodule Trenino.Hardware.Calibration.Session do
  @moduledoc """
  Manages a single calibration session for an input.

  Collects samples during each calibration step, analyzes the data,
  and saves the calibration when complete. The session is a temporary
  process that lives for the duration of the calibration workflow.

  ## Workflow

  1. Start session with `start_link/1`
  2. Subscribe to events with `subscribe/1`
  3. Samples are collected automatically via PubSub
  4. Advance through steps with `advance_step/1`
  5. Session broadcasts result and terminates

  ## Raw stream mode (firmware 3.5.0)

  With `raw_stream: true` the session turns the input's raw stream on (`SetRawStream`,
  renewed every 2 s and turned off when the session ends) and takes all its samples
  from `RawSample` (one per 4 ms tick) instead of the filtered `InputValue` reports:

  1. `:ready` waits for a first sample.
  2. `:measuring_noise` captures 500 ticks (2 s) with the lever at rest. A capture in
     which the lever moved (see `AnalogFilter.moved?/2`) is discarded and taken again
     (`noise_attempt` counts the tries); otherwise `AnalogFilter.measure/1` chooses the
     filter level and the session moves on to `:collecting_min` by itself.
  3. `:collecting_min`, `:sweeping` and `:collecting_max` as below, but a hold needs 50
     samples, and each end is the median of the last 125 samples (500 ms) before Next.
  4. The ends are pulled inward by the filter's `fine` resolution, so the filtered value
     can still reach both. The noise fields are saved with the calibration, and the
     input's filter values are updated in the same transaction.

  Broadcasts are throttled to one per 50 ms while raw samples arrive.

  Without `raw_stream` (older firmware) the session reads `InputValue` reports, has no
  noise step and saves no filter values.

  ## Circular sensors

  With `circular: true` (magnetic angle sensors) the session follows the lever as one
  unwrapped position from the first reading of the min step to the last of the max
  step, so the sensor's 0/max point can lie anywhere in the travel. Without the raw
  stream these sensors only send when the angle moves or every ~2 s, so a hold step
  needs one fresh reading rather than 10 readings with 3 distinct values; each end is
  the median of the readings held there. The `:ready` step waits for a first reading,
  which shows the sensor answers.

  ## Events

  The session broadcasts events to `hardware:calibration:{input_id}`:

  - `{:session_started, public_state}` - Session began
  - `{:step_changed, public_state}` - Advanced to next step
  - `{:sample_collected, public_state}` - Sample was collected
  - `{:calibration_result, session_pid, {:ok, calibration}}` - Success
  - `{:calibration_result, session_pid, {:error, reason}}` - Failure (`:superseded` when a
    new session for the same input replaced this one)

  Every public state carries `session: pid`, so a listener can ignore events of a
  session it did not start.
  """

  # Temporary: a session that ended (saved, failed or cancelled) must not be restarted.
  use GenServer, restart: :temporary

  alias Trenino.Hardware
  alias Trenino.Hardware.AnalogFilter
  alias Trenino.Hardware.AnalogFilter.Measurement
  alias Trenino.Hardware.AngleSensor
  alias Trenino.Hardware.Calibration.Analyzer
  alias Trenino.Hardware.Calibration.Analyzer.Analysis
  alias Trenino.Hardware.ConfigurationManager
  alias Trenino.Hardware.Input.Calibration
  alias Trenino.Serial.Connection
  alias Trenino.Serial.Protocol.SetRawStream

  require Logger

  @calibration_topic "hardware:calibration"
  @min_sample_count 10
  @min_unique_samples 3
  @settle_ms 500

  # Raw stream mode
  @raw_renew_ms 2_000
  # The first renew comes soon after the start, in case the "stream off" of a session that
  # stopped just before landed after this session's "stream on".
  @raw_first_renew_ms 250
  @noise_ticks 500
  # A hold needs the whole median window: 125 ticks, 500 ms at rest.
  @raw_hold_samples 125
  @raw_end_samples 125
  @broadcast_interval_ms 50
  # Captures rejected as moved or disturbed before the next one is accepted as it is (a
  # truly spiky input should end up heavily filtered, not loop forever).
  @max_noise_rejections 3
  # No raw sample for this long while one is expected: the wizard says so.
  @stall_ms 3_000
  @stall_check_ms 500
  @stall_steps [:ready, :measuring_noise, :collecting_min, :collecting_max]
  @registry Trenino.Registry
  # Sweep samples are kept only when the value moved more than this many counts, as the
  # filtered reports of older firmware did, so direction and rollover detection see
  # movement rather than tick-to-tick noise.
  @raw_sweep_dead_zone 2
  # Deciding which arc between the two ends a sweep travelled: sweep samples within this
  # many counts of an end count for neither arc, and coverage is counted in buckets of
  # this many counts.
  @arc_end_margin 8
  @arc_bucket 8

  defmodule State do
    @moduledoc false

    alias Trenino.Hardware.AnalogFilter.Measurement
    alias Trenino.Hardware.Input.Calibration

    @type step ::
            :ready
            | :measuring_noise
            | :collecting_min
            | :sweeping
            | :collecting_max
            | :analyzing
            | :complete

    @type held :: integer() | {integer(), integer()}

    @type t :: %__MODULE__{
            input_id: integer(),
            owner_ref: reference() | nil,
            port: String.t(),
            pin: integer(),
            max_hardware_value: integer(),
            circular: boolean(),
            raw_stream: boolean(),
            current_step: step(),
            current_value: integer() | nil,
            last_raw: integer() | nil,
            position: integer() | nil,
            noise_samples: [integer()],
            noise_count: non_neg_integer(),
            noise_attempt: pos_integer(),
            noise: Measurement.t() | nil,
            min_samples: [held()],
            min_count: non_neg_integer(),
            sweep_samples: [integer()],
            max_samples: [held()],
            max_count: non_neg_integer(),
            last_broadcast_at: integer() | nil,
            last_broadcast_value: integer() | nil,
            broadcast_timer: reference() | nil,
            stall_ms: non_neg_integer(),
            last_sample_at: integer() | nil,
            started_at: integer() | nil,
            stalled: boolean(),
            result: {:ok, Calibration.t()} | {:error, term()} | nil
          }

    defstruct [
      :input_id,
      :owner_ref,
      :port,
      :pin,
      :max_hardware_value,
      circular: false,
      raw_stream: false,
      current_step: :ready,
      current_value: nil,
      last_raw: nil,
      position: nil,
      noise_samples: [],
      noise_count: 0,
      noise_attempt: 1,
      noise: nil,
      min_samples: [],
      min_count: 0,
      sweep_samples: [],
      max_samples: [],
      max_count: 0,
      last_broadcast_at: nil,
      last_broadcast_value: nil,
      broadcast_timer: nil,
      stall_ms: 3_000,
      last_sample_at: nil,
      started_at: nil,
      stalled: false,
      result: nil
    ]
  end

  @typedoc "What the wizard shows; see `build_public_state/1`."
  @type public_state :: %{
          session: pid(),
          input_id: integer(),
          pin: integer(),
          circular: boolean(),
          raw_stream: boolean(),
          current_step: State.step(),
          current_value: integer() | nil,
          noise_sample_count: non_neg_integer(),
          noise_required: pos_integer(),
          noise_attempt: pos_integer(),
          noise: Measurement.t() | nil,
          hold_required: pos_integer(),
          min_sample_count: non_neg_integer(),
          min_unique_count: non_neg_integer(),
          sweep_sample_count: non_neg_integer(),
          max_sample_count: non_neg_integer(),
          max_unique_count: non_neg_integer(),
          can_advance: boolean(),
          stalled: boolean(),
          result: {:ok, Calibration.t()} | {:error, term()} | nil
        }

  # Client API

  @doc """
  Start a calibration session for an input.

  ## Options

    * `:input_id` - Required. The input ID being calibrated.
    * `:port` - Required. The serial port of the device.
    * `:pin` - Required. The pin number of the input.
    * `:max_hardware_value` - Optional. Hardware max value (default: 1023).
    * `:circular` - Optional. Calibrate as a circular angle sensor (default: false).
    * `:raw_stream` - Optional. Use the raw stream and measure the noise (firmware 3.5.0,
      default: false).
    * `:owner` - Optional. The process the session belongs to (the LiveView showing the
      wizard): the session stops when it exits.
    * `:stall_ms` - Optional. Raw stream mode: how long without a sample before the
      public state says `stalled` (default: #{@stall_ms}).

  One session runs per input: it registers under the input, and a second one for the
  same input refuses to start (`Hardware.start_calibration_session/3` stops the old one
  first).
  """
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts) do
    GenServer.start_link(__MODULE__, opts)
  end

  @doc """
  Get the current state of the calibration session.
  """
  @spec get_state(pid()) :: State.t()
  def get_state(pid) do
    GenServer.call(pid, :get_state)
  end

  @doc """
  Get the public state suitable for UI display.
  """
  @spec get_public_state(pid()) :: public_state()
  def get_public_state(pid) do
    GenServer.call(pid, :get_public_state)
  end

  @doc """
  Advance to the next step in calibration.

  Called when user confirms they're ready for the next step.
  Returns `:ok` on success, `{:error, reason}` if validation fails.
  """
  @spec advance_step(pid()) :: :ok | {:error, term()}
  def advance_step(pid) do
    GenServer.call(pid, :advance_step)
  end

  @doc """
  Cancel the calibration session.
  """
  @spec cancel(pid()) :: :ok
  def cancel(pid) do
    GenServer.cast(pid, :cancel)
  end

  @doc """
  Subscribe to calibration events for a specific input.
  """
  @spec subscribe(integer()) :: :ok | {:error, term()}
  def subscribe(input_id) do
    Phoenix.PubSub.subscribe(Trenino.PubSub, "#{@calibration_topic}:#{input_id}")
  end

  @doc "Stop receiving calibration events for an input."
  @spec unsubscribe(integer()) :: :ok
  def unsubscribe(input_id) do
    Phoenix.PubSub.unsubscribe(Trenino.PubSub, "#{@calibration_topic}:#{input_id}")
  end

  @doc "The running session of an input, if any."
  @spec whereis(integer()) :: pid() | nil
  def whereis(input_id) do
    # The Registry drops a dead session's entry asynchronously, so a lookup can still
    # see it for a moment.
    case Registry.lookup(@registry, {__MODULE__, input_id}) do
      [{pid, _}] -> if Process.alive?(pid), do: pid
      [] -> nil
    end
  end

  # Server callbacks

  @impl true
  def init(opts) do
    input_id = Keyword.fetch!(opts, :input_id)
    port = Keyword.fetch!(opts, :port)
    pin = Keyword.fetch!(opts, :pin)
    max_hardware_value = Keyword.get(opts, :max_hardware_value, 1023)
    circular = Keyword.get(opts, :circular, false)
    raw_stream = Keyword.get(opts, :raw_stream, false)

    case Registry.register(@registry, {__MODULE__, input_id}, nil) do
      {:ok, _} -> start(opts, input_id, port, pin, max_hardware_value, circular, raw_stream)
      {:error, {:already_registered, pid}} -> {:stop, {:already_started, pid}}
    end
  end

  defp start(opts, input_id, port, pin, max_hardware_value, circular, raw_stream) do
    # terminate/2 turns the raw stream off and reports a replaced session, also when the
    # supervisor stops it.
    Process.flag(:trap_exit, true)

    owner_ref =
      case Keyword.get(opts, :owner) do
        pid when is_pid(pid) -> Process.monitor(pid)
        nil -> nil
      end

    Logger.debug(
      "Calibration session starting for input #{input_id}, port #{port}, pin #{pin}" <>
        if(raw_stream, do: " (raw stream)", else: "")
    )

    state = %State{
      input_id: input_id,
      owner_ref: owner_ref,
      port: port,
      pin: pin,
      max_hardware_value: max_hardware_value,
      circular: circular,
      raw_stream: raw_stream,
      stall_ms: Keyword.get(opts, :stall_ms, @stall_ms),
      started_at: now_ms()
    }

    # Calibrating may take the input past the ends of its old calibration.
    ConfigurationManager.hold_fault_checks(port, pin)

    if raw_stream do
      Hardware.subscribe_raw_samples(port)
      set_raw_stream(state, true)
      Process.send_after(self(), :renew_raw_stream, @raw_first_renew_ms)
      Process.send_after(self(), :check_stall, @stall_check_ms)
    else
      Hardware.subscribe_input_values(port)
    end

    broadcast_event(state, :session_started)

    {:ok, state}
  end

  @impl true
  def handle_call(:get_state, _from, %State{} = state) do
    {:reply, state, state}
  end

  @impl true
  def handle_call(:get_public_state, _from, %State{} = state) do
    {:reply, build_public_state(state), state}
  end

  @impl true
  def handle_call(:advance_step, _from, %State{} = state) do
    case validate_and_advance(state) do
      {:ok, %State{} = new_state} ->
        new_state = broadcast_now(new_state, :step_changed)

        # If we just moved to analyzing, start the analysis
        if new_state.current_step == :analyzing do
          send(self(), :analyze_and_save)
        end

        {:reply, :ok, new_state}

      {:error, _reason} = error ->
        {:reply, error, state}
    end
  end

  @impl true
  def handle_cast(:cancel, %State{} = state) do
    Logger.info("Calibration session cancelled for input #{state.input_id}")
    {:stop, :normal, state}
  end

  @impl true
  def handle_info(
        {:input_value_updated, _port, pin, value},
        %State{pin: pin, raw_stream: false} = state
      ) do
    new_state = collect_sample(state, value)

    # Only broadcast if we actually collected a sample (not in :ready step)
    if new_state != state do
      Logger.debug("Calibration sample collected: #{value} (step: #{state.current_step})")
      broadcast_event(new_state, :sample_collected)
    end

    {:noreply, new_state}
  end

  @impl true
  def handle_info({:input_value_updated, _port, _pin, _value}, %State{} = state) do
    # Values from other pins, or filtered reports while the raw stream is used.
    {:noreply, state}
  end

  @impl true
  def handle_info({:raw_sample, _port, pin, value}, %State{pin: pin, raw_stream: true} = state) do
    was_stalled = state.stalled
    state = %{state | last_sample_at: now_ms(), stalled: false}
    step = state.current_step
    state = collect_raw_sample(state, value)

    state =
      cond do
        was_stalled -> broadcast_now(state, :sample_collected)
        # At rest in :ready only a changed reading is worth a broadcast.
        step == :ready and not ready_value_changed?(state) -> state
        true -> throttled_broadcast(state)
      end

    {:noreply, state}
  end

  @impl true
  def handle_info({:raw_sample, _port, _pin, _value}, %State{} = state) do
    {:noreply, state}
  end

  @impl true
  def handle_info(:check_stall, %State{} = state) do
    Process.send_after(self(), :check_stall, @stall_check_ms)
    stalled = stalled?(state)

    if stalled != state.stalled,
      do: {:noreply, broadcast_now(%{state | stalled: stalled}, :sample_collected)},
      else: {:noreply, state}
  end

  # The process that showed the wizard is gone (page closed, reloaded or crashed).
  @impl true
  def handle_info({:DOWN, ref, :process, _pid, _reason}, %State{owner_ref: ref} = state) do
    Logger.debug("Calibration session for input #{state.input_id} stopped: its owner exited")
    {:stop, :normal, state}
  end

  @impl true
  def handle_info(:renew_raw_stream, %State{} = state) do
    set_raw_stream(state, true)
    Process.send_after(self(), :renew_raw_stream, @raw_renew_ms)
    {:noreply, state}
  end

  @impl true
  def handle_info(:flush_broadcast, %State{} = state) do
    {:noreply, broadcast_now(%{state | broadcast_timer: nil}, :sample_collected)}
  end

  @impl true
  def handle_info(:analyze_and_save, %State{} = state) do
    case analyze_and_save_calibration(state) do
      {:ok, %Calibration{} = calibration} ->
        new_state = %{state | current_step: :complete, result: {:ok, calibration}}
        broadcast_result(new_state, {:ok, calibration})
        {:stop, :normal, new_state}

      {:error, _reason} = error ->
        new_state = %{state | current_step: :complete, result: error}
        broadcast_result(new_state, error)
        {:stop, :normal, new_state}
    end
  end

  # The supervisor stopping the session (trapped in raw stream mode).
  @impl true
  def handle_info({:EXIT, _from, reason}, %State{} = state) do
    {:stop, reason, state}
  end

  @impl true
  def terminate(reason, %State{} = state) do
    if state.raw_stream, do: set_raw_stream(state, false)

    # Stopped by the supervisor before a result, usually because a new session for the
    # same input replaced it: tell the wizard that showed this one.
    if reason == :shutdown and state.result == nil do
      broadcast_result(state, {:error, :superseded})
    end

    :ok
  end

  # Private helpers

  defp set_raw_stream(%State{port: port, pin: pin}, enable) do
    case Connection.send_message(port, %SetRawStream{pin: pin, enable: enable}) do
      :ok ->
        :ok

      # The device turns the stream off by itself 5 s after the last enable.
      {:error, reason} ->
        Logger.debug("Could not set the raw stream on #{port}: #{inspect(reason)}")
        :ok
    end
  end

  # Raw stream samples

  defp collect_raw_sample(%State{current_step: :measuring_noise} = state, value) do
    state = %{
      state
      | current_value: value,
        noise_samples: [value | state.noise_samples],
        noise_count: state.noise_count + 1
    }

    if state.noise_count >= @noise_ticks, do: finish_noise_check(state), else: state
  end

  defp collect_raw_sample(%State{current_step: step} = state, value)
       when step in [:collecting_min, :sweeping, :collecting_max] do
    %{state | current_value: value}
    |> track_position(value)
    |> store_raw_sample(value)
  end

  defp collect_raw_sample(%State{} = state, value), do: %{state | current_value: value}

  defp finish_noise_check(%State{} = state) do
    capture =
      state.noise_samples
      |> Enum.reverse()
      |> AnalogFilter.unwrap(if(state.circular, do: state.max_hardware_value + 1, else: 0))

    if rejected_capture?(capture) and state.noise_attempt <= @max_noise_rejections do
      Logger.debug(
        "Noise check for input #{state.input_id}: the lever moved or was touched, measuring again"
      )

      broadcast_now(
        %{state | noise_samples: [], noise_count: 0, noise_attempt: state.noise_attempt + 1},
        :step_changed
      )
    else
      noise = AnalogFilter.measure(capture)

      Logger.info(
        "Noise check for input #{state.input_id}: sigma #{noise.sigma}, " <>
          "peak-to-peak #{noise.peak_to_peak}, level #{noise.level}" <>
          if(noise.saturated, do: " (saturated)", else: "")
      )

      broadcast_now(
        %{state | noise: noise, noise_samples: [], current_step: :collecting_min},
        :step_changed
      )
    end
  end

  # A lever that moved, or that was bumped (or a single spike), measures the disturbance
  # rather than the noise.
  defp rejected_capture?(capture),
    do: AnalogFilter.moved?(capture) or AnalogFilter.disturbed?(capture)

  defp ready_value_changed?(%State{last_broadcast_value: nil}), do: true

  defp ready_value_changed?(%State{current_value: value, last_broadcast_value: last}),
    do: abs(value - last) > @raw_sweep_dead_zone

  defp stalled?(%State{current_step: step} = state) when step in @stall_steps,
    do: now_ms() - (state.last_sample_at || state.started_at) >= state.stall_ms

  defp stalled?(%State{}), do: false

  defp store_raw_sample(%State{current_step: :collecting_min} = state, value) do
    %{
      state
      | min_samples: Enum.take([held_raw(state, value) | state.min_samples], @raw_end_samples),
        min_count: state.min_count + 1
    }
  end

  defp store_raw_sample(%State{current_step: :collecting_max} = state, value) do
    %{
      state
      | max_samples: Enum.take([held_raw(state, value) | state.max_samples], @raw_end_samples),
        max_count: state.max_count + 1
    }
  end

  defp store_raw_sample(%State{current_step: :sweeping, sweep_samples: [last | _]} = state, value)
       when abs(value - last) <= @raw_sweep_dead_zone,
       do: state

  defp store_raw_sample(%State{current_step: :sweeping} = state, value),
    do: %{state | sweep_samples: [value | state.sweep_samples]}

  defp held_raw(%State{circular: true, position: position}, _value), do: position
  defp held_raw(%State{}, value), do: value

  # Broadcasts

  defp throttled_broadcast(%State{broadcast_timer: timer} = state) when timer != nil, do: state

  defp throttled_broadcast(%State{last_broadcast_at: nil} = state),
    do: broadcast_now(state, :sample_collected)

  defp throttled_broadcast(%State{last_broadcast_at: at} = state) do
    wait = at + @broadcast_interval_ms - now_ms()

    if wait <= 0,
      do: broadcast_now(state, :sample_collected),
      else: %{state | broadcast_timer: Process.send_after(self(), :flush_broadcast, wait)}
  end

  defp broadcast_now(%State{} = state, event) do
    if state.broadcast_timer, do: Process.cancel_timer(state.broadcast_timer)
    broadcast_event(state, event)

    %{
      state
      | last_broadcast_at: now_ms(),
        last_broadcast_value: state.current_value,
        broadcast_timer: nil
    }
  end

  defp now_ms, do: System.monotonic_time(:millisecond)

  # InputValue samples (older firmware)

  # Circular sensors keep unwrapped positions in the min and max samples; ADC inputs keep
  # raw values. Sweep samples are raw in both (circular only counts them).
  defp collect_sample(%State{} = state, value) do
    state = %{state | current_value: value}

    if state.current_step in [:collecting_min, :sweeping, :collecting_max] do
      state |> track_position(value) |> store_sample(value)
    else
      state
    end
  end

  defp track_position(%State{circular: true, last_raw: nil} = state, value),
    do: %{state | last_raw: value, position: value}

  defp track_position(%State{circular: true} = state, value) do
    n = state.max_hardware_value + 1
    delta = AngleSensor.shortest_delta(state.last_raw, value, n)
    %{state | last_raw: value, position: state.position + delta}
  end

  defp track_position(%State{} = state, _value), do: state

  defp store_sample(%State{current_step: :collecting_min} = state, value) do
    %{
      state
      | min_samples: [held_value(state, value) | state.min_samples],
        min_count: state.min_count + 1
    }
  end

  defp store_sample(%State{current_step: :sweeping} = state, value) do
    %{state | sweep_samples: [value | state.sweep_samples]}
  end

  defp store_sample(%State{current_step: :collecting_max} = state, value) do
    %{
      state
      | max_samples: [held_value(state, value) | state.max_samples],
        max_count: state.max_count + 1
    }
  end

  # A circular hold keeps `{monotonic ms, position}`: only the readings that settled before
  # Next count for the end (see `settled_positions/1`).
  defp held_value(%State{circular: true, position: position}, _value),
    do: {System.monotonic_time(:millisecond), position}

  defp held_value(%State{}, value), do: value

  # Steps

  defp validate_and_advance(%State{current_step: :ready} = state) do
    cond do
      not can_advance?(state) ->
        {:error, :no_reading}

      state.raw_stream ->
        {:ok, %{state | current_step: :measuring_noise, noise_samples: [], noise_count: 0}}

      true ->
        Logger.debug("Advancing from :ready to :collecting_min")
        {:ok, %{state | current_step: :collecting_min}}
    end
  end

  defp validate_and_advance(%State{current_step: :collecting_min} = state) do
    if valid_samples?(state, state.min_samples, state.min_count) do
      {:ok, %{state | current_step: :sweeping}}
    else
      {:error, :insufficient_samples}
    end
  end

  defp validate_and_advance(%State{current_step: :sweeping} = state) do
    if length(state.sweep_samples) >= @min_sample_count do
      {:ok, %{state | current_step: :collecting_max}}
    else
      {:error, :insufficient_sweep_samples}
    end
  end

  defp validate_and_advance(%State{current_step: :collecting_max} = state) do
    if valid_samples?(state, state.max_samples, state.max_count) do
      {:ok, %{state | current_step: :analyzing}}
    else
      {:error, :insufficient_samples}
    end
  end

  defp validate_and_advance(%State{}) do
    {:error, :invalid_step}
  end

  # With the raw stream a hold is the whole median window: 125 ticks (500 ms).
  defp valid_samples?(%State{raw_stream: true}, _samples, count), do: count >= @raw_hold_samples

  # A held angle sensor may send one reading in 2 s; one fresh reading shows it is there.
  defp valid_samples?(%State{circular: true}, samples, _count), do: samples != []

  defp valid_samples?(%State{}, samples, _count) do
    length(samples) >= @min_sample_count and
      length(Enum.uniq(samples)) >= @min_unique_samples
  end

  # The end is where the lever was when the user pressed Next: the readings in the last
  # 500 ms before the newest one. A user who presses Next while still moving
  # into place would otherwise pull the median toward the middle of the travel. A
  # sensor at rest sends once in 2 s, so that is often a single reading.
  defp settled_positions([{newest, _} | _] = samples) do
    for {at, position} <- samples, newest - at <= @settle_ms, do: position
  end

  # Analysis

  defp analyze_and_save_calibration(%State{raw_stream: true, noise: %Measurement{}} = state) do
    %Measurement{} = noise = state.noise
    fine = AnalogFilter.fine(noise.hysteresis)
    n = state.max_hardware_value + 1

    noise_attrs = %{
      noise_sigma: noise.sigma,
      noise_peak_to_peak: noise.peak_to_peak,
      filter_level: noise.level,
      filter_saturated: noise.saturated,
      max_hardware_value: state.max_hardware_value
    }

    result =
      if state.circular do
        # Both lists hold the last 125 unwrapped positions, newest first.
        min_end = AnalogFilter.median(state.min_samples)
        max_end = AnalogFilter.median(state.max_samples)
        {min_pos, max_pos} = pull_inward(min_end, max_end, fine)

        with {:ok, attrs} <- Analyzer.circular_calibration([min_pos], [max_pos], n) do
          {:ok, Map.merge(attrs, %{circular: true})}
        end
      else
        {:ok, sweep} =
          Analyzer.analyze_sweep(Enum.reverse(state.sweep_samples), state.max_hardware_value)

        {min_end, max_end, analysis} =
          linear_analysis(
            hold_end(state.min_samples, n),
            hold_end(state.max_samples, n),
            sweep,
            state.sweep_samples,
            n
          )

        {:ok, linear_ends(min_end, max_end, analysis, fine, n)}
      end

    with {:ok, attrs} <- result do
      Hardware.save_calibration(state.input_id, Map.merge(attrs, noise_attrs),
        filter: {noise.hysteresis, noise.smoothing}
      )
    end
  end

  defp analyze_and_save_calibration(%State{circular: true} = state) do
    with {:ok, attrs} <-
           Analyzer.circular_calibration(
             settled_positions(state.min_samples),
             settled_positions(state.max_samples),
             state.max_hardware_value + 1
           ) do
      attrs = Map.merge(attrs, %{max_hardware_value: state.max_hardware_value, circular: true})

      Hardware.save_calibration(state.input_id, attrs)
    end
  end

  defp analyze_and_save_calibration(%State{} = state) do
    # Reverse samples to get chronological order
    min_samples = Enum.reverse(state.min_samples)
    sweep_samples = Enum.reverse(state.sweep_samples)
    max_samples = Enum.reverse(state.max_samples)

    {:ok, analysis} = Analyzer.analyze_sweep(sweep_samples, state.max_hardware_value)

    min_value = Analyzer.calculate_min(min_samples, analysis)
    max_value = Analyzer.calculate_max(max_samples, analysis)

    attrs = %{
      min_value: min_value,
      max_value: max_value,
      max_hardware_value: state.max_hardware_value,
      is_inverted: analysis.inverted,
      has_rollover: analysis.rollover
    }

    Hardware.save_calibration(state.input_id, attrs)
  end

  # The end of an ADC hold: the median of its last 125 samples. A hold that flickers across
  # the 1023/0 wrap (a spread over half the range) is unwrapped around its first sample
  # first, and is marked as sitting on the wrap.
  defp hold_end(samples_newest_first, n) do
    samples = Enum.reverse(samples_newest_first)
    {lo, hi} = Enum.min_max(samples)

    if hi - lo > div(n, 2) do
      [first | _] = samples
      unwrapped = Enum.map(samples, &(first + AngleSensor.shortest_delta(first, &1, n)))
      {:on_wrap, Integer.mod(AnalogFilter.median(unwrapped), n)}
    else
      {:inside, AnalogFilter.median(samples)}
    end
  end

  # Direction and rollover of an ADC calibration in raw stream mode.
  #
  # - An end on the wrap means the travel only touches the wrap there: no rollover, and
  #   that end is the edge of the range on the side of the other end.
  # - Otherwise the travel is whichever of the two arcs between the ends the sweep
  #   covered: the direct one, or the one through the wrap. A sensor sampled while its
  #   output falls from 1023 to 0 reads values in between, so the wrap need not show as
  #   one big jump. The direction follows from the ends and the arc, which a sweep that
  #   went there and back cannot confuse.
  # - With no evidence either way, a rollover the sweep saw is kept, with its direction.
  defp linear_analysis({:on_wrap, _min_end}, {:inside, max_end}, _sweep, _samples, n),
    do: no_rollover(edge_towards(max_end, n), max_end)

  defp linear_analysis({:inside, min_end}, {:on_wrap, _max_end}, _sweep, _samples, n),
    do: no_rollover(min_end, edge_towards(min_end, n))

  defp linear_analysis({_, min_end}, {_, max_end}, %Analysis{} = sweep, samples, n) do
    case travelled_arc(samples, min_end, max_end, n) do
      :direct -> no_rollover(min_end, max_end)
      :wrapped -> {min_end, max_end, %Analysis{inverted: min_end < max_end, rollover: true}}
      :unknown when sweep.rollover -> {min_end, max_end, sweep}
      :unknown -> no_rollover(min_end, max_end)
    end
  end

  defp no_rollover(min_end, max_end),
    do: {min_end, max_end, %Analysis{inverted: max_end < min_end, rollover: false}}

  # Which arc between the two ends the sweep travelled: the share of each arc's buckets
  # the sweep visited. Buckets, not sample counts: the sweep keeps every moving sample, so
  # a noisy or floating stretch would outvote real travel. Samples near either end
  # (overshoot, the holds) count for neither arc.
  defp travelled_arc(samples, min_end, max_end, n) do
    {lo, hi} = Enum.min_max([min_end, max_end])
    m = @arc_end_margin

    {direct, wrapped} =
      samples
      |> Enum.reject(&(abs(&1 - lo) <= m or abs(&1 - hi) <= m))
      |> Enum.split_with(&(&1 > lo and &1 < hi))

    direct = arc_coverage(direct, hi - lo - 2 * m)
    wrapped = arc_coverage(wrapped, n - (hi - lo) - 2 * m)

    cond do
      direct > wrapped -> :direct
      wrapped > direct -> :wrapped
      true -> :unknown
    end
  end

  defp arc_coverage(_samples, length) when length <= 0, do: 0.0

  defp arc_coverage(samples, length) do
    visited = samples |> Enum.map(&div(&1, @arc_bucket)) |> Enum.uniq() |> length()
    visited / max(1, div(length, @arc_bucket))
  end

  # Where an end on the wrap lies for a travel that does not cross it: 0 when the other
  # end is in the lower half of the range, the top of the range otherwise. Both ends on
  # the wrap keep their medians.
  defp edge_towards(other, n) when other < div(n, 2), do: 0
  defp edge_towards(_other, n), do: n - 1

  # A linear (ADC) calibration from the two ends and their analysis, with both ends
  # pulled inward on one unwrapped scale.
  defp linear_ends(min_end, max_end, analysis, fine, n) do
    max_unwrapped =
      case analysis do
        %{rollover: false} -> max_end
        %{rollover: true, inverted: false} -> max_end + n
        %{rollover: true, inverted: true} -> max_end - n
      end

    {min_pos, max_pos} = pull_inward(min_end, max_unwrapped, fine)

    %{
      min_value: Integer.mod(min_pos, n),
      max_value: Integer.mod(max_pos, n),
      is_inverted: analysis.inverted,
      has_rollover: Integer.floor_div(min_pos, n) != Integer.floor_div(max_pos, n)
    }
  end

  # The filter settles in steps of `fine` counts, so an end exactly at the median might
  # never be reached: move each end `fine` counts toward the other. A travel too short to
  # spare that is left as it is (the analysis rejects or accepts it on its own).
  defp pull_inward(min_pos, max_pos, fine) when abs(max_pos - min_pos) > 4 * fine do
    dir = if max_pos >= min_pos, do: 1, else: -1
    {min_pos + dir * fine, max_pos - dir * fine}
  end

  defp pull_inward(min_pos, max_pos, _fine), do: {min_pos, max_pos}

  defp broadcast_event(%State{} = state, event) do
    Phoenix.PubSub.broadcast(
      Trenino.PubSub,
      "#{@calibration_topic}:#{state.input_id}",
      {event, build_public_state(state)}
    )
  end

  defp broadcast_result(%State{} = state, result) do
    Phoenix.PubSub.broadcast(
      Trenino.PubSub,
      "#{@calibration_topic}:#{state.input_id}",
      {:calibration_result, self(), result}
    )
  end

  defp build_public_state(%State{} = state) do
    %{
      session: self(),
      input_id: state.input_id,
      pin: state.pin,
      circular: state.circular,
      raw_stream: state.raw_stream,
      current_step: state.current_step,
      current_value: state.current_value,
      noise_sample_count: state.noise_count,
      noise_required: @noise_ticks,
      noise_attempt: state.noise_attempt,
      noise: state.noise,
      hold_required: if(state.raw_stream, do: @raw_hold_samples, else: @min_sample_count),
      min_sample_count: state.min_count,
      min_unique_count: unique_count(state, state.min_samples),
      sweep_sample_count: length(state.sweep_samples),
      max_sample_count: state.max_count,
      max_unique_count: unique_count(state, state.max_samples),
      can_advance: can_advance?(state),
      stalled: state.stalled,
      result: state.result
    }
  end

  # Only the InputValue mode of an ADC input shows (and needs) distinct values.
  defp unique_count(%State{raw_stream: false}, samples), do: length(Enum.uniq(samples))
  defp unique_count(%State{}, _samples), do: 0

  defp can_advance?(%State{current_step: :ready, raw_stream: true} = state),
    do: state.current_value != nil

  defp can_advance?(%State{current_step: :ready, circular: true} = state),
    do: state.current_value != nil

  defp can_advance?(%State{current_step: :ready}), do: true

  defp can_advance?(%State{current_step: :collecting_min} = state) do
    valid_samples?(state, state.min_samples, state.min_count)
  end

  defp can_advance?(%State{current_step: :sweeping, sweep_samples: samples}) do
    length(samples) >= @min_sample_count
  end

  defp can_advance?(%State{current_step: :collecting_max} = state) do
    valid_samples?(state, state.max_samples, state.max_count)
  end

  defp can_advance?(%State{}), do: false
end
