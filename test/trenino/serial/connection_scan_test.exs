defmodule Trenino.Serial.Connection.ScanTest do
  @moduledoc """
  Tests how quickly the Connection GenServer picks up new ports and retries
  failed ones.
  """

  use Trenino.SerialSafetyCase, async: false

  alias Trenino.Serial.Connection
  alias Trenino.Serial.Connection.DeviceConnection
  alias Trenino.Serial.Discovery
  alias Trenino.Serial.Protocol.IdentityResponse

  @port "/dev/cu.usbserial-A10TEST"

  setup :set_mimic_global

  setup do
    # Scan every 50ms, starting 50ms after Connection starts instead of 1s.
    for key <- [:serial_scan_interval_ms, :serial_initial_scan_delay_ms] do
      previous = Application.get_env(:trenino, key)
      Application.put_env(:trenino, key, 50)

      on_exit(fn ->
        if previous,
          do: Application.put_env(:trenino, key, previous),
          else: Application.delete_env(:trenino, key)
      end)
    end

    test_pid = self()
    # Supervised, so it outlives the Connection (stopped first) and an
    # enumerate running at teardown still finds it.
    ports = start_supervised!({Agent, fn -> %{} end})

    # Signals after reading, so a port plugged in once :enumerated arrives is
    # only seen by a later scan.
    stub(Circuits.UART, :enumerate, fn ->
      listed = Agent.get(ports, & &1)
      send(test_pid, :enumerated)
      listed
    end)

    fake_uart = spawn(fn -> Process.sleep(:infinity) end)
    on_exit(fn -> Process.exit(fake_uart, :kill) end)

    Circuits.UART
    |> stub(:start_link, fn -> {:ok, fake_uart} end)
    |> stub(:open, fn _pid, _port, _opts -> :ok end)
    |> stub(:configure, fn _pid, _opts -> :ok end)
    |> stub(:read, fn _pid, _timeout -> {:ok, <<>>} end)
    |> stub(:close, fn _pid -> :ok end)

    :ok = Connection.subscribe()
    start_supervised!(Connection)

    %{ports: ports}
  end

  defp plug_in(ports, port), do: Agent.update(ports, &Map.put(&1, port, %{}))

  defp await_status(port, status) do
    receive do
      {:devices_updated, devices} ->
        case Enum.find(devices, &(&1.port == port)) do
          %DeviceConnection{status: ^status} = conn -> conn
          _ -> await_status(port, status)
        end
    after
      3_000 -> flunk("#{port} never reached #{inspect(status)}")
    end
  end

  test "connects a port plugged in after startup on the next short scan", %{ports: ports} do
    stub(Discovery, :discover, fn _pid, _opts ->
      {:ok, %IdentityResponse{request_id: 1, version: "3.2.1", config_id: 7}}
    end)

    # Let the first scan run with no ports, then plug the board in.
    assert_receive :enumerated, 1_000
    plugged_at = System.monotonic_time(:millisecond)
    plug_in(ports, @port)

    conn = await_status(@port, :connected)
    elapsed = System.monotonic_time(:millisecond) - plugged_at

    assert conn.device_version == "3.2.1"
    # Used to wait for the next 60s discovery tick.
    assert elapsed < 1_000
  end

  test "keeps counting consecutive failures across retries", %{ports: ports} do
    stub(Discovery, :discover, fn _pid, _opts -> {:error, :no_valid_response} end)
    plug_in(ports, @port)

    first = await_status(@port, :failed)
    assert first.failures == 1
    assert first.error_reason == "No Trenino firmware detected"

    # Expire the backoff instead of waiting 5s for it.
    :sys.replace_state(Connection, fn state ->
      update_in(state.ports[@port].failed_at, &(&1 - DeviceConnection.retry_backoff_ms(first)))
    end)

    second = await_status(@port, :failed)
    assert second.failures == 2
  end

  defp await_gone(port) do
    receive do
      {:devices_updated, devices} ->
        if Enum.any?(devices, &(&1.port == port)), do: await_gone(port), else: :ok
    after
      3_000 -> flunk("#{port} was never dropped")
    end
  end

  defp collect_statuses(port, until_status, acc \\ []) do
    receive do
      {:devices_updated, devices} ->
        case Enum.find(devices, &(&1.port == port)) do
          %DeviceConnection{status: ^until_status} ->
            Enum.reverse([until_status | acc])

          %DeviceConnection{status: status} ->
            collect_statuses(port, until_status, [status | acc])

          nil ->
            collect_statuses(port, until_status, acc)
        end
    after
      3_000 -> flunk("#{port} never reached #{inspect(until_status)}: #{inspect(acc)}")
    end
  end

  test "broadcasts every lifecycle transition of a failing attempt", %{ports: ports} do
    stub(Discovery, :discover, fn _pid, _opts -> {:error, :no_valid_response} end)
    plug_in(ports, @port)

    statuses = collect_statuses(@port, :failed)

    assert Enum.dedup(statuses) == [:connecting, :discovering, :failed]
  end

  test "broadcasts the error of a failed discovery", %{ports: ports} do
    stub(Discovery, :discover, fn _pid, _opts -> {:error, :eio} end)
    plug_in(ports, @port)

    conn = await_status(@port, :failed)
    assert conn.error_reason == "I/O error"
    assert conn.failed_from == :discovering
  end

  test "parks a port that keeps failing the handshake instead of resetting it forever", %{
    ports: ports
  } do
    stub(Discovery, :discover, fn _pid, _opts -> {:error, :no_valid_response} end)
    plug_in(ports, @port)

    for n <- 1..3 do
      failed = await_status(@port, :failed)
      assert failed.failures == n

      if n < 3 do
        assert failed.parked == nil
        expire_backoff(failed)
      else
        assert failed.parked == :not_trenino
      end
    end

    # Never retried while parked, however long ago it failed.
    :sys.replace_state(Connection, fn state ->
      update_in(state.ports[@port].failed_at, &(&1 - 3_600_000))
    end)

    send(Connection, :discover)
    refute_receive {:devices_updated, [%DeviceConnection{status: :connecting}]}, 300

    # A manual scan tries it again.
    Connection.scan()
    assert %DeviceConnection{failures: 0, parked: nil} = await_status(@port, :connecting)
  end

  test "a user disconnect keeps the port disconnected until connect/1", %{ports: ports} do
    stub(Discovery, :discover, fn _pid, _opts ->
      {:ok, %IdentityResponse{request_id: 1, version: "3.7.0", config_id: 7}}
    end)

    plug_in(ports, @port)
    connected = await_status(@port, :connected)
    worker = connected.pid

    Connection.disconnect(@port)
    parked = await_status(@port, :failed)
    assert parked.parked == :user
    refute Process.alive?(worker)

    :sys.replace_state(Connection, fn state ->
      update_in(state.ports[@port].failed_at, &(&1 - 3_600_000))
    end)

    send(Connection, :discover)
    refute_receive {:devices_updated, [%DeviceConnection{status: :connecting}]}, 300

    Connection.connect(@port)
    assert %DeviceConnection{parked: nil} = await_status(@port, :connected)
  end

  test "a worker that dies while connected fails the port with a short backoff", %{
    ports: ports
  } do
    stub(Discovery, :discover, fn _pid, _opts ->
      {:ok, %IdentityResponse{request_id: 1, version: "3.7.0", config_id: 7}}
    end)

    plug_in(ports, @port)
    connected = await_status(@port, :connected)

    Process.exit(connected.pid, :kill)

    failed = await_status(@port, :failed)
    assert failed.error_reason == "Connection lost unexpectedly"
    assert failed.failed_from == :connected
    assert DeviceConnection.retry_backoff_ms(failed) == 1_000
  end

  test "the serial the device reports is kept on the port", %{ports: ports} do
    stub(Discovery, :discover, fn _pid, _opts ->
      {:ok, %IdentityResponse{request_id: 1, version: "3.7.0", config_id: 7, serial: 0xBEEF}}
    end)

    plug_in(ports, @port)
    assert %DeviceConnection{device_serial: 0xBEEF} = await_status(@port, :connected)
  end

  defp expire_backoff(conn) do
    :sys.replace_state(Connection, fn state ->
      update_in(state.ports[@port].failed_at, &(&1 - DeviceConnection.retry_backoff_ms(conn)))
    end)
  end

  test "a stale discovery timeout from an earlier attempt does not kill a new attempt", %{
    ports: ports
  } do
    test_pid = self()

    stub(Discovery, :discover, fn _pid, _opts ->
      send(test_pid, {:discovering, self()})

      receive do
        :release -> {:ok, %IdentityResponse{request_id: 1, version: "1.0.0", config_id: 1}}
      end
    end)

    plug_in(ports, @port)
    assert_receive {:discovering, discover_pid}, 3_000
    await_status(@port, :discovering)

    # The timer and reports of an earlier attempt on the same port arrive now.
    send(Connection, {:discovery_timeout, @port, make_ref()})
    GenServer.cast(Connection, {:worker_discovering, @port, make_ref()})

    assert :stale =
             GenServer.call(
               Connection,
               {:worker_connected, @port, make_ref(), %IdentityResponse{version: "1.0.0"}}
             )

    assert %DeviceConnection{status: :discovering, error_reason: nil} =
             Enum.find(Connection.list_devices(), &(&1.port == @port))

    send(discover_pid, :release)
    assert %DeviceConnection{status: :connected} = await_status(@port, :connected)
  end

  test "an attempt's own discovery timeout fails it with no_valid_response", %{ports: ports} do
    test_pid = self()

    stub(Discovery, :discover, fn _pid, _opts ->
      send(test_pid, {:discovering, self()})
      Process.sleep(:infinity)
    end)

    plug_in(ports, @port)
    assert_receive {:discovering, _}, 3_000
    conn = await_status(@port, :discovering)

    send(Connection, {:discovery_timeout, @port, conn.attempt})

    failed = await_status(@port, :failed)
    assert failed.error_type == :no_valid_response
  end

  test "a failed port that vanished is dropped and a replugged board starts fresh", %{
    ports: ports
  } do
    stub(Discovery, :discover, fn _pid, _opts -> {:error, :no_valid_response} end)
    plug_in(ports, @port)

    assert %DeviceConnection{failures: 1} = await_status(@port, :failed)

    Agent.update(ports, &Map.delete(&1, @port))
    await_gone(@port)
    assert Enum.find(Connection.list_devices(), &(&1.port == @port)) == nil

    # Plugged in again: retried at once with no inherited failures or backoff,
    # although the 5s no_valid_response backoff of the old entry has not elapsed.
    plug_in(ports, @port)
    assert %DeviceConnection{failures: 1} = await_status(@port, :failed)
  end

  test "a failed port that is still enumerated is kept", %{ports: ports} do
    stub(Discovery, :discover, fn _pid, _opts -> {:error, :no_valid_response} end)
    plug_in(ports, @port)
    await_status(@port, :failed)

    send(Connection, :discover)

    assert %DeviceConnection{status: :failed, failures: 1} =
             Enum.find(Connection.list_devices(), &(&1.port == @port))
  end

  describe "ports avrdude needs" do
    setup do
      test_pid = self()

      stub(Circuits.UART, :open, fn _pid, port, _opts ->
        send(test_pid, {:opened, port})
        :ok
      end)

      stub(Discovery, :discover, fn _pid, _opts ->
        {:ok, %IdentityResponse{request_id: 1, version: "3.2.1", config_id: 7}}
      end)

      :ok
    end

    test "never opens an ATmega32U4 bootloader port", %{ports: ports} do
      # Arduino Micro bootloader, as circuits_uart enumerates it on Windows.
      Agent.update(ports, &Map.put(&1, "COM4", %{vendor_id: 0x2341, product_id: 0x0037}))
      # The running sketch on the same board is still connected.
      Agent.update(ports, &Map.put(&1, "COM3", %{vendor_id: 0x2341, product_id: 0x8037}))

      # Both ports are seen by the scan that opens COM3, and by the later
      # ones (every 50ms).
      assert_receive {:opened, "COM3"}, 3_000
      refute_receive {:opened, "COM4"}, 300
    end

    test "opens no new port while an upload runs, and does once it ends", %{ports: ports} do
      assert {:ok, token} = Connection.request_upload_access("COM3")

      # The board re-enumerates under a new port during the upload.
      plug_in(ports, "COM4")
      refute_receive {:opened, "COM4"}, 300

      assert :ok = Connection.release_upload_access("COM3", token)
      assert_receive {:opened, "COM4"}, 1_000
    end
  end
end
