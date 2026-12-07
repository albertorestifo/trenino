defmodule Trenino.Simulator.ConnectionTest do
  use Trenino.SerialSafetyCase, async: false

  alias Trenino.Settings
  alias Trenino.Simulator.Connection
  alias Trenino.Simulator.ConnectionState
  alias Trenino.Train.Identifier

  setup :set_mimic_global
  setup :verify_on_exit!

  @url "http://localhost:31270"
  @api_key "test-api-key"

  setup do
    # Stub Settings to choose TSW with a valid URL and API key
    stub(Settings, :simulator, fn -> :tsw end)
    stub(Settings, :simulator_url, fn -> @url end)
    stub(Settings, :api_key, fn -> {:ok, @api_key} end)

    # Default stub: all Req requests succeed (handles background health checks, polls, etc.)
    stub(Req, :request, fn _req, _opts ->
      {:ok, %Req.Response{status: 200, body: %{"commands" => ["info"]}}}
    end)

    # Prevent Detection from consuming Req expects via Identifier calls
    stub(Identifier, :derive_from_formation, fn _client ->
      {:error, :stubbed_for_connection_test}
    end)

    # Subscribe to connection state changes
    Connection.subscribe()

    # Start Connection GenServer
    pid = start_supervised!({Connection, []})

    # Wait for initial connection to succeed (async task completes)
    assert_receive {:simulator_status_changed, %ConnectionState{status: :connected}}, 3_000

    # Drain any additional status messages from startup
    drain_status_messages()

    {:ok, pid: pid}
  end

  defp drain_status_messages do
    receive do
      {:simulator_status_changed, _} -> drain_status_messages()
    after
      10 -> :ok
    end
  end

  # Health checks run off the GenServer: wait until this one's result is applied.
  defp run_health_check do
    %{last_health_at: before} = :sys.get_state(Connection)
    send(Process.whereis(Connection), :health_check)
    await_health_result(before, 200)
  end

  defp await_health_result(_before, 0), do: flunk("health check never finished")

  defp await_health_result(before, attempts) do
    case :sys.get_state(Connection) do
      %{health_task_ref: nil, last_health_at: at} when at != before ->
        :ok

      _ ->
        Process.sleep(5)
        await_health_result(before, attempts - 1)
    end
  end

  describe "health check tolerance" do
    test "single transient failure does not change status to error" do
      expect(Req, :request, fn _req, _opts ->
        {:error, %Mint.TransportError{reason: :timeout}}
      end)

      run_health_check()

      state = Connection.get_status()
      assert state.status == :connected
      assert state.health_failures == 1
    end

    test "3 consecutive failures trigger error broadcast" do
      expect(Req, :request, 3, fn _req, _opts ->
        {:error, %Mint.TransportError{reason: :timeout}}
      end)

      # Trigger health checks manually. After each transient failure with
      # health_failures < 3, a fast health check (2s) is scheduled.
      # We run them one after another to avoid waiting; a check sent while
      # another is running is ignored.
      run_health_check()
      run_health_check()
      run_health_check()

      assert_receive {:simulator_status_changed, %ConnectionState{status: :error}}, 1_000
    end

    test "invalid_key error is permanent and triggers immediate error" do
      expect(Req, :request, fn _req, _opts ->
        {:ok,
         %Req.Response{
           status: 403,
           body: %{"errorCode" => "dtg.comm.InvalidKey"}
         }}
      end)

      run_health_check()

      assert_receive {:simulator_status_changed, %ConnectionState{status: :error}}, 1_000

      state = Connection.get_status()
      assert state.last_error == :invalid_key
    end

    test "recovery after failures resets counter" do
      # First health check fails
      expect(Req, :request, fn _req, _opts ->
        {:error, %Mint.TransportError{reason: :timeout}}
      end)

      run_health_check()

      state = Connection.get_status()
      assert state.health_failures == 1

      # Second health check succeeds (expect takes priority over stub)
      expect(Req, :request, fn _req, _opts ->
        {:ok, %Req.Response{status: 200, body: %{"commands" => ["info"]}}}
      end)

      run_health_check()

      state = Connection.get_status()
      assert state.status == :connected
      assert state.health_failures == 0
    end
  end
end
