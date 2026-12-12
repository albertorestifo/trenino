defmodule Trenino.Serial.PortWorkerTest do
  @moduledoc """
  The per-port worker on its own, with this test process standing in for
  Connection: opening, discovery, frames read with the identity response,
  the heartbeat watchdog and UART errors.
  """

  use Trenino.SerialSafetyCase, async: false

  alias Trenino.Serial.Connection
  alias Trenino.Serial.PortWorker
  alias Trenino.Serial.Protocol.{Heartbeat, IdentityResponse, InputValue}

  @identity %IdentityResponse{request_id: 1, version: "3.7.0", config_id: 5, serial: 77}

  setup :set_mimic_global

  setup do
    test_pid = self()
    fake_uart = spawn(fn -> Process.sleep(:infinity) end)
    on_exit(fn -> Process.exit(fake_uart, :kill) end)

    Circuits.UART
    |> stub(:start_link, fn -> {:ok, fake_uart} end)
    |> stub(:open, fn _pid, _port, _opts -> :ok end)
    |> stub(:configure, fn _pid, opts ->
      send(test_pid, {:configured, opts})
      :ok
    end)
    |> stub(:read, fn _pid, 0 -> {:ok, <<>>} end)

    stub(Trenino.Serial.Discovery, :discover, fn _pid, _opts -> {:ok, @identity} end)

    previous = Application.get_env(:trenino, :serial_liveness_timeout_ms)

    on_exit(fn ->
      if previous,
        do: Application.put_env(:trenino, :serial_liveness_timeout_ms, previous),
        else: Application.delete_env(:trenino, :serial_liveness_timeout_ms)
    end)

    %{uart: fake_uart, port: "COM#{System.unique_integer([:positive])}"}
  end

  # Starts a worker reporting to this process and answers its :worker_connected call.
  defp start_worker(port, reply \\ :ok) do
    attempt = make_ref()

    {:ok, pid} =
      start_supervised(
        {PortWorker, port: port, attempt: attempt, usb_ids: nil, connection: self()}
      )

    ref = Process.monitor(pid)
    assert_receive {:"$gen_cast", {:worker_discovering, ^port, ^attempt}}, 1_000
    assert_receive {:"$gen_call", from, {:worker_connected, ^port, ^attempt, identity}}, 1_000
    GenServer.reply(from, reply)
    {pid, ref, identity}
  end

  defp frame(message) do
    {:ok, data} = message.__struct__.encode(message)
    data
  end

  test "goes active only after Connection confirmed the device", %{port: port, uart: uart} do
    Connection.subscribe_messages(port)
    {pid, _ref, identity} = start_worker(port)

    assert identity == @identity
    assert_receive {:configured, [active: true]}, 1_000
    # Sync: the worker has finished going active.
    :sys.get_state(pid)
    assert PortWorker.lookup(port) == {:connected, uart}

    send(pid, {:circuits_uart, port, frame(%InputValue{pin: 3, value: 512})})
    assert_receive {:serial_message, ^port, %InputValue{pin: 3, value: 512}}, 1_000
  end

  test "publishes the frames read along with the identity response", %{port: port} do
    {:ok, queue} =
      Agent.start_link(fn -> [frame(%InputValue{pin: 7, value: 1}), frame(%Heartbeat{})] end)

    stub(Circuits.UART, :read, fn _pid, 0 ->
      Agent.get_and_update(queue, fn
        [next | rest] -> {{:ok, next}, rest}
        [] -> {{:ok, <<>>}, []}
      end)
    end)

    Connection.subscribe_messages(port)
    start_worker(port)

    assert_receive {:serial_message, ^port, %InputValue{pin: 7, value: 1}}, 1_000
    assert_receive {:serial_message, ^port, %Heartbeat{}}, 1_000
  end

  test "stops without going active when Connection says the attempt is stale", %{port: port} do
    {pid, ref, _identity} = start_worker(port, :stale)

    assert_receive {:DOWN, ^ref, :process, ^pid, {:shutdown, :stale}}, 1_000
    refute_received {:configured, [active: true]}
  end

  test "fails with :no_heartbeat when the device goes silent", %{port: port} do
    Application.put_env(:trenino, :serial_liveness_timeout_ms, 1_500)
    {pid, ref, _identity} = start_worker(port)

    # Frames keep it alive.
    for _ <- 1..3 do
      Process.sleep(500)
      send(pid, {:circuits_uart, port, frame(%Heartbeat{})})
    end

    refute_received {:DOWN, ^ref, :process, ^pid, _}

    assert_receive {:DOWN, ^ref, :process, ^pid,
                    {:shutdown, {:failed, :connected, :no_heartbeat}}},
                   4_000
  end

  test "fails with the UART's error", %{port: port} do
    {pid, ref, _identity} = start_worker(port)

    send(pid, {:circuits_uart, port, {:error, :eio}})

    assert_receive {:DOWN, ^ref, :process, ^pid, {:shutdown, {:failed, :connected, :eio}}}, 1_000
  end

  test "fails while connecting when the port cannot be opened", %{port: port} do
    stub(Circuits.UART, :open, fn _pid, _port, _opts -> {:error, :ebusy} end)

    {:ok, pid} =
      start_supervised(
        {PortWorker, port: port, attempt: make_ref(), usb_ids: nil, connection: self()}
      )

    ref = Process.monitor(pid)

    assert_receive {:DOWN, ^ref, :process, ^pid, {:shutdown, {:failed, :connecting, :ebusy}}},
                   1_000
  end

  test "stops when its Connection goes away", %{port: port} do
    test_pid = self()

    # A stand-in Connection that confirms the device, then can be killed.
    connection =
      spawn(fn ->
        receive do
          {:"$gen_call", from, {:worker_connected, _port, _attempt, _identity}} ->
            GenServer.reply(from, :ok)
            send(test_pid, :confirmed)
            Process.sleep(:infinity)
        end
      end)

    {:ok, pid} =
      start_supervised(
        {PortWorker, port: port, attempt: make_ref(), usb_ids: nil, connection: connection}
      )

    ref = Process.monitor(pid)
    assert_receive :confirmed, 1_000

    Process.exit(connection, :kill)
    assert_receive {:DOWN, ^ref, :process, ^pid, {:shutdown, :connection_down}}, 1_000
  end
end
