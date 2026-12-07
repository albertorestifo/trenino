defmodule Trenino.Simulator.ConnectionBackendTest do
  @moduledoc """
  `Simulator.Connection` with the backend chosen in settings, using a stub
  backend in place of SimRail.
  """

  use Trenino.SerialSafetyCase, async: false

  alias Trenino.Settings
  alias Trenino.Simulator.Connection
  alias Trenino.Simulator.ConnectionState

  defmodule StubBackend do
    @moduledoc false
    @behaviour Trenino.Simulator.Backend

    # Replies come from the test process, which also receives every call.
    defp test_pid, do: Application.fetch_env!(:trenino, :stub_backend_test_pid)

    defp reply(key, default) do
      :trenino |> Application.get_env(:stub_backend_replies, %{}) |> Map.get(key, default)
    end

    @impl true
    def id, do: :simrail

    @impl true
    def capabilities, do: [:push_values, :control_catalog, :vehicle_events]

    @impl true
    def connect(config) do
      send(test_pid(), {:backend_connect, config})
      reply(:connect, {:ok, {:stub_handle, make_ref()}})
    end

    @impl true
    def check(handle) do
      send(test_pid(), {:backend_check, handle})

      # A function reply runs in the calling (task) process, so a test can
      # hold a check open.
      case reply(:check, {:ok, %{"bridge" => "0.2.0"}}) do
        fun when is_function(fun, 0) -> fun.()
        result -> result
      end
    end

    @impl true
    def disconnect(handle) do
      send(test_pid(), {:backend_disconnect, handle})
      :ok
    end

    @impl true
    def get(_handle, _path), do: {:error, :not_implemented}

    @impl true
    def read(_handle, _paths), do: {:ok, %{}}

    @impl true
    def set(_handle, _path, _value), do: :ok

    # The app-wide Train.Detection reacts to this test's "connected" broadcasts
    # and polls vehicle_id/0. Reporting a vehicle would make it look the train
    # up from its own process, outside this test's DB sandbox, and crash it.
    @impl true
    def vehicle_id(_handle), do: {:error, :not_in_train}
  end

  setup :set_mimic_global
  setup :verify_on_exit!

  setup do
    previous_backends = Application.get_env(:trenino, :simulator_backends)
    Application.put_env(:trenino, :simulator_backends, %{simrail: StubBackend})
    Application.put_env(:trenino, :stub_backend_test_pid, self())
    Application.put_env(:trenino, :stub_backend_replies, %{})

    on_exit(fn ->
      restore_env(:simulator_backends, previous_backends)
      Application.delete_env(:trenino, :stub_backend_test_pid)
      Application.delete_env(:trenino, :stub_backend_replies)
    end)

    stub(Settings, :simulator, fn -> :simrail end)
    stub(Settings, :simrail_url, fn -> "http://127.0.0.1:31275" end)
    stub(Settings, :simrail_token, fn -> nil end)

    Connection.subscribe()
    :ok
  end

  defp restore_env(key, nil), do: Application.delete_env(:trenino, key)
  defp restore_env(key, value), do: Application.put_env(:trenino, key, value)

  defp put_reply(key, value) do
    replies = Application.get_env(:trenino, :stub_backend_replies, %{})
    Application.put_env(:trenino, :stub_backend_replies, Map.put(replies, key, value))
  end

  # Health checks run off the GenServer: poll until the status matches.
  defp await_status(fun, attempts \\ 100) do
    status = Connection.get_status()

    cond do
      fun.(status) ->
        status

      attempts == 0 ->
        flunk("status never matched, last: #{inspect(status)}")

      true ->
        Process.sleep(10)
        await_status(fun, attempts - 1)
    end
  end

  defp start_connected do
    start_supervised!({Connection, []})
    assert_receive {:backend_connect, _config}
    assert_receive {:simulator_status_changed, %ConnectionState{status: :connected}}, 1_000
    assert_receive {:backend_check, handle}
    handle
  end

  test "connects through the chosen backend" do
    handle = start_connected()

    state = Connection.get_status()
    assert state.backend == StubBackend
    assert state.client == handle
    assert state.info == %{"bridge" => "0.2.0"}
  end

  test "passes the stored SimRail URL and token" do
    stub(Settings, :simrail_token, fn -> "bridge-token" end)
    stub(Settings, :simrail_url, fn -> "http://192.168.1.20:31275" end)
    start_supervised!({Connection, []})

    assert_receive {:backend_connect,
                    %{url: "http://192.168.1.20:31275", api_key: "bridge-token"}}
  end

  test "the default config reaches connect/1" do
    start_supervised!({Connection, []})
    assert_receive {:backend_connect, %{url: "http://127.0.0.1:31275", api_key: nil}}
  end

  test "needs configuration only when the SimRail URL is missing" do
    stub(Settings, :simrail_url, fn -> "  " end)
    start_supervised!({Connection, []})

    assert_receive {:simulator_status_changed, %ConnectionState{status: :needs_config}}, 1_000
    refute_received {:backend_connect, _}
  end

  test "a rejected token is reported as an invalid key" do
    put_reply(:check, {:error, :unauthorized})
    start_supervised!({Connection, []})

    assert_receive {:simulator_status_changed,
                    %ConnectionState{status: :error, last_error: :invalid_key}},
                   1_000
  end

  test "an unreachable bridge is a connection failure" do
    put_reply(:check, {:error, :econnrefused})
    start_supervised!({Connection, []})

    assert_receive {:simulator_status_changed,
                    %ConnectionState{status: :error, last_error: :connection_failed}},
                   1_000
  end

  test "health checks use check/1 and tolerate transient failures" do
    handle = start_connected()

    put_reply(:check, {:error, :timeout})
    send(Process.whereis(Connection), :health_check)
    assert_receive {:backend_check, ^handle}

    assert %ConnectionState{status: :connected, health_failures: 1} =
             await_status(&(&1.health_failures == 1))

    put_reply(:check, {:ok, %{"bridge" => "0.2.0"}})
    send(Process.whereis(Connection), :health_check)
    assert_receive {:backend_check, ^handle}

    assert %ConnectionState{status: :connected, health_failures: 0} =
             await_status(&(&1.health_failures == 0))
  end

  test "disconnect releases the handle" do
    handle = start_connected()

    Connection.disconnect()

    assert_receive {:backend_disconnect, ^handle}
    assert_receive {:simulator_status_changed, %ConnectionState{status: :disconnected}}, 1_000
    assert Connection.get_status().client == nil
  end

  test "reconfigure releases the handle and connects again" do
    handle = start_connected()

    Connection.reconfigure()

    assert_receive {:backend_disconnect, ^handle}

    assert_receive {:simulator_status_changed,
                    %ConnectionState{status: :disconnected, client: nil}},
                   1_000

    assert_receive {:backend_connect, _config}, 1_000
    assert_receive {:simulator_status_changed, %ConnectionState{status: :connected}}, 1_000
    assert_receive {:backend_check, new_handle}
    refute new_handle == handle
  end

  describe "reconnect backoff" do
    test "retry_delay_ms/1 follows 2s, 4s, 8s and stays at 15s" do
      assert Enum.map(1..6, &Connection.retry_delay_ms/1) ==
               [2_000, 4_000, 8_000, 15_000, 15_000, 15_000]
    end

    test "failed attempts back off and a manual retry starts over" do
      Application.put_env(:trenino, :simulator_retry_backoff_ms, [10, 20, 30])
      on_exit(fn -> Application.delete_env(:trenino, :simulator_retry_backoff_ms) end)

      put_reply(:check, {:error, :econnrefused})
      start_supervised!({Connection, []})

      assert_receive {:simulator_status_changed,
                      %ConnectionState{status: :error, retry_attempt: 1}},
                     1_000

      assert_receive {:simulator_status_changed,
                      %ConnectionState{
                        status: :error,
                        retry_attempt: 2,
                        next_retry_at: %DateTime{}
                      }},
                     1_000

      assert_receive {:simulator_status_changed,
                      %ConnectionState{status: :error, retry_attempt: 3}},
                     1_000

      # Long delay now, so only the manual retry runs.
      Application.put_env(:trenino, :simulator_retry_backoff_ms, [60_000])
      assert_receive {:simulator_status_changed, %ConnectionState{status: :error}}, 1_000
      Process.sleep(50)
      flush_status()

      Connection.retry_connection()

      assert_receive {:simulator_status_changed,
                      %ConnectionState{status: :error, retry_attempt: 1}},
                     1_000
    end

    test "a success clears the retry info" do
      Application.put_env(:trenino, :simulator_retry_backoff_ms, [10])
      on_exit(fn -> Application.delete_env(:trenino, :simulator_retry_backoff_ms) end)

      put_reply(:check, {:error, :econnrefused})
      start_supervised!({Connection, []})
      assert_receive {:simulator_status_changed, %ConnectionState{status: :error}}, 1_000

      put_reply(:check, {:ok, %{"bridge" => "0.2.0"}})

      assert_receive {:simulator_status_changed, %ConnectionState{status: :connected} = status},
                     1_000

      assert status.retry_attempt == 0
      assert status.next_retry_at == nil
    end

    test "repeated retry_connection never stacks retry timers" do
      Application.put_env(:trenino, :simulator_retry_backoff_ms, [60_000])
      on_exit(fn -> Application.delete_env(:trenino, :simulator_retry_backoff_ms) end)

      put_reply(:check, {:error, :econnrefused})
      pid = start_supervised!({Connection, []})
      assert_receive {:simulator_status_changed, %ConnectionState{status: :error}}, 1_000

      first = :sys.get_state(pid).retry_timer
      assert is_reference(first)

      for _ <- 1..3 do
        flush_status()
        Connection.retry_connection()
        assert_receive {:simulator_status_changed, %ConnectionState{status: :error}}, 1_000
      end

      current = :sys.get_state(pid).retry_timer
      assert is_reference(current)
      refute current == first
      assert :erlang.read_timer(first) == false
      assert is_integer(:erlang.read_timer(current))
    end

    test "no retry timer runs while connected" do
      start_connected()
      pid = Process.whereis(Connection)
      assert :sys.get_state(pid).retry_timer == nil
    end
  end

  describe "check_now/0" do
    test "runs a health check right away, debounced" do
      handle = start_connected()
      flush_status()

      Connection.check_now()
      assert_receive {:backend_check, ^handle}, 1_000

      Connection.check_now()
      refute_receive {:backend_check, _}, 150
    end

    test "is ignored while a failure streak is already being re-checked" do
      handle = start_connected()
      put_reply(:check, {:error, :timeout})
      send(Process.whereis(Connection), :health_check)
      assert_receive {:backend_check, ^handle}
      await_status(&(&1.health_failures == 1))

      Connection.check_now()
      refute_receive {:backend_check, _}, 150
    end
  end

  test "a health check in flight does not block get_status/0 and is not doubled" do
    handle = start_connected()
    test_pid = self()

    put_reply(:check, fn ->
      send(test_pid, {:blocked, self()})

      receive do
        :release -> {:ok, %{"bridge" => "0.2.0"}}
      end
    end)

    send(Process.whereis(Connection), :health_check)
    assert_receive {:backend_check, ^handle}
    assert_receive {:blocked, task}

    {micros, status} = :timer.tc(&Connection.get_status/0)
    assert status.status == :connected
    assert micros < 500_000

    send(Process.whereis(Connection), :health_check)
    refute_receive {:backend_check, _}, 100

    send(task, :release)

    assert %ConnectionState{status: :connected, health_failures: 0} =
             await_status(& &1.last_check)
  end

  defp flush_status do
    receive do
      {:simulator_status_changed, _} -> flush_status()
    after
      20 -> :ok
    end
  end
end
