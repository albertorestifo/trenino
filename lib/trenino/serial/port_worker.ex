defmodule Trenino.Serial.PortWorker do
  @moduledoc """
  Owns one serial port for one connection attempt: opens it, runs discovery,
  then receives the device's frames and watches that it stays alive.

  One worker runs per port under `Trenino.Serial.PortSupervisor`, so a port
  that is slow to open or a device that floods frames only holds up its own
  process. `Trenino.Serial.Connection` starts and stops workers and keeps the
  port list the rest of the app sees; a worker reports to it:

    * `{:worker_discovering, port, attempt}` (cast) once the port is open,
    * `{:worker_connected, port, attempt, identity}` (call) once identified.
      Frames start flowing only after Connection has recorded the device.

  A worker never comes back from a failure: it exits with
  `{:shutdown, {:failed, status, reason}}`, `status` being where it was
  (`:connecting`, `:discovering` or `:connected`). Connection turns that exit
  into the port's failed state and decides when to retry. The UART process is
  linked, so it always dies with the worker and the port is never left open.

  Received frames are published on `"serial:messages:<port>"` straight from
  here, and writes go straight to the UART (see `Trenino.Serial.Connection.send_message/2`),
  so neither passes through Connection.
  """

  use GenServer, restart: :temporary

  alias Circuits.UART
  alias Trenino.Serial.Discovery
  alias Trenino.Serial.Framing
  alias Trenino.Serial.Protocol.Message

  require Logger

  @registry Trenino.Serial.PortRegistry
  @serial_messages_topic "serial:messages"

  # Firmware sends a heartbeat after 2 s without any other frame, so three
  # missed heartbeats mean the device or its USB link is gone even when the
  # OS reports no error (a hung board, a CH340 whose board browned out).
  @default_liveness_timeout_ms 6_000
  @liveness_check_ms 1_000

  defmodule State do
    @moduledoc false

    @type t :: %__MODULE__{
            port: String.t(),
            usb_ids: {non_neg_integer(), non_neg_integer()} | nil,
            attempt: reference(),
            connection: pid(),
            uart: pid() | nil,
            status: :connecting | :discovering | :connected,
            last_rx_ms: integer() | nil
          }

    @enforce_keys [:port, :attempt, :connection]
    defstruct [:port, :usb_ids, :attempt, :connection, :uart, :last_rx_ms, status: :connecting]
  end

  @doc """
  Starts a worker for `port`. Options: `:port`, `:attempt` (reference),
  `:usb_ids` and `:connection` (pid to report to).
  """
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

  @doc "The UART process of a port's worker, if it has one."
  @spec uart(String.t()) :: pid() | nil
  def uart(port) do
    case Registry.lookup(@registry, port) do
      [{_pid, %{uart: uart}}] when is_pid(uart) -> uart
      _ -> nil
    end
  end

  @doc """
  The UART of a port's worker once its device is connected.
  """
  @spec lookup(String.t()) :: {:connected, pid()} | {:not_connected, atom()} | :none
  def lookup(port) do
    case Registry.lookup(@registry, port) do
      [{_pid, %{status: :connected, uart: uart}}] -> {:connected, uart}
      [{_pid, %{status: status}}] -> {:not_connected, status}
      [] -> :none
    end
  end

  @doc "Topic a port's frames are published on."
  @spec messages_topic(String.t()) :: String.t()
  def messages_topic(port), do: "#{@serial_messages_topic}:#{port}"

  @impl true
  def init(opts) do
    state = %State{
      port: Keyword.fetch!(opts, :port),
      attempt: Keyword.fetch!(opts, :attempt),
      connection: Keyword.fetch!(opts, :connection),
      usb_ids: Keyword.get(opts, :usb_ids)
    }

    # A worker outliving its Connection (a crash skips its terminate/2)
    # would keep the port open with nobody tracking it.
    Process.monitor(state.connection)

    case Registry.register(@registry, state.port, %{status: :connecting, uart: nil}) do
      {:ok, _owner} -> {:ok, state, {:continue, :open}}
      {:error, {:already_registered, _pid}} -> {:stop, {:shutdown, :already_running}}
    end
  end

  @impl true
  def handle_continue(:open, %State{} = state) do
    with {:ok, uart} <- start_uart(),
         state = record_uart(%State{state | uart: uart}),
         :ok <- open(uart, state.port) do
      state = set_status(state, :discovering)
      GenServer.cast(state.connection, {:worker_discovering, state.port, state.attempt})
      {:noreply, state, {:continue, :discover}}
    else
      {:error, reason} -> fail(state, reason)
    end
  end

  def handle_continue(:discover, %State{} = state) do
    case safe_discover(state) do
      {:ok, identity} -> go_active(state, identity)
      {:error, reason} -> fail(state, reason)
    end
  end

  @impl true
  def handle_info({:circuits_uart, port, {:error, reason}}, %State{port: port} = state) do
    Logger.warning("Error on port #{port}: #{inspect(reason)}")
    fail(state, reason)
  end

  def handle_info({:circuits_uart, port, data}, %State{port: port} = state)
      when is_binary(data) do
    publish(state, data)
    {:noreply, %State{state | last_rx_ms: now_ms()}}
  end

  def handle_info(:check_liveness, %State{status: :connected} = state) do
    if now_ms() - state.last_rx_ms >= liveness_timeout_ms() do
      Logger.warning("No data from #{state.port} for #{liveness_timeout_ms()} ms, reconnecting")
      fail(state, :no_heartbeat)
    else
      schedule_liveness_check()
      {:noreply, state}
    end
  end

  def handle_info({:DOWN, _ref, :process, pid, _reason}, %State{connection: pid} = state) do
    {:stop, {:shutdown, :connection_down}, state}
  end

  def handle_info(_message, state), do: {:noreply, state}

  # Opening the port is a call into the UART process; a port program that
  # stops answering makes it exit(:port_timed_out) instead of returning.
  defp start_uart do
    UART.start_link()
  catch
    :exit, reason -> {:error, exit_reason(reason)}
  end

  defp open(uart, port) do
    UART.open(uart, port,
      active: false,
      speed: 115_200,
      framing: {Framing, max_length: Framing.max_frame_bytes()},
      rx_framing_timeout: 1_000
    )
  catch
    :exit, reason -> {:error, exit_reason(reason)}
  end

  defp safe_discover(%State{} = state) do
    Discovery.discover(state.uart, usb_ids: state.usb_ids)
  catch
    :exit, reason -> {:error, exit_reason(reason)}
  end

  # Frames read with the identity response (the resent input state follows it
  # at once) are queued inside the UART, which does not deliver its queue on
  # switching to active mode, so they are read out first. Frames arriving
  # after the last read stay in the OS buffer until the port goes active.
  defp go_active(%State{} = state, identity) do
    # Writes work in passive mode, so the port takes outputs as soon as
    # Connection announces the device (inside confirm_connected).
    with {:ok, pending} <- read_pending(state.uart, []),
         state = set_status(state, :connected),
         :ok <- confirm_connected(state, identity),
         :ok <- configure_active(state.uart) do
      state = %State{state | last_rx_ms: now_ms()}
      Enum.each(pending, &publish(state, &1))
      schedule_liveness_check()
      {:noreply, state}
    else
      :stale -> {:stop, {:shutdown, :stale}, state}
      {:error, reason} -> fail(state, reason)
    end
  end

  # Ends at the first empty read: the UART's queue holds only what one OS read
  # returned, and the device sends a bounded burst after the response.
  defp read_pending(uart, acc) do
    case UART.read(uart, 0) do
      {:ok, <<>>} -> {:ok, Enum.reverse(acc)}
      {:ok, frame} -> read_pending(uart, [frame | acc])
      {:error, reason} -> {:error, reason}
    end
  catch
    :exit, reason -> {:error, exit_reason(reason)}
  end

  # No timeout: Connection can be busy listing ports for several seconds, and
  # the call exits anyway if Connection dies. Connection never calls a worker,
  # and stopping one kills it mid-call (workers do not trap exits).
  defp confirm_connected(%State{} = state, identity) do
    GenServer.call(
      state.connection,
      {:worker_connected, state.port, state.attempt, identity},
      :infinity
    )
  catch
    :exit, reason -> {:error, exit_reason(reason)}
  end

  defp configure_active(uart) do
    UART.configure(uart, active: true)
  catch
    :exit, reason -> {:error, exit_reason(reason)}
  end

  defp publish(%State{port: port}, data) do
    case Message.decode(data) do
      {:ok, message} ->
        Phoenix.PubSub.broadcast(
          Trenino.PubSub,
          messages_topic(port),
          {:serial_message, port, message}
        )

      {:error, reason} ->
        Logger.warning("Failed to decode message from port #{port}: #{inspect(reason)}")
    end
  end

  # The UART is recorded as soon as it exists, so Connection can wait for it
  # to close when it stops the worker.
  defp record_uart(%State{} = state) do
    Registry.update_value(@registry, state.port, &%{&1 | uart: state.uart})
    state
  end

  defp set_status(%State{} = state, status) do
    Registry.update_value(@registry, state.port, &%{&1 | status: status, uart: state.uart})
    %State{state | status: status}
  end

  defp fail(%State{status: status} = state, reason) do
    {:stop, {:shutdown, {:failed, status, reason}}, state}
  end

  defp schedule_liveness_check,
    do: Process.send_after(self(), :check_liveness, @liveness_check_ms)

  defp liveness_timeout_ms do
    Application.get_env(:trenino, :serial_liveness_timeout_ms, @default_liveness_timeout_ms)
  end

  defp now_ms, do: System.monotonic_time(:millisecond)

  defp exit_reason({reason, {GenServer, :call, _args}}), do: reason
  defp exit_reason(reason), do: reason
end
