defmodule Trenino.Serial.Connection do
  @moduledoc """
  Finds Trenino devices on serial ports and keeps the list of ports the rest
  of the app sees.

  Each port that is opened gets its own `Trenino.Serial.PortWorker`, which
  owns the UART, runs discovery, publishes the device's frames and watches
  its heartbeat. This server only scans for ports, starts and stops workers,
  turns their exits into the port's failed state with a retry backoff, and
  hands ports to firmware uploads. Nothing it does waits on a device, so a
  slow port never holds up the others.
  """

  use GenServer

  alias Circuits.UART
  alias Trenino.Firmware.BoardDetection
  alias Trenino.Serial.Connection.DeviceConnection
  alias Trenino.Serial.Connection.State
  alias Trenino.Serial.PortWorker
  alias Trenino.Serial.Protocol.IdentityResponse
  alias Trenino.Serial.Protocol.Message

  require Logger

  # Scan for new ports every 2 seconds. Enumerating ports is cheap and only
  # untracked ports (or failed ports due for a retry) are opened, so a board
  # that is plugged in connects within a couple of seconds.
  # Failed ports are retried with a growing backoff (DeviceConnection.retry_backoff_ms/1).
  @default_scan_interval_ms 2_000
  # The first scan waits for the app to settle after startup.
  @default_initial_scan_delay_ms 1_000
  # Failsafe on top of discovery's own limit (at most 3 s settle + 5 x 1 s
  # reads): a worker stuck in a UART call is stopped after this.
  @discovery_timeout_ms 11_000
  # Default GenServer.call timeout for blocking public API calls (ms).
  # Overridable via Application env for tests.
  @default_call_timeout_ms 5_000
  # How long stopping a worker waits for its UART process to exit.
  @uart_close_timeout_ms 2_000
  # The polite close before a worker is stopped; with the wait above, well
  # under the 5 s callers give list_devices.
  @uart_polite_close_ms 1_000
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
  @port_supervisor Trenino.Serial.PortSupervisor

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

  @doc "Trigger an immediate device scan, retrying failed and parked ports at once"
  @spec scan() :: :ok
  def scan do
    GenServer.cast(__MODULE__, :scan)
  end

  @doc """
  Disconnect a device and keep it disconnected until it is unplugged, or
  connected again with `connect/1` or `scan/0`.
  """
  @spec disconnect(String.t()) :: :ok
  def disconnect(port) do
    GenServer.cast(__MODULE__, {:disconnect, port})
  end

  @doc "Connect a port that was disconnected or parked, without waiting for its backoff."
  @spec connect(String.t()) :: :ok
  def connect(port) do
    GenServer.cast(__MODULE__, {:user_connect, port})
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
    Phoenix.PubSub.subscribe(Trenino.PubSub, PortWorker.messages_topic(port))
  end

  @doc """
  Send a message to a device on the specified port.

  The message is encoded here and written straight to the port's UART, so a
  busy connection manager never delays it.
  """
  @spec send_message(String.t(), Message.t()) :: :ok | {:error, term()}
  def send_message(port, message) do
    case PortWorker.lookup(port) do
      {:connected, uart} -> encode_and_write(uart, message)
      {:not_connected, status} -> {:error, {:not_connected, status}}
      :none -> {:error, :unknown_port}
    end
  end

  defp encode_and_write(uart, message) do
    case message.__struct__.encode(message) do
      {:ok, encoded} -> safe_write(uart, encoded)
      {:error, reason} -> {:error, {:encode_failed, reason}}
    end
  end

  @doc """
  Request exclusive access to a port for firmware upload.

  Stops any worker on the port (closing its UART) and marks the port as
  uploading. Returns a token that must be used to release the port.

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
    # Workers of a previous Connection (it crashed) would keep their ports
    # registered and open, so new workers could not start on them.
    for {_, pid, _, _} <- DynamicSupervisor.which_children(@port_supervisor), is_pid(pid) do
      DynamicSupervisor.terminate_child(@port_supervisor, pid)
    end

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

  # The worker has identified its device. It starts passing frames only once
  # this reply says the port is still its own.
  @impl true
  def handle_call(
        {:worker_connected, port, attempt, %IdentityResponse{} = identity},
        _from,
        state
      ) do
    case State.get(state, port) do
      %DeviceConnection{status: :discovering, attempt: ^attempt} = conn ->
        Logger.info("Discovered device #{inspect(identity)} on port #{port}")
        updated_state = State.put(state, DeviceConnection.mark_connected(conn, identity))
        broadcast_update(updated_state)
        {:reply, :ok, updated_state}

      _ ->
        {:reply, :stale, state}
    end
  end

  @impl true
  def handle_cast(:scan, state) do
    # Clear failed and parked ports so a manual scan bypasses backoff
    updated_state = state |> clear_failed_ports() |> discover_new_ports()
    broadcast_scan_complete()
    {:noreply, updated_state}
  end

  @impl true
  def handle_cast({:connect, port}, state), do: handle_cast({:connect, port, nil}, state)

  def handle_cast({:connect, port, usb_ids}, state) do
    # Double-check we should still connect (state may have changed)
    if should_connect?(port, state) do
      {:noreply, start_worker(state, port, usb_ids)}
    else
      {:noreply, state}
    end
  end

  @impl true
  def handle_cast({:user_connect, port}, state) do
    case State.get(state, port) do
      # Forgotten, so the scan opens it as a new port: no backoff, unparked.
      %DeviceConnection{status: :failed} ->
        new_state = state |> State.delete(port) |> discover_new_ports()
        # A new worker broadcasts on its own, but none starts during an upload
        # or for a port that is gone, and the list must not keep the old entry.
        broadcast_update(new_state)
        {:noreply, new_state}

      _ ->
        {:noreply, state}
    end
  end

  @impl true
  def handle_cast({:worker_discovering, port, attempt}, state) do
    case State.get(state, port) do
      %DeviceConnection{status: :connecting, attempt: ^attempt} = conn ->
        Logger.info("Opened port #{port}")
        updated_state = State.put(state, DeviceConnection.mark_discovering(conn))
        broadcast_update(updated_state)

        Process.send_after(self(), {:discovery_timeout, port, attempt}, @discovery_timeout_ms)

        {:noreply, updated_state}

      _ ->
        {:noreply, state}
    end
  end

  @impl true
  def handle_cast({:disconnect, port}, state) do
    case State.get(state, port) do
      nil ->
        {:noreply, state}

      # avrdude owns the port until the upload releases it; dropping it here
      # would let discovery reopen it mid-flash.
      %DeviceConnection{status: :uploading} ->
        {:noreply, state}

      %DeviceConnection{status: :failed} = conn ->
        updated_state = State.put(state, DeviceConnection.park(conn, :user))
        broadcast_update(updated_state)
        {:noreply, updated_state}

      %DeviceConnection{} = conn ->
        state = stop_worker(state, port)

        failed =
          conn
          |> DeviceConnection.mark_disconnecting()
          |> DeviceConnection.mark_failed()
          |> DeviceConnection.park(:user)

        updated_state = State.put(state, failed)
        broadcast_update(updated_state)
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
  def handle_info({:DOWN, ref, :process, pid, reason}, state) do
    cond do
      port = upload_owner_port(state, ref) ->
        Logger.warning("Upload owner for port #{port} exited (#{inspect(reason)}), releasing it")
        {:noreply, release_upload(state, port)}

      Map.has_key?(state.workers, pid) ->
        {:noreply, handle_worker_down(state, pid, reason)}

      true ->
        {:noreply, state}
    end
  end

  @impl true
  def handle_info({:discovery_timeout, port, attempt}, state) do
    case State.get(state, port) do
      %DeviceConnection{status: :discovering, attempt: ^attempt} = conn ->
        Logger.warning("Discovery timeout for port #{port}")

        updated_state =
          state
          |> stop_worker(port)
          |> State.put(fail(conn, :no_valid_response))

        broadcast_update(updated_state)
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

  # Workers

  defp start_worker(%State{} = state, port, usb_ids) do
    # Keep the failure count of a previous failed attempt so the retry
    # backoff keeps growing.
    conn =
      port
      |> DeviceConnection.new(nil, State.get(state, port))
      |> DeviceConnection.put_usb_ids(usb_ids)

    spec =
      {PortWorker, port: port, attempt: conn.attempt, usb_ids: usb_ids, connection: self()}

    case DynamicSupervisor.start_child(@port_supervisor, spec) do
      {:ok, pid} ->
        Process.monitor(pid)
        conn = %DeviceConnection{conn | pid: pid}

        updated_state = %State{
          State.put(state, conn)
          | workers: Map.put(state.workers, pid, port)
        }

        # Show "Connecting" right away: opening the port can take a moment and a
        # retried port would otherwise keep showing "Failed" until the handshake ends.
        broadcast_update(updated_state)
        updated_state

      {:error, reason} ->
        Logger.error("Failed to start a worker for port #{port}: #{inspect(reason)}")
        updated_state = State.put(state, fail(conn, reason))
        broadcast_update(updated_state)
        updated_state
    end
  end

  # Stops a port's worker and waits for it and for its UART (linked, so it
  # dies with the worker), so the port is closed when this returns and
  # avrdude can open it. Its :DOWN is flushed, the caller sets the port's new
  # state.
  defp stop_worker(%State{} = state, port) do
    case Enum.find(state.workers, fn {_pid, worker_port} -> worker_port == port end) do
      {pid, _port} ->
        uart = PortWorker.uart(port)
        uart_ref = if is_pid(uart), do: Process.monitor(uart)
        # Close first: the port helper closes the device before it replies,
        # while a killed UART leaves it open until the helper notices, and an
        # uploader opening the port right after (Windows) would be refused.
        # Only a connected UART is idle; one mid-discovery may be stuck in a
        # call, and the kill below closes it as before.
        if match?({:connected, _}, PortWorker.lookup(port)), do: close_uart(uart)
        _ = DynamicSupervisor.terminate_child(@port_supervisor, pid)
        flush_down(pid)
        await_uart_down(uart_ref)
        %State{state | workers: Map.delete(state.workers, pid)}

      nil ->
        state
    end
  end

  # Bounded: a close waits behind writes queued to a device that stopped
  # reading, and Connection must keep answering. On timeout the kill that
  # follows closes the port as before.
  defp close_uart(uart) when is_pid(uart) do
    {closer, ref} = spawn_monitor(fn -> UART.close(uart) end)

    receive do
      {:DOWN, ^ref, :process, ^closer, _reason} -> :ok
    after
      @uart_polite_close_ms ->
        Process.exit(closer, :kill)
        Process.demonitor(ref, [:flush])
        :ok
    end
  end

  defp close_uart(_uart), do: :ok

  defp await_uart_down(ref) when is_reference(ref) do
    receive do
      {:DOWN, ^ref, :process, _pid, _reason} -> :ok
    after
      @uart_close_timeout_ms ->
        Process.demonitor(ref, [:flush])
        Logger.warning("A serial port's UART did not stop in time")
    end
  end

  defp await_uart_down(_ref), do: :ok

  defp flush_down(pid) do
    receive do
      {:DOWN, _ref, :process, ^pid, _reason} -> :ok
    after
      0 -> :ok
    end
  end

  defp handle_worker_down(%State{} = state, pid, reason) do
    {port, workers} = Map.pop(state.workers, pid)
    state = %State{state | workers: workers}

    case State.get(state, port) do
      %DeviceConnection{pid: ^pid, status: status} = conn
      when status in [:connecting, :discovering, :connected] ->
        updated_state = State.put(state, fail(conn, worker_failure(reason, status)))
        broadcast_update(updated_state)
        updated_state

      _ ->
        # Stopped on purpose (upload, disconnect, timeout) or superseded.
        state
    end
  end

  defp worker_failure({:shutdown, {:failed, _status, reason}}, _status_now), do: reason

  defp worker_failure(reason, :connected) do
    if reason != :normal, do: Logger.warning("Serial port worker died: #{inspect(reason)}")
    "Connection lost unexpectedly"
  end

  defp worker_failure(reason, _status), do: exit_reason(reason)

  defp fail(%DeviceConnection{} = conn, reason) do
    conn
    |> DeviceConnection.set_error_reason(reason)
    |> DeviceConnection.mark_disconnecting()
    |> DeviceConnection.mark_failed()
  end

  # Uploads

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

  # Stops any worker on the port, marks it :uploading and monitors the owner,
  # so the port is released if the owner exits without releasing it.
  defp grant_upload_access(state, port, owner, request_ref) do
    state = stop_worker(state, port)

    conn =
      case State.get(state, port) do
        %DeviceConnection{} = conn -> conn
        # Port not tracked - create a temporary entry for upload
        nil -> %DeviceConnection{port: port, status: :available}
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

  defp safe_write(uart, encoded) do
    UART.write(uart, encoded)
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
  # name starts with no failures (and unparked) instead of inheriting the old
  # backoff. Only :failed entries are dropped; ports that are uploading,
  # connecting or connected are managed by their own flows.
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
        # Failed, not parked, and backoff expired: should retry
        conn -> DeviceConnection.should_retry?(conn)
      end
  end

  defp clear_failed_ports(%State{ports: ports} = state) do
    failed_ports =
      ports
      |> Enum.filter(fn {_port, conn} -> conn.status == :failed end)
      |> Enum.map(fn {port, _conn} -> port end)

    Enum.reduce(failed_ports, state, &State.delete(&2, &1))
  end
end
