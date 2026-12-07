defmodule Trenino.Serial.Connection do
  @moduledoc """
  Manages connections to trenino devices over serial ports.

  Implements a state machine for each port's lifecycle, preventing race
  conditions between discovery, connection, and cleanup operations.
  """

  use GenServer

  alias Circuits.UART
  alias Trenino.Firmware.BoardDetection
  alias Trenino.Serial.Connection.DeviceConnection
  alias Trenino.Serial.Connection.State
  alias Trenino.Serial.Discovery
  alias Trenino.Serial.Framing
  alias Trenino.Serial.Protocol.Message

  require Logger

  # Scan for new ports every 2 seconds. Enumerating ports is cheap and only
  # untracked ports (or failed ports due for a retry) are opened, so a board
  # that is plugged in connects within a couple of seconds.
  # Failed ports are retried with a growing backoff (DeviceConnection.retry_backoff_ms/1).
  @default_scan_interval_ms 2_000
  # The first scan waits for the app to settle after startup.
  @default_initial_scan_delay_ms 1_000
  # Timeout for cleanup operations (failsafe if task crashes)
  @cleanup_timeout_ms 5_000
  # Timeout for discovery operations (3s settle + 5×1s reads + buffer)
  @discovery_timeout_ms 10_000
  # Default GenServer.call timeout for blocking public API calls (ms).
  # Overridable via Application env for tests.
  @default_call_timeout_ms 5_000
  # Safety net for list_ports/0. The helper's own 5s timeout starts only once
  # its port has opened, and opening it can itself take seconds while
  # antivirus scans the executable, so leave plenty of room for both.
  @enumerate_task_timeout_ms 15_000
  # Scan interval while port enumeration keeps failing (helper cannot run).
  @enumerate_failure_scan_interval_ms 30_000

  # Port name patterns to ignore (Bluetooth, debug consoles, etc.)
  @ignored_port_patterns [
    ~r/Bluetooth/i,
    ~r/debug/i,
    ~r/TONE/i
  ]

  # USB IDs of the Caterina bootloaders on the ATmega32U4 boards we flash
  # (Leonardo, Micro, SparkFun Pro Micro 5V and 3.3V). The bootloader only
  # lives for ~8 seconds and speaks avr109, not our protocol: opening it for
  # discovery holds the port (exclusively on Windows) and writes our
  # handshake into the bootloader, so avrdude cannot flash it.
  @bootloader_usb_ids [
    {0x2341, 0x0036},
    {0x2341, 0x0037},
    {0x2A03, 0x0036},
    {0x2A03, 0x0037},
    {0x1B4F, 0x9203},
    {0x1B4F, 0x9205}
  ]

  @pubsub_topic "device_updates"
  @serial_messages_topic "serial:messages"

  def start_link(_opts) do
    GenServer.start_link(__MODULE__, %State{}, name: __MODULE__)
  end

  @doc """
  True if a `list_ports/0` entry is the Caterina bootloader of a board we
  flash (Leonardo, Micro, SparkFun Pro Micro).
  """
  @spec bootloader_port?(map() | nil) :: boolean()
  def bootloader_port?(%{vendor_id: vendor_id, product_id: product_id}),
    do: {vendor_id, product_id} in @bootloader_usb_ids

  def bootloader_port?(_info), do: false

  @doc "Get all connected devices"
  @spec connected_devices() :: [DeviceConnection.t()]
  def connected_devices do
    GenServer.call(__MODULE__, :connected_devices, call_timeout())
  catch
    :exit, _ -> []
  end

  @doc "Get all tracked devices (any status)"
  @spec list_devices() :: [DeviceConnection.t()]
  def list_devices do
    GenServer.call(__MODULE__, :list_devices, call_timeout())
  catch
    :exit, _ -> []
  end

  @doc """
  Get all available serial ports (filtered by ignored patterns).

  Returns `[]` when the ports cannot be listed (see `list_ports/0`).
  """
  @spec enumerate_ports() :: [String.t()]
  def enumerate_ports do
    case list_ports() do
      {:ok, ports} ->
        ports
        |> Map.keys()
        |> Enum.reject(&ignored_port?/1)
        |> Enum.sort()

      {:error, _reason} ->
        []
    end
  end

  @doc """
  List serial ports without letting the enumerator helper crash the caller.

  `Circuits.UART.enumerate/0` runs a native helper. When the helper cannot
  start (`:eacces` from antivirus or permissions, raised as `ErlangError`) or
  exits without replying (its 5s timeout then closes an already-closed port,
  raising `ArgumentError`), this returns `{:error, exception}`. Callers decide
  how to log it: the discovery poll runs every couple of seconds.

  The helper runs in a short-lived task. Its port is owned by the process that
  calls `Circuits.UART.enumerate/0`, and a reply that arrives just after the
  helper's 5s timeout stays in that process's mailbox as a stray
  `{port, {:data, _}}` message. Running it in a task means that message dies
  with the task instead of reaching the caller (it crashed this GenServer).
  """
  @spec list_ports() :: {:ok, %{String.t() => map()}} | {:error, Exception.t()}
  def list_ports do
    task = Task.Supervisor.async_nolink(Trenino.TaskSupervisor, &enumerate_in_task/0)

    case Task.yield(task, @enumerate_task_timeout_ms) || Task.shutdown(task, :brutal_kill) do
      {:ok, {:ok, ports}} ->
        {:ok, ports}

      {:ok, {:error, exception}} ->
        {:error, exception}

      {:ok, {:raise, exception, stacktrace}} ->
        reraise exception, stacktrace

      {:exit, reason} ->
        {:error, %ErlangError{original: {:enumerate_exited, reason}}}

      nil ->
        {:error, %ErlangError{original: :enumerate_timeout}}
    end
  end

  defp enumerate_in_task do
    {:ok, UART.enumerate()}
  rescue
    e in [ArgumentError, ErlangError] -> {:error, e}
    # Anything else (the test-suite hardware guard included) is re-raised in
    # the caller, as before enumeration ran in a task.
    e -> {:raise, e, __STACKTRACE__}
  end

  defp ignored_port?(port) do
    Enum.any?(@ignored_port_patterns, &Regex.match?(&1, port))
  end

  defp call_timeout do
    Application.get_env(:trenino, :serial_connection_call_timeout_ms, @default_call_timeout_ms)
  end

  @doc "Trigger an immediate device scan"
  @spec scan() :: :ok
  def scan do
    GenServer.cast(__MODULE__, :scan)
  end

  @doc "Disconnect a specific device by port"
  @spec disconnect(String.t()) :: :ok
  def disconnect(port) do
    GenServer.cast(__MODULE__, {:disconnect, port})
  end

  @doc """
  Update the config_id for a connected device.

  This is called when a configuration is successfully applied to update
  the device's tracked config_id to match what's now stored on the device.
  """
  @spec update_device_config_id(String.t(), integer()) :: :ok
  def update_device_config_id(port, config_id) do
    GenServer.cast(__MODULE__, {:update_config_id, port, config_id})
  end

  @doc "Subscribe to device update events"
  @spec subscribe() :: :ok | {:error, term()}
  def subscribe do
    Phoenix.PubSub.subscribe(Trenino.PubSub, @pubsub_topic)
  end

  @doc "Subscribe to serial messages from a specific port"
  @spec subscribe_messages(String.t()) :: :ok | {:error, term()}
  def subscribe_messages(port) do
    Phoenix.PubSub.subscribe(Trenino.PubSub, "#{@serial_messages_topic}:#{port}")
  end

  @doc """
  Send a message to a device on the specified port.

  The message must implement the Message behaviour and will be encoded
  before sending over the serial connection.
  """
  @spec send_message(String.t(), Message.t()) :: :ok | {:error, term()}
  def send_message(port, message) do
    GenServer.call(__MODULE__, {:send_message, port, message})
  catch
    :exit, reason -> {:error, exit_reason(reason)}
  end

  @doc """
  Request exclusive access to a port for firmware upload.

  Closes any existing UART connection and marks the port as uploading.
  Returns a token that must be used to release the port.

  Works for any port - connected, disconnected, or not yet tracked.
  Avrdude will handle the actual device connection.

  The calling process owns the token: if it exits before releasing, the port
  is released. If the call times out, the request is abandoned so a late grant
  does not leave the port reserved with a token nobody holds.

  ## Returns

    * `{:ok, token}` - Port is now available for avrdude
    * `{:error, :upload_in_progress}` - This port is already being flashed
    * `{:error, reason}` - The connection manager did not answer (busy or restarting)
  """
  @spec request_upload_access(String.t()) ::
          {:ok, String.t()} | {:error, :upload_in_progress | term()}
  def request_upload_access(port) do
    request_ref = make_ref()

    try do
      GenServer.call(__MODULE__, {:request_upload_access, port, request_ref}, call_timeout())
    catch
      :exit, reason ->
        # The request may still be queued. Casts from this process are handled
        # after its earlier call, so a late grant is released right away.
        GenServer.cast(__MODULE__, {:abandon_upload_access, port, request_ref})
        {:error, exit_reason(reason)}
    end
  end

  @doc """
  Release upload access and allow reconnection.

  The port will be rediscovered on the next scan cycle.

  ## Returns

    * `:ok` - Port released successfully
    * `{:error, :invalid_token}` - Token doesn't match
  """
  @spec release_upload_access(String.t(), String.t()) :: :ok | {:error, :invalid_token}
  def release_upload_access(port, token) do
    GenServer.call(__MODULE__, {:release_upload_access, port, token})
  end

  # Server callbacks

  @impl true
  def init(%State{} = state) do
    # UART processes are linked so they die with this server and never keep a
    # port open as orphans. Circuits.UART exits with :port_timed_out when its
    # port program stops answering (flaky USB device); trapping exits turns
    # that into a message instead of taking this server down with it. The
    # :DOWN monitor handler does the state bookkeeping.
    Process.flag(:trap_exit, true)

    schedule_discovery(
      Application.get_env(
        :trenino,
        :serial_initial_scan_delay_ms,
        @default_initial_scan_delay_ms
      )
    )

    {:ok, state}
  end

  @impl true
  def handle_call(:connected_devices, _from, state) do
    {:reply, State.connected_devices(state), state}
  end

  @impl true
  def handle_call(:list_devices, _from, %State{ports: ports} = state) do
    {:reply, Map.values(ports), state}
  end

  @impl true
  def handle_call({:send_message, port, message}, _from, state) do
    case State.get(state, port) do
      %DeviceConnection{status: :connected, pid: pid} ->
        # Get the module that implements the Message behaviour for encoding
        module = message.__struct__

        case module.encode(message) do
          {:ok, encoded} ->
            {:reply, safe_write(pid, encoded), state}

          {:error, reason} ->
            {:reply, {:error, {:encode_failed, reason}}, state}
        end

      %DeviceConnection{status: status} ->
        {:reply, {:error, {:not_connected, status}}, state}

      nil ->
        {:reply, {:error, :unknown_port}, state}
    end
  end

  @impl true
  def handle_call({:request_upload_access, port, request_ref}, {owner, _tag}, state) do
    if port_uploading?(state, port) do
      {:reply, {:error, :upload_in_progress}, state}
    else
      {token, updated_state} = grant_upload_access(state, port, owner, request_ref)
      broadcast_update(updated_state)
      {:reply, {:ok, token}, updated_state}
    end
  end

  @impl true
  def handle_call({:release_upload_access, port, token}, _from, state) do
    case State.get(state, port) do
      %DeviceConnection{status: :uploading, upload_token: ^token} ->
        {:reply, :ok, release_upload(state, port)}

      _ ->
        {:reply, {:error, :invalid_token}, state}
    end
  end

  @impl true
  def handle_cast(:scan, state) do
    # Clear failed ports so manual scan bypasses backoff
    updated_state = state |> clear_failed_ports() |> discover_new_ports()
    broadcast_scan_complete()
    {:noreply, updated_state}
  end

  @impl true
  def handle_cast({:connect, port}, state), do: handle_cast({:connect, port, nil}, state)

  def handle_cast({:connect, port, usb_ids}, state) do
    # Double-check we should still connect (state may have changed)
    if should_connect?(port, state) do
      do_connect(port, usb_ids, state)
    else
      {:noreply, state}
    end
  end

  @impl true
  def handle_cast({:check_device, port}, state) do
    case State.get(state, port) do
      %DeviceConnection{status: :discovering, pid: pid} = conn ->
        do_discover(conn, pid, state)

      _ ->
        # Port no longer in discovering state, ignore
        {:noreply, state}
    end
  end

  @impl true
  def handle_cast({:discovery_result, port, attempt, result}, state) do
    case {State.get(state, port), result} do
      {%DeviceConnection{status: :discovering, attempt: ^attempt} = conn, {:ok, identity}} ->
        Logger.info("Discovered device #{inspect(identity)} on port #{port}")
        updated_state = State.put(state, DeviceConnection.mark_connected(conn, identity))
        broadcast_update(updated_state)
        {:noreply, updated_state}

      {%DeviceConnection{status: :discovering, attempt: ^attempt}, {:error, reason}} ->
        Logger.warning("Failed to discover device on port #{port}: #{inspect(reason)}")
        updated_state = State.update(state, port, &DeviceConnection.set_error_reason(&1, reason))
        broadcast_update(updated_state)
        GenServer.cast(self(), {:disconnect, port})
        {:noreply, updated_state}

      _ ->
        # Port changed state (or started a new attempt) while the discovery
        # Task was running: timed out, disconnected.
        {:noreply, state}
    end
  end

  @impl true
  def handle_cast({:disconnect, port}, state) do
    case State.get(state, port) do
      conn when is_nil(conn) or conn.status in [:disconnecting, :failed] ->
        # Not tracked or already cleaning up
        {:noreply, state}

      # avrdude owns the port until the upload releases it; dropping it here
      # would let discovery reopen it mid-flash.
      %DeviceConnection{status: :uploading} ->
        {:noreply, state}

      %DeviceConnection{pid: pid} = conn ->
        updated_state = State.put(state, DeviceConnection.mark_disconnecting(conn))
        broadcast_update(updated_state)
        start_async_cleanup(port, pid, conn.attempt)
        {:noreply, updated_state}
    end
  end

  @impl true
  def handle_cast({:abandon_upload_access, port, request_ref}, state) do
    case Map.get(state.upload_owners, port) do
      %{request_ref: ^request_ref} ->
        Logger.warning("Upload access to #{port} was granted after the request timed out")
        {:noreply, release_upload(state, port)}

      _ ->
        {:noreply, state}
    end
  end

  @impl true
  def handle_cast({:cleanup_complete, port, attempt}, state) do
    case State.get(state, port) do
      %DeviceConnection{status: :disconnecting, attempt: ^attempt} = conn ->
        Logger.debug("Cleanup complete for port #{port}")
        updated_state = State.put(state, DeviceConnection.mark_failed(conn))
        broadcast_update(updated_state)
        {:noreply, updated_state}

      _ ->
        # Already failed (cleanup timeout), granted for upload meanwhile, no
        # longer tracked, or cleanup of an earlier attempt on this port.
        {:noreply, state}
    end
  end

  @impl true
  def handle_cast({:update_config_id, port, config_id}, state) do
    case State.get(state, port) do
      %DeviceConnection{status: :connected} = conn ->
        updated_conn = %DeviceConnection{conn | device_config_id: config_id}
        updated_state = State.put(state, updated_conn)
        broadcast_update(updated_state)
        {:noreply, updated_state}

      _ ->
        # Device not connected, ignore
        {:noreply, state}
    end
  end

  @impl true
  def handle_info(:discover, %State{} = state) do
    updated_state = discover_new_ports(state)

    # While the enumerator helper is failing, each attempt can block this
    # GenServer for its 5s timeout, so poll much less often until it recovers.
    if updated_state.enumerate_failing?,
      do: schedule_discovery(@enumerate_failure_scan_interval_ms),
      else: schedule_discovery()

    {:noreply, updated_state}
  end

  @impl true
  def handle_info(:post_upload_scan, state) do
    {:noreply, discover_new_ports(state)}
  end

  @impl true
  def handle_info({:circuits_uart, port, {:error, reason}}, state) do
    Logger.warning("Error on port #{port}: #{inspect(reason)}")
    # Store the error reason before disconnecting
    updated_state =
      State.update(state, port, &DeviceConnection.set_error_reason(&1, reason))

    GenServer.cast(self(), {:disconnect, port})
    {:noreply, updated_state}
  end

  @impl true
  def handle_info({:circuits_uart, port, data}, state) do
    case Message.decode(data) do
      {:ok, message} ->
        broadcast_message(port, message)

      {:error, reason} ->
        Logger.warning("Failed to decode message from port #{port}: #{inspect(reason)}")
    end

    {:noreply, state}
  end

  # Exit signals from linked UART processes. The :DOWN handler below updates
  # the port state, so these only need to be consumed.
  @impl true
  def handle_info({:EXIT, _pid, _reason}, state) do
    {:noreply, state}
  end

  # The process holding an upload token exited without releasing it.
  @impl true
  def handle_info({:DOWN, ref, :process, pid, reason}, state) do
    case upload_owner_port(state, ref) do
      nil ->
        case find_port_by_pid(state, pid) do
          nil -> {:noreply, state}
          port -> handle_uart_down(state, port, reason)
        end

      port ->
        Logger.warning("Upload owner for port #{port} exited (#{inspect(reason)}), releasing it")
        {:noreply, release_upload(state, port)}
    end
  end

  @impl true
  def handle_info({:cleanup_timeout, port, attempt}, state) do
    case State.get(state, port) do
      %DeviceConnection{status: :disconnecting, attempt: ^attempt} = conn ->
        Logger.warning("Cleanup timeout for port #{port}, forcing to failed state")
        updated_state = State.put(state, DeviceConnection.mark_failed(conn))
        broadcast_update(updated_state)
        {:noreply, updated_state}

      _ ->
        # Already completed or no longer tracked
        {:noreply, state}
    end
  end

  @impl true
  def handle_info({:discovery_timeout, port, attempt}, state) do
    case State.get(state, port) do
      %DeviceConnection{status: :discovering, attempt: ^attempt} ->
        Logger.warning("Discovery timeout for port #{port}")
        # Store the error reason before disconnecting
        updated_state =
          State.update(state, port, &DeviceConnection.set_error_reason(&1, :no_valid_response))

        broadcast_update(updated_state)
        GenServer.cast(self(), {:disconnect, port})
        {:noreply, updated_state}

      _ ->
        # Already progressed past discovering, or the timer belongs to an
        # earlier attempt on this port
        {:noreply, state}
    end
  end

  # Crashing on a stray message would drop every open device, so ignore it.
  # Late port data (a helper reply after its caller gave up) is expected
  # noise. Anything else is logged as an error so it still reaches Sentry,
  # with only the message's shape: its contents may hold device details.
  @impl true
  def handle_info({port, {:data, _data}}, state) when is_port(port) do
    Logger.warning("Serial connection ignored late data from a closed port")
    {:noreply, state}
  end

  def handle_info(message, state) do
    Logger.error("Serial connection ignored an unexpected message: #{message_shape(message)}")
    {:noreply, state}
  end

  defp message_shape(message) when is_tuple(message) and tuple_size(message) > 0 do
    case elem(message, 0) do
      tag when is_atom(tag) -> "{#{inspect(tag)}, ...} (#{tuple_size(message)} elements)"
      _ -> "tuple of #{tuple_size(message)} elements"
    end
  end

  defp message_shape(message) when is_atom(message), do: inspect(message)
  defp message_shape(_message), do: "non-tuple term"

  defp handle_uart_down(state, port, reason) do
    case State.get(state, port) do
      # Cleanup is already stopping this UART; {:cleanup_complete} marks the
      # port failed and broadcasts.
      %DeviceConnection{status: :disconnecting} ->
        {:noreply, state}

      conn ->
        if reason != :normal do
          Logger.warning("UART process for port #{port} died: #{inspect(reason)}")
        end

        # Mark as failed directly since the process is already dead
        failed_conn =
          conn
          |> DeviceConnection.set_error_reason("Connection lost unexpectedly")
          |> DeviceConnection.mark_disconnecting()
          |> DeviceConnection.mark_failed()

        updated_state = State.put(state, failed_conn)
        broadcast_update(updated_state)
        {:noreply, updated_state}
    end
  end

  defp upload_in_progress?(%State{ports: ports}) do
    ports |> Map.values() |> Enum.any?(&(&1.status == :uploading))
  end

  defp upload_owner_port(%State{upload_owners: owners}, ref) do
    Enum.find_value(owners, fn
      {port, %{monitor_ref: ^ref}} -> port
      _ -> nil
    end)
  end

  defp port_uploading?(state, port) do
    match?(%DeviceConnection{status: :uploading}, State.get(state, port))
  end

  # Closes any UART on the port, marks it :uploading and monitors the owner,
  # so the port is released if the owner exits without releasing it.
  defp grant_upload_access(state, port, owner, request_ref) do
    conn =
      case State.get(state, port) do
        %DeviceConnection{pid: pid} = conn when is_pid(pid) ->
          safe_close_uart(pid)
          conn

        %DeviceConnection{} = conn ->
          conn

        # Port not tracked - create a temporary entry for upload
        nil ->
          %DeviceConnection{port: port, status: :available}
      end

    {updated_conn, token} = DeviceConnection.mark_uploading(conn)

    upload_owner = %{
      pid: owner,
      monitor_ref: Process.monitor(owner),
      request_ref: request_ref
    }

    # A stale owner (its port was dropped without a release) stops being watched.
    case Map.get(state.upload_owners, port) do
      %{monitor_ref: ref} -> Process.demonitor(ref, [:flush])
      nil -> :ok
    end

    owners = Map.put(state.upload_owners, port, upload_owner)
    {token, %State{State.put(state, updated_conn) | upload_owners: owners}}
  end

  defp release_upload(%State{upload_owners: owners} = state, port) do
    {owner, owners} = Map.pop(owners, port)
    if owner, do: Process.demonitor(owner.monitor_ref, [:flush])

    # Remove the port entry so it's discovered fresh (no backoff delay)
    updated_state = %State{State.delete(state, port) | upload_owners: owners}
    broadcast_update(updated_state)
    # Trigger a scan soon to reconnect quickly
    Process.send_after(self(), :post_upload_scan, 500)
    updated_state
  end

  # GenServer.call exits as {reason, {GenServer, :call, args}}; keep the reason.
  defp exit_reason({reason, {GenServer, :call, _args}}), do: reason
  defp exit_reason(reason), do: reason

  defp safe_write(pid, encoded) do
    UART.write(pid, encoded)
  catch
    :exit, reason ->
      Logger.warning("Write to UART process failed: #{inspect(exit_reason(reason))}")
      {:error, exit_reason(reason)}
  end

  defp schedule_discovery do
    schedule_discovery(
      Application.get_env(:trenino, :serial_scan_interval_ms, @default_scan_interval_ms)
    )
  end

  defp schedule_discovery(interval_ms) do
    Process.send_after(self(), :discover, interval_ms)
  end

  defp broadcast_update(state) do
    devices = Map.values(state.ports)
    Phoenix.PubSub.broadcast(Trenino.PubSub, @pubsub_topic, {:devices_updated, devices})
  end

  defp broadcast_scan_complete do
    Phoenix.PubSub.broadcast(Trenino.PubSub, @pubsub_topic, :scan_complete)
  end

  defp broadcast_message(port, message) do
    Phoenix.PubSub.broadcast(
      Trenino.PubSub,
      "#{@serial_messages_topic}:#{port}",
      {:serial_message, port, message}
    )
  end

  defp discover_new_ports(%State{} = state) do
    case list_ports() do
      {:ok, ports} ->
        if state.enumerate_failing?, do: Logger.info("Serial port enumeration recovered")

        %State{} = pruned_state = prune_vanished_failed_ports(state, Map.keys(ports))

        ports
        |> Enum.reject(fn {_port, info} -> bootloader_port?(info) end)
        |> Map.new(fn {port, info} -> {port, BoardDetection.usb_ids(info)} end)
        |> connect_eligible_ports(pruned_state)

        %State{pruned_state | enumerate_failing?: false}

      {:error, error} ->
        # Environmental (the native helper cannot run). Warn once per failure
        # streak rather than on every poll, and treat it as "no ports".
        unless state.enumerate_failing? do
          Logger.warning(
            "Could not list serial ports, the serial helper failed: " <>
              Exception.message(error)
          )
        end

        %State{state | enumerate_failing?: true}
    end
  end

  # A failed port that is no longer enumerated was unplugged. Forget it so it
  # stops showing as failed, and so a board plugged in again under the same
  # name starts with no failures instead of inheriting the old backoff. Only
  # :failed entries are dropped; ports that are uploading, connecting or
  # connected are managed by their own flows.
  defp prune_vanished_failed_ports(%State{ports: tracked} = state, enumerated) do
    vanished =
      for {port, %DeviceConnection{status: :failed}} <- tracked, port not in enumerated, do: port

    if vanished == [] do
      state
    else
      pruned_state = Enum.reduce(vanished, state, &State.delete(&2, &1))
      broadcast_update(pruned_state)
      pruned_state
    end
  end

  # all_ports maps each port to its USB vendor and product id (nil if unlisted).
  defp connect_eligible_ports(all_ports, state) do
    eligible_ports = Enum.filter(all_ports, fn {port, _usb} -> should_connect?(port, state) end)

    # Scans run every few seconds; only log when there is something to connect.
    if eligible_ports != [] do
      Logger.debug(
        "Discovery: found #{map_size(all_ports)} ports, #{length(eligible_ports)} eligible"
      )
    end

    Enum.each(eligible_ports, fn {port, usb_ids} ->
      GenServer.cast(__MODULE__, {:connect, port, usb_ids})
    end)
  end

  # While an upload runs, no new port is opened: the board re-enumerates (on
  # Windows under a new COM port) and avrdude must be the only one talking to
  # it until the upload ends. The port is rediscovered after the upload.
  defp should_connect?(port, state) do
    not ignored_port?(port) and
      not upload_in_progress?(state) and
      case State.get(state, port) do
        # Not tracked, should connect
        nil -> true
        # Failed and backoff expired, should retry
        conn -> DeviceConnection.should_retry?(conn)
      end
  end

  defp find_port_by_pid(%State{ports: ports}, pid) do
    case Enum.find(ports, fn {_port, conn} -> conn.pid == pid end) do
      {port, _conn} -> port
      nil -> nil
    end
  end

  defp clear_failed_ports(%State{ports: ports} = state) do
    failed_ports =
      ports
      |> Enum.filter(fn {_port, conn} -> conn.status == :failed end)
      |> Enum.map(fn {port, _conn} -> port end)

    Enum.reduce(failed_ports, state, &State.delete(&2, &1))
  end

  defp do_connect(port, usb_ids, state) do
    case UART.start_link() do
      {:ok, pid} ->
        Process.monitor(pid)
        do_open_port(port, pid, usb_ids, state)

      {:error, reason} ->
        Logger.error("Failed to start UART process for port #{port}: #{inspect(reason)}")
        {:noreply, state}
    end
  end

  defp do_open_port(port, pid, usb_ids, state) do
    # Track immediately in :connecting state, keeping the failure count of a
    # previous failed attempt so the retry backoff keeps growing
    conn =
      port
      |> DeviceConnection.new(pid, State.get(state, port))
      |> DeviceConnection.put_usb_ids(usb_ids)

    state_with_conn = State.put(state, conn)
    # Show "Connecting" right away: opening the port can take a moment and a
    # retried port would otherwise keep showing "Failed" until the handshake ends.
    broadcast_update(state_with_conn)

    # UART.open is a GenServer.call to the UART process. If the UART process's
    # internal port communication times out, it calls exit(:port_timed_out),
    # which propagates through GenServer.call as an exit signal. We catch it
    # here to prevent crashing the Connection GenServer.
    result =
      try do
        UART.open(pid, port,
          active: false,
          speed: 115_200,
          framing: Framing,
          rx_framing_timeout: 1_000
        )
      catch
        :exit, reason -> {:error, exit_reason(reason)}
      end

    case result do
      :ok ->
        Logger.info("Connected to device on port #{port}")
        updated_state = State.update(state_with_conn, port, &DeviceConnection.mark_discovering/1)
        broadcast_update(updated_state)
        # Schedule discovery timeout failsafe, tagged with this attempt so it
        # cannot kill a later attempt on the same port
        Process.send_after(
          self(),
          {:discovery_timeout, port, conn.attempt},
          @discovery_timeout_ms
        )

        GenServer.cast(self(), {:check_device, port})
        {:noreply, updated_state}

      {:error, reason} ->
        Logger.warning("Failed to open port #{port}: #{inspect(reason)}")
        # Mark as disconnecting with error reason and cleanup
        updated_state =
          State.update(state_with_conn, port, fn conn ->
            conn
            |> DeviceConnection.set_error_reason(reason)
            |> DeviceConnection.mark_disconnecting()
          end)

        broadcast_update(updated_state)
        start_async_cleanup(port, pid, conn.attempt)
        {:noreply, updated_state}
    end
  end

  defp do_discover(%DeviceConnection{port: port, attempt: attempt}, pid, state) do
    # Discovery is performed in a Task so the GenServer stays responsive
    # to other messages (send_message calls, UART data from connected devices)
    # while waiting for the 3-second DTR settle delay and identity handshake.
    Task.start(fn ->
      result =
        try do
          with {:ok, identity} <- Discovery.discover(pid),
               :ok <- UART.configure(pid, active: true) do
            {:ok, identity}
          end
        catch
          :exit, reason -> {:error, exit_reason(reason)}
        end

      GenServer.cast(__MODULE__, {:discovery_result, port, attempt, result})
    end)

    {:noreply, state}
  end

  defp start_async_cleanup(port, pid, attempt) do
    # Schedule a failsafe timeout in case the task crashes
    Process.send_after(self(), {:cleanup_timeout, port, attempt}, @cleanup_timeout_ms)

    Task.start(fn ->
      try do
        safe_stop_uart(pid)
      catch
        kind, reason ->
          Logger.debug("Cleanup error for #{port}: #{kind} #{inspect(reason)}")
      end

      # Always notify completion, even if cleanup had errors
      GenServer.cast(__MODULE__, {:cleanup_complete, port, attempt})
    end)
  end

  # Safely closes a UART connection for firmware upload.
  # Only closes the port, doesn't stop the GenServer process.
  defp safe_close_uart(pid) when is_pid(pid) do
    if Process.alive?(pid) do
      try do
        UART.close(pid)
        GenServer.stop(pid, :normal, 100)
      catch
        :exit, _ -> :ok
      end
    end

    :ok
  end

  # Safely stops a UART process, handling unresponsive or dead processes.
  # The process is stopped even after a clean close, so a failed port does not
  # leave its UART process and port program running until the next retry.
  defp safe_stop_uart(pid) when is_pid(pid) do
    if Process.alive?(pid) do
      try do
        UART.close(pid)
      catch
        :exit, _ -> :ok
      end

      force_stop(pid)
    else
      :ok
    end
  end

  defp force_stop(pid) do
    try do
      GenServer.stop(pid, :normal, 100)
    catch
      :exit, _ ->
        if Process.alive?(pid), do: Process.exit(pid, :kill)
    end

    :ok
  end
end
