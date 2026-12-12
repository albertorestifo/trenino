defmodule Trenino.Hardware.ConfigurationManager do
  @moduledoc """
  Manages device configuration lifecycle and coordinates between
  the Hardware context and Serial layer.

  Responsibilities:
  - Apply configurations to devices
  - Track in-flight configuration operations
  - Handle async responses (ConfigurationStored, ConfigurationError)
  - Broadcast configuration events to UI
  - Manage configuration timeouts
  - Store and broadcast input values
  - Broadcast raw samples (firmware 3.5.0 raw stream) on their own topic
  """

  use GenServer

  alias Trenino.Hardware
  alias Trenino.Hardware.Gauge
  alias Trenino.Hardware.I2cModule
  alias Trenino.Hardware.Input
  alias Trenino.Hardware.InputFaults
  alias Trenino.Serial.Connection

  alias Trenino.Serial.Protocol.ConfigurationError
  alias Trenino.Serial.Protocol.ConfigurationStored
  alias Trenino.Serial.Protocol.Configure
  alias Trenino.Serial.Protocol.InputFault
  alias Trenino.Serial.Protocol.InputValue
  alias Trenino.Serial.Protocol.ModuleError
  alias Trenino.Serial.Protocol.RawSample

  require Logger

  @config_timeout_ms 10_000
  # The firmware stores at most this many modules (MAX_MODULES in its config_manager.h).
  @max_modules 8
  # Module errors this soon after ConfigurationStored belong to that Apply.
  @module_error_window_ms 5_000
  @config_topic "hardware:configuration"
  @input_values_topic "hardware:input_values"
  @raw_samples_topic "hardware:raw_samples"
  @input_faults_topic "hardware:input_faults"

  defmodule State do
    @moduledoc false

    @type in_flight_info :: %{
            port: String.t(),
            timer_ref: reference(),
            apply_ref: reference(),
            device_id: integer()
          }

    @type t :: %__MODULE__{
            in_flight: %{integer() => in_flight_info()},
            input_values: %{String.t() => %{integer() => integer()}},
            subscribed_ports: MapSet.t(String.t()),
            applied_at: %{String.t() => integer()},
            input_faults: %{String.t() => InputFaults.t()},
            config_ids: %{String.t() => integer()},
            held: %{{String.t(), integer()} => [{reference(), integer() | nil}]}
          }

    # applied_at: port => monotonic ms of its last ConfigurationStored, so module errors
    # that follow an Apply can be told apart from the ones repeated at every connect.
    # input_faults: port => wiring faults of its inputs this session (see InputFaults).
    # config_ids: port => config_id of each connected device, to load rail limits.
    # held: {port, pin} => monitors of calibration sessions: no rail checks meanwhile.
    # Kept across a reconnect (a session outlives a USB blip) until the session ends,
    # with the config id of the device it was for: another device on the port ends it.
    defstruct in_flight: %{},
              input_values: %{},
              subscribed_ports: MapSet.new(),
              applied_at: %{},
              input_faults: %{},
              config_ids: %{},
              held: %{}
  end

  # Client API

  def start_link(opts) do
    GenServer.start_link(__MODULE__, %State{}, Keyword.merge([name: __MODULE__], opts))
  end

  @doc """
  Apply a configuration to a device.

  This generates a config_id, sends Configure messages to the device,
  and tracks the operation until ConfigurationStored or timeout.

  Returns `{:ok, config_id}` immediately - subscribe to events for completion.
  """
  @spec apply_configuration(String.t(), integer()) :: {:ok, integer()} | {:error, term()}
  def apply_configuration(port, device_id) do
    GenServer.call(__MODULE__, {:apply_configuration, port, device_id})
  end

  @doc "Subscribe to configuration events (for LiveView)"
  @spec subscribe_configuration() :: :ok | {:error, term()}
  def subscribe_configuration do
    Phoenix.PubSub.subscribe(Trenino.PubSub, @config_topic)
  end

  @doc "Subscribe to input value updates for a specific port"
  @spec subscribe_input_values(String.t()) :: :ok | {:error, term()}
  def subscribe_input_values(port) do
    # Ensure ConfigurationManager is listening to serial messages for this port
    GenServer.cast(__MODULE__, {:ensure_port_subscription, port})
    Phoenix.PubSub.subscribe(Trenino.PubSub, "#{@input_values_topic}:#{port}")
  end

  @doc "Stop receiving input value updates for a port (every subscription of the caller)."
  @spec unsubscribe_input_values(String.t()) :: :ok
  def unsubscribe_input_values(port) do
    Phoenix.PubSub.unsubscribe(Trenino.PubSub, "#{@input_values_topic}:#{port}")
  end

  @doc """
  Subscribe to raw samples for a specific port: `{:raw_sample, port, pin, value}`, about
  250 per second per input while its raw stream is on (see `SetRawStream`). They are
  never sent as `:input_value_updated`.
  """
  @spec subscribe_raw_samples(String.t()) :: :ok | {:error, term()}
  def subscribe_raw_samples(port) do
    GenServer.cast(__MODULE__, {:ensure_port_subscription, port})
    Phoenix.PubSub.subscribe(Trenino.PubSub, "#{@raw_samples_topic}:#{port}")
  end

  @doc "Unsubscribe from raw samples for a port."
  @spec unsubscribe_raw_samples(String.t()) :: :ok
  def unsubscribe_raw_samples(port) do
    Phoenix.PubSub.unsubscribe(Trenino.PubSub, "#{@raw_samples_topic}:#{port}")
  end

  @doc "Get current input values for a port"
  @spec get_input_values(String.t()) :: %{integer() => integer()}
  def get_input_values(port) do
    GenServer.call(__MODULE__, {:get_input_values, port})
  end

  @doc "Convert a config_id to port by looking up connected devices"
  @spec config_id_to_port(integer()) :: String.t() | nil
  def config_id_to_port(config_id) do
    Connection.connected_devices()
    |> Enum.find(&(&1.device_config_id == config_id))
    |> case do
      nil -> nil
      device -> device.port
    end
  end

  @doc """
  Every connected port running `config_id`. Usually one; two boards given the
  same configuration both get outputs and displays.
  """
  @spec config_id_to_ports(integer()) :: [String.t()]
  def config_id_to_ports(config_id) do
    for device <- Connection.connected_devices(),
        device.device_config_id == config_id,
        do: device.port
  end

  @doc "Convert a port to config_id by looking up connected devices"
  @spec port_to_config_id(String.t()) :: integer() | nil
  def port_to_config_id(port) do
    Connection.connected_devices()
    |> Enum.find(&(&1.port == port))
    |> case do
      nil -> nil
      device -> device.device_config_id
    end
  end

  @doc """
  Subscribe to input fault changes for every port: `{:input_faults_changed, port,
  faults}`, where `faults` maps pin to `Trenino.Hardware.InputFaults.Fault` (empty
  when none is left). `TreninoWeb.NavHook` keeps them in `@nav_input_faults` for
  every page.
  """
  @spec subscribe_input_faults() :: :ok | {:error, term()}
  def subscribe_input_faults, do: Phoenix.PubSub.subscribe(Trenino.PubSub, @input_faults_topic)

  @doc "The faulty (disabled) inputs of a port, by pin."
  @spec input_faults(String.t()) :: %{integer() => InputFaults.Fault.t()}
  def input_faults(port), do: GenServer.call(__MODULE__, {:input_faults, port})

  @doc "Ports with faulty inputs, and their faults by pin."
  @spec all_input_faults() :: %{String.t() => %{integer() => InputFaults.Fault.t()}}
  def all_input_faults, do: GenServer.call(__MODULE__, :all_input_faults)

  @doc "Use an input again whose signal looks right again."
  @spec reenable_input(String.t(), integer()) :: :ok | {:error, :not_faulty | :still_faulty}
  def reenable_input(port, pin), do: GenServer.call(__MODULE__, {:reenable_input, port, pin})

  @doc """
  Skip the rail check of an input while the calling process lives (a calibration may
  take an input to where its old calibration says it cannot go).
  """
  @spec hold_fault_checks(String.t(), integer()) :: :ok
  def hold_fault_checks(port, pin),
    do: GenServer.call(__MODULE__, {:hold_fault_checks, port, pin})

  @doc "A calibration changed: reload the rail limits."
  @spec calibration_changed() :: :ok
  def calibration_changed, do: GenServer.cast(__MODULE__, :calibration_changed)

  # Server callbacks

  @impl true
  def init(%State{} = state) do
    # Subscribe to device updates to track connections
    Connection.subscribe()
    {:ok, state}
  end

  @impl true
  def handle_call({:apply_configuration, port, device_id}, _from, %State{} = state) do
    # Subscribe to messages from this port if not already subscribed
    state = maybe_subscribe_to_port(state, port)

    case do_apply_configuration(port, device_id, state) do
      {:ok, config_id, new_state} ->
        {:reply, {:ok, config_id}, new_state}

      {:error, reason} ->
        {:reply, {:error, reason}, state}
    end
  end

  @impl true
  def handle_call({:input_faults, port}, _from, %State{} = state) do
    {:reply, port_faults(state, port), state}
  end

  @impl true
  def handle_call(:all_input_faults, _from, %State{} = state) do
    faults =
      for {port, tracker} <- state.input_faults,
          faults = InputFaults.faults(tracker),
          faults != %{},
          into: %{},
          do: {port, faults}

    {:reply, faults, state}
  end

  @impl true
  def handle_call({:reenable_input, port, pin}, _from, %State{} = state) do
    case InputFaults.reenable(Map.get(state.input_faults, port, InputFaults.new()), pin) do
      {:ok, tracker, last} ->
        state = put_tracker(state, port, tracker)
        broadcast_faults(state, port)
        state = if is_integer(last), do: pass_value(state, port, pin, last), else: state
        {:reply, :ok, state}

      {:error, _} = error ->
        {:reply, error, state}
    end
  end

  @impl true
  def handle_call({:hold_fault_checks, port, pin}, {pid, _}, %State{} = state) do
    ref = Process.monitor(pid)
    hold = {ref, Map.get(state.config_ids, port)}
    {:reply, :ok, %{state | held: Map.update(state.held, {port, pin}, [hold], &[hold | &1])}}
  end

  @impl true
  def handle_call({:get_input_values, port}, _from, %State{} = state) do
    values = Map.get(state.input_values, port, %{})
    {:reply, values, state}
  end

  @impl true
  def handle_cast({:ensure_port_subscription, port}, %State{} = state) do
    {:noreply, maybe_subscribe_to_port(state, port)}
  end

  @impl true
  def handle_cast(:calibration_changed, %State{} = state) do
    {:noreply, %{state | input_faults: Map.new(state.input_faults, &clear_limits/1)}}
  end

  @impl true
  def handle_info({:devices_updated, devices}, %State{} = state) do
    # Clear input values for disconnected devices
    connected_ports =
      devices
      |> Enum.filter(&(Map.get(&1, :status, :connected) == :connected))
      |> MapSet.new(& &1.port)

    new_input_values =
      Map.filter(state.input_values, fn {port, _} ->
        MapSet.member?(connected_ports, port)
      end)

    {active, disconnected} =
      Enum.split_with(state.in_flight, fn {_, info} ->
        MapSet.member?(connected_ports, info.port)
      end)

    Enum.each(disconnected, fn {_, info} ->
      Process.cancel_timer(info.timer_ref)
      broadcast_config_event({:configuration_failed, info.port, info.device_id, :disconnected})
    end)

    state = %{state | input_values: new_input_values, in_flight: Map.new(active)}
    {:noreply, track_connected_devices(state, devices, connected_ports)}
  end

  @impl true
  def handle_info(
        {:serial_message, port, %ConfigurationStored{config_id: config_id}},
        %State{} = state
      ) do
    case Map.pop(state.in_flight, config_id) do
      {nil, _} ->
        {:noreply, state}

      {%{port: ^port, timer_ref: timer_ref, device_id: device_id} = info, new_in_flight} ->
        Process.cancel_timer(timer_ref)

        case Hardware.confirm_configuration(device_id, config_id, Map.get(info, :fingerprint)) do
          {:ok, device} ->
            Logger.info("Configuration #{config_id} successfully stored on device")
            # Update the device connection's config_id to match
            Connection.update_device_config_id(port, config_id)
            broadcast_config_event({:configuration_applied, port, device, config_id})

            state = %{
              state
              | in_flight: new_in_flight,
                applied_at: Map.put(state.applied_at, port, now_ms()),
                config_ids: Map.put(state.config_ids, port, config_id)
            }

            {:noreply, restart_faults(state, port)}

          {:error, reason} ->
            Logger.error("Failed to update device with config_id: #{inspect(reason)}")
            broadcast_config_event({:configuration_failed, port, device_id, reason})
            {:noreply, %{state | in_flight: new_in_flight}}
        end

      {_wrong_port, _} ->
        {:noreply, state}
    end
  end

  @impl true
  def handle_info(
        {:serial_message, port, %ConfigurationError{config_id: config_id}},
        %State{} = state
      ) do
    case Map.pop(state.in_flight, config_id) do
      {nil, _} ->
        {:noreply, state}

      {%{port: ^port, timer_ref: timer_ref, device_id: device_id}, new_in_flight} ->
        Process.cancel_timer(timer_ref)
        Logger.error("Configuration #{config_id} rejected by device")
        broadcast_config_event({:configuration_failed, port, device_id, :device_rejected})
        {:noreply, %{state | in_flight: new_in_flight}}

      {_wrong_port, _} ->
        {:noreply, state}
    end
  end

  # Every consumer of input values gets them from here (the broadcast or the cache), so
  # this is where the values of a faulty input are dropped.
  @impl true
  def handle_info({:serial_message, port, %InputValue{pin: pin, value: value}}, %State{} = state) do
    state = ensure_limits(state, port)
    tracker = Map.get(state.input_faults, port, InputFaults.new())
    checks? = not Map.has_key?(state.held, {port, pin})

    case InputFaults.value(tracker, pin, value, now_ms(), checks?) do
      {:pass, tracker} ->
        {:noreply, state |> put_tracker(port, tracker) |> pass_value(port, pin, value)}

      {:drop, tracker, changed?} ->
        state = put_tracker(state, port, tracker)
        if changed?, do: broadcast_faults(state, port)
        {:noreply, state}

      {:suspect, tracker, token} ->
        if token do
          Process.send_after(
            self(),
            {:confirm_input_fault, port, pin, token},
            InputFaults.confirm_ms()
          )
        end

        {:noreply, put_tracker(state, port, tracker)}
    end
  end

  @impl true
  def handle_info(
        {:serial_message, port, %InputFault{pin: pin, reason: reason}},
        %State{} = state
      ) do
    if reason != :ok do
      Logger.warning(
        "Input on pin #{pin} of #{port} is faulty (#{reason}); disabled for this session"
      )
    end

    tracker = Map.get(state.input_faults, port, InputFaults.new())
    {tracker, changed?} = InputFaults.device_report(tracker, pin, reason)
    {:noreply, fault_changed(state, port, pin, tracker, changed?)}
  end

  @impl true
  def handle_info({:confirm_input_fault, port, pin, token}, %State{} = state) do
    case Map.fetch(state.input_faults, port) do
      # A calibration that started meanwhile wins: its values pass and end the check.
      {:ok, tracker} ->
        if Map.has_key?(state.held, {port, pin}),
          do: {:noreply, put_tracker(state, port, InputFaults.skip_check(tracker, pin, token))},
          else: {:noreply, confirm_input_fault(state, port, pin, tracker, token)}

      :error ->
        {:noreply, state}
    end
  end

  @impl true
  def handle_info({:DOWN, ref, :process, _pid, _reason}, %State{} = state) do
    held =
      state.held
      |> Map.new(fn {key, holds} -> {key, List.keydelete(holds, ref, 0)} end)
      |> Map.reject(fn {_, holds} -> holds == [] end)

    {:noreply, %{state | held: held}}
  end

  # Firmware 3.3.0 reports a gauge that failed to start (a pin the board lacks, or no
  # room in the step timer) with address 0. The message carries no pin, so it can only
  # be reported per device. The firmware repeats boot-time errors at every connect, so
  # only the ones right after an Apply are broadcast; the rest are logged.
  @impl true
  def handle_info(
        {:serial_message, port, %ModuleError{i2c_address: 0, error_code: code}},
        %State{} = state
      ) do
    Logger.warning("ModuleError: a gauge on #{port} failed to start (error_code=#{code})")

    with {:ok, at} <- Map.fetch(state.applied_at, port),
         true <- now_ms() - at <= @module_error_window_ms do
      broadcast_config_event({:gauge_start_failed, port})
    end

    {:noreply, state}
  end

  # An I2C module (display or angle sensor) that did not answer when the configuration
  # started. Broadcast every time, because a sensor missing at connect is still missing;
  # `after_apply?` tells listeners whether it follows an Apply on this port.
  @impl true
  def handle_info(
        {:serial_message, port, %ModuleError{i2c_address: addr, error_code: code}},
        %State{} = state
      ) do
    Logger.warning(
      "ModuleError: I2C module at #{I2cModule.format_i2c_address(addr)} failed init (error_code=#{code})"
    )

    after_apply? =
      case Map.fetch(state.applied_at, port) do
        {:ok, at} -> now_ms() - at <= @module_error_window_ms
        :error -> false
      end

    broadcast_config_event({:i2c_module_failed, port, addr, after_apply?})
    {:noreply, state}
  end

  @impl true
  def handle_info({:serial_message, port, %RawSample{pin: pin, value: value}}, %State{} = state) do
    # A disabled input's samples are dropped too, unless it is being calibrated.
    faulty? =
      case Map.fetch(state.input_faults, port) do
        {:ok, tracker} -> InputFaults.faulty?(tracker, pin)
        :error -> false
      end

    if not faulty? or Map.has_key?(state.held, {port, pin}) do
      Phoenix.PubSub.broadcast(
        Trenino.PubSub,
        "#{@raw_samples_topic}:#{port}",
        {:raw_sample, port, pin, value}
      )
    end

    {:noreply, state}
  end

  @impl true
  def handle_info({:serial_message, _port, _other_message}, %State{} = state) do
    {:noreply, state}
  end

  @impl true
  def handle_info({:config_timeout, config_id, apply_ref}, %State{} = state) do
    # The apply_ref ties the timeout to the apply that started it: a timeout left over
    # from an earlier apply of the same config_id must not fail the one now in flight.
    case Map.pop(state.in_flight, config_id) do
      {%{apply_ref: ^apply_ref, port: port, device_id: device_id}, new_in_flight} ->
        # The device never answered: a USB, cable or firmware condition the app can't fix.
        # The UI tells the user to reconnect, so this isn't reported as an app error.
        Logger.warning("Configuration #{config_id} timed out")
        broadcast_config_event({:configuration_failed, port, device_id, :timeout})
        {:noreply, %{state | in_flight: new_in_flight}}

      _stale_or_unknown ->
        {:noreply, state}
    end
  end

  @impl true
  def handle_info(:scan_complete, %State{} = state) do
    # Ignore scan_complete events - not relevant for configuration manager
    {:noreply, state}
  end

  # Private helpers

  # Faults of a port, by pin.
  defp port_faults(%State{} = state, port) do
    case Map.fetch(state.input_faults, port) do
      {:ok, tracker} -> InputFaults.faults(tracker)
      :error -> %{}
    end
  end

  defp pass_value(%State{} = state, port, pin, value) do
    port_values = Map.get(state.input_values, port, %{})

    Phoenix.PubSub.broadcast(
      Trenino.PubSub,
      "#{@input_values_topic}:#{port}",
      {:input_value_updated, port, pin, value}
    )

    %{state | input_values: Map.put(state.input_values, port, Map.put(port_values, pin, value))}
  end

  defp confirm_input_fault(%State{} = state, port, pin, tracker, token) do
    case InputFaults.confirm(tracker, pin, token) do
      {:fault, tracker, restore} ->
        Logger.warning(
          "Input on pin #{pin} of #{port} stays at the end of the ADC range; disabled for this session"
        )

        # Put consumers back where the lever was before the filter ramped towards the
        # rail; the value cache is then cleared with the fault.
        state =
          if is_integer(restore) and restore != get_in(state.input_values, [port, pin]),
            do: pass_value(state, port, pin, restore),
            else: state

        fault_changed(state, port, pin, tracker, true)

      {:release, tracker, value} ->
        state |> put_tracker(port, tracker) |> pass_value(port, pin, value)

      {:none, tracker} ->
        put_tracker(state, port, tracker)
    end
  end

  defp put_tracker(%State{} = state, port, tracker),
    do: %{state | input_faults: Map.put(state.input_faults, port, tracker)}

  # A newly faulty input also leaves the value cache, so nobody reads its last value.
  defp fault_changed(%State{} = state, port, _pin, tracker, false),
    do: put_tracker(state, port, tracker)

  defp fault_changed(%State{} = state, port, pin, tracker, true) do
    state = put_tracker(state, port, tracker)

    state =
      if InputFaults.faulty?(tracker, pin) do
        %{state | input_values: Map.update(state.input_values, port, %{}, &Map.delete(&1, pin))}
      else
        state
      end

    broadcast_faults(state, port)
    state
  end

  defp broadcast_faults(%State{} = state, port) do
    Phoenix.PubSub.broadcast(
      Trenino.PubSub,
      @input_faults_topic,
      {:input_faults_changed, port, port_faults(state, port)}
    )
  end

  defp clear_limits({port, tracker}), do: {port, InputFaults.clear_limits(tracker)}

  # Load the rail limits of a port's inputs on its first value after a (re)connect,
  # apply or calibration.
  defp ensure_limits(%State{} = state, port) do
    tracker = Map.get(state.input_faults, port, InputFaults.new())

    if InputFaults.limits_loaded?(tracker) do
      state
    else
      put_tracker(state, port, InputFaults.put_limits(tracker, load_limits(state, port)))
    end
  end

  defp load_limits(%State{} = state, port) do
    with {:ok, config_id} <- Map.fetch(state.config_ids, port),
         {:ok, device} <- Hardware.get_device_by_config_id(config_id),
         {:ok, inputs} <- Hardware.list_inputs(device.id) do
      InputFaults.rail_limits(inputs)
    else
      _ -> %{}
    end
  rescue
    error ->
      Logger.warning("Could not load input calibrations for #{port}: #{Exception.message(error)}")
      %{}
  end

  # A new configuration recreates the device's inputs: start the session's faults over.
  defp restart_faults(%State{} = state, port) do
    had_faults? = port_faults(state, port) != %{}
    state = %{state | input_faults: Map.delete(state.input_faults, port)}
    if had_faults?, do: broadcast_faults(state, port)
    state
  end

  # Listen to every connected controller, so its faults are known even when no page
  # shows its inputs, and forget the faults of the ones that went away.
  defp track_connected_devices(%State{} = state, devices, connected_ports) do
    config_ids =
      for device <- devices,
          MapSet.member?(connected_ports, device.port),
          is_integer(Map.get(device, :device_config_id)),
          into: %{},
          do: {device.port, device.device_config_id}

    # Subscribed from the moment a port is being opened: the device sends its
    # inputs' current state right after it is identified, before this process
    # would see the port as connected.
    opening_ports =
      for device <- devices,
          Map.get(device, :status, :connected) in [:connecting, :discovering, :connected],
          do: device.port

    state = Enum.reduce(opening_ports, state, &maybe_subscribe_to_port(&2, &1))

    {kept, gone} =
      Enum.split_with(state.input_faults, fn {port, _} ->
        MapSet.member?(connected_ports, port) and
          Map.get(state.config_ids, port) == Map.get(config_ids, port)
      end)

    state = %{
      state
      | input_faults: Map.new(kept),
        config_ids: config_ids,
        held: drop_foreign_holds(state.held, config_ids)
    }

    Enum.each(gone, fn {port, tracker} ->
      if InputFaults.faults(tracker) != %{}, do: broadcast_faults(state, port)
    end)

    state
  end

  # A hold for one device ends when another device shows up on its port. A hold taken
  # while the port's device was unknown belongs to the first one that shows up.
  defp drop_foreign_holds(held, config_ids) do
    held
    |> Map.new(fn {{port, _pin} = key, holds} ->
      now = Map.fetch(config_ids, port)
      holds = Enum.map(holds, &claim_hold(&1, now))
      {kept, dropped} = Enum.split_with(holds, &same_device?(&1, now))
      Enum.each(dropped, fn {ref, _} -> Process.demonitor(ref, [:flush]) end)
      {key, kept}
    end)
    |> Map.reject(fn {_, holds} -> holds == [] end)
  end

  defp claim_hold({ref, nil}, {:ok, config_id}), do: {ref, config_id}
  defp claim_hold(hold, _now), do: hold

  # A port with no device now keeps its holds (a USB blip).
  defp same_device?({_ref, nil}, _now), do: true
  defp same_device?({_ref, _config_id}, :error), do: true
  defp same_device?({_ref, config_id}, {:ok, now}), do: config_id == now

  defp maybe_subscribe_to_port(%State{} = state, port) do
    if MapSet.member?(state.subscribed_ports, port) do
      state
    else
      Logger.debug("ConfigurationManager subscribing to serial messages for port: #{port}")
      Connection.subscribe_messages(port)
      %{state | subscribed_ports: MapSet.put(state.subscribed_ports, port)}
    end
  end

  defp do_apply_configuration(port, device_id, %State{} = state) do
    with false <- Enum.any?(state.in_flight, fn {_, info} -> info.port == port end),
         {:ok, device} <- Hardware.get_device(device_id),
         {:ok, inputs} <- Hardware.list_inputs(device_id),
         {:ok, matrices} <- Hardware.list_matrices(device_id),
         i2c_modules = Hardware.list_i2c_modules(device_id),
         gauges = Hardware.list_gauges(device_id),
         {:ok, outputs} <- Hardware.list_outputs(device_id),
         parts = build_config_parts(inputs, matrices, i2c_modules, gauges),
         :ok <- validate_configuration(port, parts, gauges, outputs),
         :ok <- validate_gauge_pins(gauges, inputs, matrices, outputs),
         config_id = device.config_id,
         # In-flight applies are keyed by config_id, so the same configuration can't be
         # applied to a second port until the first apply finishes.
         false <- Map.has_key?(state.in_flight, config_id),
         :ok <- send_configuration_messages(port, config_id, parts, analog_format(port)) do
      apply_ref = make_ref()

      timer_ref =
        Process.send_after(self(), {:config_timeout, config_id, apply_ref}, @config_timeout_ms)

      in_flight_info = %{
        port: port,
        timer_ref: timer_ref,
        apply_ref: apply_ref,
        device_id: device_id,
        fingerprint: Hardware.config_fingerprint(inputs, matrices, i2c_modules, gauges)
      }

      new_in_flight = Map.put(state.in_flight, config_id, in_flight_info)
      {:ok, config_id, %{state | in_flight: new_in_flight}}
    else
      true -> {:error, :busy}
      error -> error
    end
  end

  # Angle-sensor inputs need the firmware their chip names (3.4.0 for the MT6701, module
  # type 8). Gauges are configure parts, but they need firmware 3.3.0 (module type 7); older
  # firmware rejects the whole configuration. The empty Configure packet sent for an
  # outputs-only configuration (outputs need no device-side parts, but the device must
  # still learn the config_id) needs firmware 3.1.0.
  defp validate_configuration(_port, parts, _gauges, _outputs)
       when length(parts) > @max_modules,
       do: {:error, :too_many_modules}

  defp validate_configuration(port, parts, gauges, outputs) do
    case angle_sensor_firmware(parts) do
      nil -> validate_configuration_floor(port, parts, gauges, outputs)
      floor -> validate_firmware_floor(port, floor)
    end
  end

  # The highest firmware any angle sensor in the parts needs (all are above the gauge floor).
  defp angle_sensor_firmware(parts) do
    parts
    |> Enum.flat_map(fn
      {:input, %Input{} = input} -> List.wrap(Input.angle_sensor(input))
      _ -> []
    end)
    |> Enum.map(& &1.firmware)
    |> Enum.max_by(&Version.parse!/1, Version, fn -> nil end)
  end

  defp validate_configuration_floor(port, parts, gauges, outputs) do
    case {gauges, parts, outputs} do
      {[], [], []} -> {:error, :no_inputs}
      {[], [], _outputs} -> validate_firmware_floor(port, "3.1.0")
      {[], _parts, _} -> :ok
      {_gauges, _, _} -> validate_firmware_floor(port, Hardware.gauge_firmware_version())
    end
  end

  # Gauge saves already refuse pins used by inputs, matrices or outputs, but those can be
  # added after the gauge. The firmware would reject the configuration (or ignore SetOutput
  # on the pin), so the clash is caught here with a clear reason.
  defp validate_gauge_pins([], _inputs, _matrices, _outputs), do: :ok

  defp validate_gauge_pins(gauges, inputs, matrices, outputs) do
    gauge_pins = MapSet.new(gauges, &Gauge.used_pins/1) |> Enum.concat() |> MapSet.new()

    other_pins =
      Enum.map(inputs, & &1.pin) ++
        Enum.map(outputs, & &1.pin) ++
        Enum.flat_map(
          matrices,
          &(Enum.map(&1.row_pins, fn p -> p.pin end) ++ Enum.map(&1.col_pins, fn p -> p.pin end))
        )

    if Enum.any?(other_pins, &MapSet.member?(gauge_pins, &1)),
      do: {:error, :gauge_pin_conflict},
      else: :ok
  end

  defp validate_firmware_floor(port, floor) do
    conn = Enum.find(Connection.connected_devices(), &(&1.port == port))

    if Hardware.firmware_at_least?(conn && conn.device_version, floor),
      do: :ok,
      else: {:error, :firmware_update_required}
  end

  # Firmware 3.5.0 filters analog inputs and takes the filter values in their Configure
  # payloads; older firmware gets the legacy payloads (whose sensitivity byte did nothing).
  defp analog_format(port),
    do: if(Hardware.analog_filter_port?(port), do: :filter, else: :legacy)

  defp send_configuration_messages(port, config_id, [], _analog_format) do
    Connection.send_message(port, %Configure{
      config_id: config_id,
      total_parts: 0,
      part_number: 0,
      input_type: :empty
    })
  end

  defp send_configuration_messages(port, config_id, config_parts, analog_format) do
    total_parts = length(config_parts)

    Logger.info(
      "Sending configuration to device on #{port}: config_id=#{config_id}, total_parts=#{total_parts}"
    )

    config_parts
    |> Enum.with_index()
    |> Enum.reduce_while(:ok, fn {part, index}, :ok ->
      message = build_configure_message(config_id, total_parts, index, part, analog_format)
      Logger.info("  [#{index + 1}/#{total_parts}] #{inspect(message)}")

      case Connection.send_message(port, message) do
        :ok -> {:cont, :ok}
        error -> {:halt, error}
      end
    end)
  end

  defp build_config_parts(inputs, matrices, i2c_modules, gauges) do
    input_parts = Enum.map(inputs, &{:input, &1})
    matrix_parts = Enum.map(matrices, &{:matrix, &1})
    i2c_parts = Enum.map(i2c_modules, &{:i2c_module, &1})
    gauge_parts = Enum.map(gauges, &{:gauge, &1})
    input_parts ++ matrix_parts ++ i2c_parts ++ gauge_parts
  end

  defp build_configure_message(
         config_id,
         total_parts,
         part_number,
         {:input, %Input{input_type: :analog, sensor: :mt6701} = input},
         analog_format
       ) do
    {hysteresis, smoothing} = Input.filter_params(input)

    %Configure{
      config_id: config_id,
      total_parts: total_parts,
      part_number: part_number,
      input_type: :mt6701,
      i2c_address: input.i2c_address,
      pin: input.pin,
      hysteresis: hysteresis,
      smoothing: smoothing,
      legacy: analog_format == :legacy
    }
  end

  defp build_configure_message(
         config_id,
         total_parts,
         part_number,
         {:input, %Input{input_type: :analog} = input},
         analog_format
       ) do
    {hysteresis, smoothing} = Input.filter_params(input)

    %Configure{
      config_id: config_id,
      total_parts: total_parts,
      part_number: part_number,
      input_type: :analog,
      pin: input.pin,
      hysteresis: hysteresis,
      smoothing: smoothing,
      legacy: analog_format == :legacy
    }
  end

  defp build_configure_message(
         config_id,
         total_parts,
         part_number,
         {:input, %Input{input_type: :button} = input},
         _analog_format
       ) do
    %Configure{
      config_id: config_id,
      total_parts: total_parts,
      part_number: part_number,
      input_type: :button,
      pin: input.pin,
      debounce: input.debounce
    }
  end

  defp build_configure_message(
         config_id,
         total_parts,
         part_number,
         {:matrix, matrix},
         _analog_format
       ) do
    # Get row and col pins from the matrix association
    row_pins =
      matrix.row_pins
      |> Enum.sort_by(& &1.position)
      |> Enum.map(& &1.pin)

    col_pins =
      matrix.col_pins
      |> Enum.sort_by(& &1.position)
      |> Enum.map(& &1.pin)

    %Configure{
      config_id: config_id,
      total_parts: total_parts,
      part_number: part_number,
      input_type: :matrix,
      row_pins: row_pins,
      col_pins: col_pins
    }
  end

  defp build_configure_message(
         config_id,
         total_parts,
         part_number,
         {:i2c_module, %I2cModule{module_chip: :ht16k33} = mod},
         _analog_format
       ) do
    %Configure{
      config_id: config_id,
      total_parts: total_parts,
      part_number: part_number,
      input_type: :ht16k33,
      i2c_address: mod.i2c_address,
      brightness: mod.params.brightness,
      num_digits: mod.params.num_digits
    }
  end

  defp build_configure_message(
         config_id,
         total_parts,
         part_number,
         {:gauge, %Gauge{} = gauge},
         _analog_format
       ) do
    %Configure{
      config_id: config_id,
      total_parts: total_parts,
      part_number: part_number,
      input_type: :gauge,
      driver: gauge.driver,
      pins: gauge.pins,
      travel: gauge.travel,
      max_speed: gauge.max_speed,
      acceleration: gauge.acceleration,
      reverse: gauge.reverse
    }
  end

  defp now_ms, do: System.monotonic_time(:millisecond)

  defp broadcast_config_event(event) do
    Phoenix.PubSub.broadcast(Trenino.PubSub, @config_topic, event)
  end
end
