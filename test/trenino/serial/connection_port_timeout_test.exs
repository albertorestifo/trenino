defmodule Trenino.Serial.Connection.PortTimeoutTest do
  @moduledoc """
  A port that times out or blocks while opening or during discovery must
  neither crash Connection nor hold it up: each port has its own worker.
  """

  use Trenino.SerialSafetyCase, async: false

  alias Trenino.Serial.Connection
  alias Trenino.Serial.Connection.DeviceConnection
  alias Trenino.Serial.Protocol.IdentityResponse

  setup :set_mimic_global

  setup do
    # Prevent automatic discovery from interfering with our test
    stub(Circuits.UART, :enumerate, fn -> %{} end)

    fake_pid = spawn(fn -> Process.sleep(:infinity) end)
    on_exit(fn -> Process.exit(fake_pid, :kill) end)

    Circuits.UART
    |> stub(:start_link, fn -> {:ok, fake_pid} end)
    |> stub(:configure, fn _pid, _opts -> :ok end)
    |> stub(:read, fn _pid, _timeout -> {:ok, <<>>} end)

    Connection.subscribe()
    conn_pid = start_supervised!(Connection)

    %{conn_pid: conn_pid}
  end

  defp await_status(port, statuses) do
    receive do
      {:devices_updated, devices} ->
        case Enum.find(devices, &(&1.port == port)) do
          %DeviceConnection{status: status} = conn ->
            if status in statuses, do: conn, else: await_status(port, statuses)

          nil ->
            await_status(port, statuses)
        end
    after
      3_000 -> flunk("#{port} never reached #{inspect(statuses)}")
    end
  end

  test "UART.open exiting with :port_timed_out fails the port and Connection survives", %{
    conn_pid: conn_pid
  } do
    stub(Circuits.UART, :open, fn _pid, _port, _opts -> exit(:port_timed_out) end)

    GenServer.cast(Connection, {:connect, "/dev/tty.timeout-test"})

    failed = await_status("/dev/tty.timeout-test", [:failed])

    assert {failed.error_type, failed.failed_from} == {:port_timed_out, :connecting},
           inspect(failed)

    assert Process.alive?(conn_pid)
  end

  test "Discovery.discover exiting with :port_timed_out fails the port and Connection survives",
       %{conn_pid: conn_pid} do
    stub(Circuits.UART, :open, fn _pid, _port, _opts -> :ok end)
    stub(Trenino.Serial.Discovery, :discover, fn _pid, _opts -> exit(:port_timed_out) end)

    GenServer.cast(Connection, {:connect, "/dev/tty.discover-timeout-test"})

    failed = await_status("/dev/tty.discover-timeout-test", [:failed])
    assert failed.error_type == :port_timed_out
    assert failed.failed_from == :discovering
    assert Process.alive?(conn_pid)
  end

  test "Connection answers at once while a port's open blocks, and other ports connect" do
    test_pid = self()

    stub(Circuits.UART, :open, fn _pid, port, _opts ->
      if port == "COM1" do
        send(test_pid, {:open_blocked, self()})
        receive do: (:release_open -> {:error, :eio})
      else
        :ok
      end
    end)

    stub(Trenino.Serial.Discovery, :discover, fn _pid, _opts ->
      {:ok, %IdentityResponse{request_id: 1, version: "3.7.0", config_id: 3}}
    end)

    GenServer.cast(Connection, {:connect, "COM1"})
    assert_receive {:open_blocked, blocked}, 1_000

    t0 = System.monotonic_time(:millisecond)
    devices = Connection.list_devices()
    assert System.monotonic_time(:millisecond) - t0 < 200
    assert [%DeviceConnection{port: "COM1", status: :connecting}] = devices

    GenServer.cast(Connection, {:connect, "COM2"})
    assert %DeviceConnection{status: :connected} = await_status("COM2", [:connected])

    send(blocked, :release_open)
    assert %DeviceConnection{error_type: :eio} = await_status("COM1", [:failed])
  end

  test "a disconnect while discovery runs stops the worker and its result is never used", %{
    conn_pid: conn_pid
  } do
    test_pid = self()
    stub(Circuits.UART, :open, fn _pid, _port, _opts -> :ok end)

    stub(Trenino.Serial.Discovery, :discover, fn _pid, _opts ->
      send(test_pid, {:discovery_running, self()})

      receive do
        :continue -> {:ok, %IdentityResponse{request_id: 1, version: "1.0.0", config_id: 0}}
      end
    end)

    port = "/dev/tty.stale-result-test"
    GenServer.cast(Connection, {:connect, port})

    assert_receive {:discovery_running, worker}, 2_000
    worker_ref = Process.monitor(worker)
    Connection.disconnect(port)

    assert_receive {:DOWN, ^worker_ref, :process, ^worker, _}, 1_000
    assert %DeviceConnection{status: :failed, parked: :user} = await_status(port, [:failed])
    assert Process.alive?(conn_pid)
  end
end
