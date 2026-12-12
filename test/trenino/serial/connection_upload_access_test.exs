defmodule Trenino.Serial.Connection.UploadAccessTest do
  @moduledoc """
  Upload access and cleanup races in Connection:

    * a request_upload_access call that times out on the client side must
      not leave the port :uploading with a token nobody holds
    * the owner of an upload token dying releases the port
    * a disconnect broadcasts once
    * upload access right after a disconnect works
  """

  use Trenino.SerialSafetyCase, async: false

  import ExUnit.CaptureLog

  alias Trenino.Serial.Connection
  alias Trenino.Serial.Connection.DeviceConnection
  alias Trenino.Serial.Protocol.IdentityResponse

  # Stands in for the Circuits.UART GenServer.
  defmodule FakeUart do
    use GenServer

    def init(:ok), do: {:ok, nil}
    def handle_call(_request, _from, state), do: {:reply, :ok, state}
  end

  setup :set_mimic_global

  setup do
    previous = Application.get_env(:trenino, :serial_scan_interval_ms)
    # Scans are driven by hand with send/2.
    Application.put_env(:trenino, :serial_scan_interval_ms, 3_600_000)

    on_exit(fn ->
      if previous,
        do: Application.put_env(:trenino, :serial_scan_interval_ms, previous),
        else: Application.delete_env(:trenino, :serial_scan_interval_ms)
    end)

    :ok
  end

  defp start_connection do
    pid = start_supervised!(Connection)
    Connection.subscribe()
    pid
  end

  defp stub_uart(close_fun) do
    test_pid = self()

    Circuits.UART
    |> stub(:start_link, fn ->
      {:ok, pid} = GenServer.start_link(FakeUart, :ok)
      send(test_pid, {:uart_started, pid})
      {:ok, pid}
    end)
    |> stub(:open, fn pid, _port, _opts -> GenServer.call(pid, :open) end)
    |> stub(:configure, fn _pid, _opts -> :ok end)
    |> stub(:read, fn _pid, _timeout -> {:ok, <<>>} end)
    |> stub(:close, close_fun)

    stub(Trenino.Serial.Discovery, :discover, fn _pid, _opts ->
      {:ok, %IdentityResponse{request_id: 1, version: "1.0.0", config_id: 1}}
    end)
  end

  defp connect(port) do
    GenServer.cast(Connection, {:connect, port})
    assert_receive {:uart_started, uart_pid}, 1_000
    await_status(port, :connected)
    uart_pid
  end

  defp await_status(port, status) do
    assert_receive {:devices_updated, devices}, 1_000

    case Enum.find(devices, &(&1.port == port)) do
      %DeviceConnection{status: ^status} = conn -> conn
      _ -> await_status(port, status)
    end
  end

  defp flush_device_updates(count \\ 0) do
    receive do
      {:devices_updated, _} -> flush_device_updates(count + 1)
    after
      0 -> count
    end
  end

  describe "request_upload_access/1" do
    test "a request that times out on the client does not leave the port reserved" do
      test_pid = self()
      {:ok, calls} = Agent.start_link(fn -> 0 end)

      # The first enumerate blocks Connection until the test lets it go,
      # like a circuits_uart helper that hangs for its 5s timeout.
      stub(Circuits.UART, :enumerate, fn ->
        if Agent.get_and_update(calls, &{&1, &1 + 1}) == 0 do
          send(test_pid, {:enumerating, self()})

          receive do
            :continue -> %{}
          end
        else
          %{}
        end
      end)

      pid = start_connection()
      send(pid, :discover)
      # Enumeration runs in a task that Connection waits on.
      assert_receive {:enumerating, enumerator}, 1_000

      # config/test.exs sets the call timeout to 500ms.
      assert {:error, :timeout} = Connection.request_upload_access("COM9")

      send(enumerator, :continue)

      assert {:ok, token} = Connection.request_upload_access("COM9")
      assert :ok = Connection.release_upload_access("COM9", token)
    end

    test "the port is released when the token owner exits" do
      start_connection()
      test_pid = self()

      owner =
        spawn(fn ->
          send(test_pid, {:requested, Connection.request_upload_access("COM9")})
        end)

      owner_ref = Process.monitor(owner)
      assert_receive {:requested, {:ok, _token}}, 1_000
      assert_receive {:DOWN, ^owner_ref, :process, ^owner, _}, 1_000

      capture_log(fn ->
        assert {:ok, token} = Connection.request_upload_access("COM9")
        assert :ok = Connection.release_upload_access("COM9", token)
      end)
    end

    test "releasing the port stops monitoring the token owner" do
      pid = start_connection()

      {:monitors, before} = Process.info(pid, :monitors)
      assert {:ok, token} = Connection.request_upload_access("COM9")
      assert {:monitors, [_ | _] = during} = Process.info(pid, :monitors)
      assert {:process, self()} in during

      assert :ok = Connection.release_upload_access("COM9", token)
      assert {:monitors, ^before} = Process.info(pid, :monitors)
    end

    test "grants several ports at once, but each port only once" do
      start_connection()

      assert {:ok, token_a} = Connection.request_upload_access("COM8")
      assert {:ok, token_b} = Connection.request_upload_access("COM9")
      assert {:error, :upload_in_progress} = Connection.request_upload_access("COM9")

      assert :ok = Connection.release_upload_access("COM8", token_a)
      # Releasing one port leaves the other reserved for its owner.
      assert {:error, :upload_in_progress} = Connection.request_upload_access("COM9")
      assert :ok = Connection.release_upload_access("COM9", token_b)
    end

    test "a disconnect during the upload leaves the port reserved" do
      start_connection()

      assert {:ok, token} = Connection.request_upload_access("COM9")
      Connection.disconnect("COM9")
      # Casts are handled in order, so this call sees the disconnect.
      assert {:error, :upload_in_progress} = Connection.request_upload_access("COM9")
      assert :ok = Connection.release_upload_access("COM9", token)
    end

    test "an owner exiting releases only its own port" do
      start_connection()
      test_pid = self()

      owner =
        spawn(fn ->
          send(test_pid, {:requested, Connection.request_upload_access("COM8")})
        end)

      owner_ref = Process.monitor(owner)
      assert {:ok, token_b} = Connection.request_upload_access("COM9")
      assert_receive {:requested, {:ok, _token}}, 1_000
      assert_receive {:DOWN, ^owner_ref, :process, ^owner, _}, 1_000

      capture_log(fn ->
        assert {:ok, token_a} = Connection.request_upload_access("COM8")
        assert :ok = Connection.release_upload_access("COM8", token_a)
      end)

      assert {:error, :upload_in_progress} = Connection.request_upload_access("COM9")
      assert :ok = Connection.release_upload_access("COM9", token_b)
    end
  end

  describe "disconnect" do
    test "broadcasts the disconnected port once" do
      stub(Circuits.UART, :enumerate, fn -> %{} end)
      stub_uart(fn uart -> GenServer.call(uart, :close) end)

      start_connection()
      port = "COM4"
      uart = connect(port)
      flush_device_updates()

      Connection.disconnect(port)

      # Sync: the disconnect has been handled.
      assert %DeviceConnection{status: :failed, parked: :user} =
               Enum.find(Connection.list_devices(), &(&1.port == port))

      refute Process.alive?(uart)
      assert flush_device_updates() == 1
    end

    test "upload access closes a connected port before it is granted" do
      stub(Circuits.UART, :enumerate, fn -> %{} end)
      test_pid = self()

      stub_uart(fn uart ->
        send(test_pid, {:closed, uart})
        GenServer.call(uart, :close)
      end)

      start_connection()
      port = "COM4"
      uart = connect(port)

      assert {:ok, token} = Connection.request_upload_access(port)
      assert_received {:closed, ^uart}
      refute Process.alive?(uart)
      assert :ok = Connection.release_upload_access(port, token)
    end

    test "upload access right after a disconnect keeps the port reserved" do
      stub(Circuits.UART, :enumerate, fn -> %{} end)
      stub_uart(fn uart -> GenServer.call(uart, :close) end)

      conn_pid = start_connection()
      conn_ref = Process.monitor(conn_pid)
      port = "COM4"
      connect(port)

      Connection.disconnect(port)
      assert {:ok, token} = Connection.request_upload_access(port)

      assert %DeviceConnection{status: :uploading} =
               Enum.find(Connection.list_devices(), &(&1.port == port))

      refute_received {:DOWN, ^conn_ref, :process, ^conn_pid, _}
      assert :ok = Connection.release_upload_access(port, token)
    end
  end
end
