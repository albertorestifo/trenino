defmodule Trenino.Train.LeverControllerTest do
  # Shared sandbox: the controller process needs Sandbox.allow/3.
  use Trenino.DataCase, async: false

  alias Ecto.Adapters.SQL.Sandbox
  alias Trenino.Hardware
  alias Trenino.Serial.Connection.DeviceConnection
  alias Trenino.Simulator.Client
  alias Trenino.Simulator.ConnectionState
  alias Trenino.Train, as: TrainContext
  alias Trenino.Train.LeverController

  @endpoint "CurrentDrivableActor/Throttle(Lever).InputValue"

  # Retries wait 100ms in tests (config/test.exs). A retry must not arrive
  # within @not_yet_ms of the failure, and a cancelled or exhausted retry must
  # not arrive within @never_ms, several retry delays.
  @retry_ms 100
  @not_yet_ms div(@retry_ms, 2)
  @never_ms @retry_ms * 3
  setup :set_mimic_global

  setup do
    Mimic.stub(Circuits.UART, :enumerate, fn -> %{} end)
    Mimic.stub(Trenino.Serial.Connection, :list_devices, fn -> [] end)
    Mimic.stub(Trenino.Serial.Connection, :subscribe, fn -> :ok end)
    {:ok, controller} = start_supervised(LeverController)

    Sandbox.allow(Trenino.Repo, self(), controller)

    :ok
  end

  describe "smooth lever updates" do
    setup :bind_throttle

    test "sends the latest jittered value instead of draining a FIFO of stale writes", %{
      port: port,
      pin: pin
    } do
      test_pid = self()
      client = %Client{base_url: "http://localhost:31270", api_key: "test"}

      Mimic.stub(Trenino.Simulator.Connection, :get_status, fn ->
        %ConnectionState{status: :connected, client: client}
      end)

      Mimic.stub(Client, :set, fn ^client, @endpoint, value ->
        send(test_pid, {:set_started, value, self()})

        receive do
          :release_set -> {:ok, %{"Result" => "Success"}}
        after
          2_000 -> {:error, :timeout}
        end
      end)

      controller = Process.whereis(LeverController)

      # First sample blocks inside the slow simulator write.
      send(controller, {:input_value_updated, port, pin, 100})
      assert_receive {:set_started, 0.1, writer}, 1_000

      # Jitter arrives while that write is in flight. A FIFO would later send
      # every intermediate sample; the controller must keep only the latest.
      for raw <- [200, 400, 600, 800] do
        send(controller, {:input_value_updated, port, pin, raw})
      end

      send(writer, :release_set)
      assert_receive {:set_started, 0.8, writer}, 1_000
      send(writer, :release_set)

      refute_receive {:set_started, _, _}, 100
    end

    test "does not repeat a value the simulator already received", context do
      {controller, writer} = start_blocked_write(context)
      send(writer, {:finish, {:ok, %{"Result" => "Success"}}})
      wait_for_writer_release(controller)

      send(controller, {:input_value_updated, context.port, context.pin, 500})
      settle()
      refute_received {:attempt, _, _}
    end

    test "writes again when the value changes back", context do
      {controller, writer} = start_blocked_write(context)
      send(writer, {:finish, {:ok, %{"Result" => "Success"}}})
      wait_for_writer_release(controller)

      send(controller, {:input_value_updated, context.port, context.pin, 700})
      assert_receive {:attempt, 0.7, writer}, 1_000
      send(writer, {:finish, {:ok, %{"Result" => "Success"}}})
      wait_for_writer_release(controller)

      send(controller, {:input_value_updated, context.port, context.pin, 500})
      assert_receive {:attempt, 0.5, _writer}, 1_000
    end

    test "resends the current value after a simulator disconnect", context do
      {controller, writer} = start_blocked_write(context)
      send(writer, {:finish, {:ok, %{"Result" => "Success"}}})
      wait_for_writer_release(controller)

      send(controller, {:simulator_status_changed, %ConnectionState{status: :disconnected}})
      send(controller, {:input_value_updated, context.port, context.pin, 500})
      assert_receive {:attempt, 0.5, _writer}, 1_000
    end

    test "reconnect retries a retained failed write", %{port: port, pin: pin} do
      test_pid = self()
      client = %Client{base_url: "http://localhost:31270", api_key: "test"}

      Mimic.stub(Trenino.Simulator.Connection, :get_status, fn ->
        %ConnectionState{status: :connected, client: client}
      end)

      Mimic.stub(Client, :set, fn ^client, @endpoint, value ->
        send(test_pid, {:set_started, value, self()})
        receive do: (:release_set -> {:error, :disconnected})
      end)

      controller = Process.whereis(LeverController)
      send(controller, {:input_value_updated, port, pin, 500})
      assert_receive {:set_started, 0.5, writer}, 1_000

      send(writer, :release_set)
      refute_receive {:set_started, _, _}, @not_yet_ms

      send(
        controller,
        {:simulator_status_changed, %ConnectionState{status: :connected, client: client}}
      )

      assert_receive {:set_started, 0.5, writer}, 1_000
      send(writer, :release_set)
      refute_receive {:set_started, _, _}, @not_yet_ms
    end

    test "retries a final transient failure without another input", context do
      {controller, writer} = start_blocked_write(context)
      send(writer, {:finish, {:error, :timeout}})
      refute_receive {:attempt, _, _}, @not_yet_ms
      assert_receive {:attempt, 0.5, retry}, 1_000
      send(retry, {:finish, {:ok, %{}}})
      refute_receive {:attempt, _, _}, @never_ms
      assert LeverController.get_state().pending == %{}
      assert Process.alive?(controller)
    end

    test "reconnect before an old writer fails still delivers the newest target", context do
      {controller, writer} = start_blocked_write(context)
      send(controller, {:input_value_updated, context.port, context.pin, 800})
      send(controller, {:simulator_status_changed, %ConnectionState{status: :connected}})
      LeverController.get_state()
      send(writer, {:finish, {:error, :timeout}})
      assert_receive {:attempt, 0.8, retry}, 1_000
      send(retry, {:finish, {:ok, %{}}})
      refute_receive {:attempt, _, _}, 300
    end

    test "reconnect during the final allowed attempt restores a retry budget", context do
      {controller, writer} = start_blocked_write(context)

      final_writer =
        Enum.reduce(1..3, writer, fn _, current ->
          send(current, {:finish, {:error, :timeout}})
          assert_receive {:attempt, 0.5, retry}, 1_500
          retry
        end)

      send(controller, {:simulator_status_changed, %ConnectionState{status: :connected}})
      LeverController.get_state()
      send(final_writer, {:finish, {:error, :timeout}})
      assert_receive {:attempt, 0.5, retry}, 1_000
      send(retry, {:finish, {:ok, %{}}})
    end

    test "a pending retry coalesces fresh input without bypassing the delay", context do
      {controller, writer} = start_blocked_write(context)
      send(writer, {:finish, {:error, :timeout}})
      wait_for_writer_release(controller)

      for raw <- [600, 700, 900],
          do: send(controller, {:input_value_updated, context.port, context.pin, raw})

      refute_receive {:attempt, _, _}, @not_yet_ms
      assert_receive {:attempt, 0.9, retry}, 1_000
      send(retry, {:finish, {:ok, %{}}})
    end

    test "persistent failures exhaust a bounded retry budget", context do
      {_controller, writer} = start_blocked_write(context)
      send(writer, {:finish, {:error, :timeout}})

      for _ <- 1..3 do
        assert_receive {:attempt, 0.5, retry}, 1_500
        send(retry, {:finish, {:error, :timeout}})
      end

      refute_receive {:attempt, _, _}, @never_ms
    end

    test "disconnect suspends retries until reconnect and retains the latest input", context do
      {controller, writer} = start_blocked_write(context)
      send(writer, {:finish, {:error, :timeout}})
      wait_for_writer_release(controller)

      Mimic.stub(Trenino.Simulator.Connection, :get_status, fn ->
        %ConnectionState{status: :disconnected}
      end)

      send(controller, {:simulator_status_changed, %ConnectionState{status: :disconnected}})

      for raw <- [600, 700, 900],
          do: send(controller, {:input_value_updated, context.port, context.pin, raw})

      refute_receive {:attempt, _, _}, @never_ms
      connect_simulator()
      send(controller, {:simulator_status_changed, %ConnectionState{status: :connected}})
      assert_receive {:attempt, 0.9, retry}, 1_000
      send(retry, {:finish, {:ok, %{}}})
    end

    for lifecycle <- [:reload, :deactivate, :change_train] do
      @lifecycle lifecycle
      test "#{lifecycle} cancels a scheduled retry", context do
        {controller, writer} = start_blocked_write(context)
        send(writer, {:finish, {:error, :timeout}})
        wait_for_writer_release(controller)
        state = LeverController.get_state()
        assert map_size(Map.get(state, :retries, %{})) == 1
        [{_, %{timer: timer}}] = Map.to_list(state.retries)
        assert is_reference(timer)

        case @lifecycle do
          :reload -> LeverController.reload_bindings()
          :deactivate -> send(controller, {:train_changed, nil})
          :change_train -> send(controller, {:train_changed, state.active_train})
        end

        assert LeverController.get_state().pending == %{}
        assert Process.read_timer(timer) == false
        refute_receive {:attempt, _, _}, @never_ms
      end
    end

    test "a crashed writer releases the lever for the next input", %{port: port, pin: pin} do
      test_pid = self()
      client = %Client{base_url: "http://localhost:31270", api_key: "test"}

      Mimic.stub(Trenino.Simulator.Connection, :get_status, fn ->
        %ConnectionState{status: :connected, client: client}
      end)

      Mimic.stub(Client, :set, fn _, _, value ->
        send(test_pid, {:writer, value, self()})
        receive do: (:finish -> {:ok, %{}})
      end)

      controller = Process.whereis(LeverController)
      send(controller, {:input_value_updated, port, pin, 100})
      assert_receive {:writer, 0.1, writer}
      monitor = Process.monitor(writer)
      Process.exit(writer, :kill)
      assert_receive {:DOWN, ^monitor, :process, ^writer, :killed}
      # Wait for the controller to handle its own task monitor signal.
      wait_for_writer_release(controller)
      send(controller, {:input_value_updated, port, pin, 800})
      assert_receive {:writer, 0.8, new_writer}, 1_000
      send(new_writer, :finish)
    end

    test "reloading bindings terminates obsolete in-flight writers", %{port: port, pin: pin} do
      test_pid = self()
      client = %Client{base_url: "http://localhost:31270", api_key: "test"}

      Mimic.stub(Trenino.Simulator.Connection, :get_status, fn ->
        %ConnectionState{status: :connected, client: client}
      end)

      Mimic.stub(Client, :set, fn _, _, _ ->
        send(test_pid, {:writer, self()})
        receive do: (:finish -> {:ok, %{}})
      end)

      send(LeverController, {:input_value_updated, port, pin, 100})
      assert_receive {:writer, writer}
      ref = Process.monitor(writer)
      LeverController.reload_bindings()
      assert_receive {:DOWN, ^ref, :process, ^writer, _}, 1_000
      assert LeverController.get_state().pending == %{}
    end

    test "disconnected writes wait for a lifecycle event", %{port: port, pin: pin} do
      test_pid = self()

      Mimic.stub(Trenino.Simulator.Connection, :get_status, fn ->
        send(test_pid, :status_checked)
        %ConnectionState{status: :disconnected}
      end)

      send(LeverController, {:input_value_updated, port, pin, 500})
      assert_receive :status_checked
      refute_receive :status_checked, 100
    end
  end

  describe "calibration sweeps" do
    setup :bind_throttle

    setup do
      client = connect_simulator()
      test_pid = self()

      Mimic.stub(Client, :set, fn ^client, @endpoint, value ->
        send(test_pid, {:attempt, value, self()})
        {:ok, %{"Result" => "Success"}}
      end)

      :ok
    end

    test "sends nothing while the sweep holds the lock and resumes once the lever moves",
         context do
      sweep = start_sweep()

      for raw <- [500, 700], do: send_input(context, raw)
      settle()
      refute_received {:attempt, _, _}

      finish_sweep(sweep)

      # Noise around the last hardware position does not overwrite the
      # position the analyzer restored.
      send_input(context, 710)
      settle()
      refute_received {:attempt, _, _}

      send_input(context, 800)
      assert_receive {:attempt, 0.8, _writer}, 1_000

      send_input(context, 810)
      assert_receive {:attempt, 0.81, _writer}, 1_000
    end

    test "uses the position before the sweep when no sample arrives during it", context do
      send_input(context, 500)
      assert_receive {:attempt, 0.5, _writer}, 1_000

      start_sweep() |> finish_sweep()

      send_input(context, 510)
      settle()
      refute_received {:attempt, _, _}

      # The analyzer restored the lever, so the old target is not deduplicated.
      send_input(context, 450)
      assert_receive {:attempt, 0.45, _writer}, 1_000
    end

    test "the first sample after a sweep sets the baseline when none was seen", context do
      start_sweep() |> finish_sweep()

      send_input(context, 300)
      settle()
      refute_received {:attempt, _, _}

      send_input(context, 400)
      assert_receive {:attempt, 0.4, _writer}, 1_000
    end

    test "a sweep cancels a scheduled retry", context do
      test_pid = self()

      Mimic.stub(Client, :set, fn _, @endpoint, value ->
        send(test_pid, {:attempt, value, self()})
        {:error, :timeout}
      end)

      send_input(context, 500)
      assert_receive {:attempt, 0.5, _writer}, 1_000
      wait_for_writer_release(Process.whereis(LeverController))
      assert map_size(LeverController.get_state().retries) == 1

      sweep = start_sweep()
      state = LeverController.get_state()
      assert state.retries == %{}
      assert state.pending == %{}
      refute_receive {:attempt, _, _}, @never_ms

      finish_sweep(sweep)
    end

    test "an analyzer that dies ends the sweep but keeps the hold", context do
      %{pid: holder} = start_sweep()
      ref = Process.monitor(holder)
      Process.exit(holder, :kill)
      assert_receive {:DOWN, ^ref, :process, ^holder, :killed}
      wait_until(fn -> LeverController.get_state().sweeps == %{} end)

      send_input(context, 500)
      settle()
      refute_received {:attempt, _, _}

      send_input(context, 900)
      assert_receive {:attempt, 0.9, _writer}, 1_000
    end

    test "reloading bindings after the sweep keeps the hold", context do
      sweep = start_sweep()
      send_input(context, 500)
      finish_sweep(sweep)

      LeverController.reload_bindings()
      assert map_size(LeverController.get_state().held) == 1

      send_input(context, 510)
      settle()
      refute_received {:attempt, _, _}

      send_input(context, 600)
      assert_receive {:attempt, 0.6, _writer}, 1_000
    end

    test "a sweep of another control does not hold this lever", context do
      sweep = start_sweep("CurrentDrivableActor/Reverser(Lever)")

      send_input(context, 500)
      assert_receive {:attempt, 0.5, _writer}, 1_000

      finish_sweep(sweep)
    end
  end

  describe "SimRail levers" do
    @simrail_endpoint "Physics_Input_EN57.maincontroller_a"

    setup do
      test_pid = self()
      Mimic.stub(Trenino.Simulator, :current, fn -> :simrail end)
      Mimic.stub(Trenino.Simulator, :connected, fn -> {:ok, SimRailBackend, :handle} end)

      Mimic.stub(Trenino.Simulator, :set, fn path, value ->
        send(test_pid, {:simulator_set, path, value})
        :ok
      end)

      :ok
    end

    setup context, do: bind_throttle(Map.put(context, :endpoint, @simrail_endpoint))

    test "writes the configured path", context do
      send_input(context, 500)
      assert_receive {:simulator_set, @simrail_endpoint, 0.5}, 1_000
    end

    test "a sweep of the configured path holds the lever", context do
      sweep = start_sweep(@simrail_endpoint)

      send_input(context, 500)
      settle()
      refute_received {:simulator_set, _, _}

      finish_sweep(sweep)
    end
  end

  describe "rebinding" do
    setup :bind_throttle

    test "an input added after the device connected drives the lever once bound", %{
      device: device,
      port: port,
      lever_config: lever_config
    } do
      {:ok, input} =
        Hardware.create_input(device.id, %{pin: 5, input_type: :analog})

      {:ok, _calibration} =
        Hardware.save_calibration(input.id, %{
          max_hardware_value: 1023,
          min_value: 0,
          max_value: 1000,
          has_rollover: false,
          is_inverted: false
        })

      {:ok, _binding} = TrainContext.bind_input(lever_config.id, input.id)
      LeverController.reload_bindings()
      LeverController.get_state()

      client = connect_simulator()
      test_pid = self()

      Mimic.stub(Client, :set, fn ^client, @endpoint, value ->
        send(test_pid, {:set, value})
        {:ok, %{"Result" => "Success"}}
      end)

      send(LeverController, {:input_value_updated, port, 5, 300})
      assert_receive {:set, 0.3}, 1_000
    end
  end

  describe "state held at connect" do
    test "a lever's position reported before the subscription is applied", context do
      client = connect_simulator()
      test_pid = self()

      Mimic.stub(Client, :set, fn ^client, @endpoint, value ->
        send(test_pid, {:set, value})
        {:ok, %{"Result" => "Success"}}
      end)

      Mimic.stub(Trenino.Hardware.ConfigurationManager, :subscribe_input_values, fn _ -> :ok end)

      Mimic.stub(Trenino.Hardware.ConfigurationManager, :get_input_values, fn _ -> %{2 => 300} end)

      bind_throttle(context)
      assert_receive {:set, 0.3}, 1_000
    end
  end

  describe "device reconnects" do
    test "subscribes to each port once across a disconnect and reconnect", %{test: test} do
      test_pid = self()

      Mimic.stub(Trenino.Hardware.ConfigurationManager, :subscribe_input_values, fn port ->
        send(test_pid, {:subscribed, port})
        :ok
      end)

      {:ok, device} = Hardware.create_device(%{name: "Pro Micro #{test}"})

      {:ok, _input} =
        Hardware.create_input(device.id, %{pin: 2, input_type: :analog})

      device_conn = %DeviceConnection{
        port: "/dev/cu.usbmodem#{System.unique_integer([:positive])}",
        status: :connected,
        device_config_id: device.config_id
      }

      port = device_conn.port
      controller = Process.whereis(LeverController)

      Mimic.stub(Trenino.Serial.Connection, :list_devices, fn -> [device_conn] end)
      send(controller, {:devices_updated, [device_conn]})
      LeverController.get_state()
      assert_received {:subscribed, ^port}

      Mimic.stub(Trenino.Serial.Connection, :list_devices, fn -> [] end)
      send(controller, {:devices_updated, []})
      LeverController.get_state()

      Mimic.stub(Trenino.Serial.Connection, :list_devices, fn -> [device_conn] end)
      send(controller, {:devices_updated, [device_conn]})
      state = LeverController.get_state()

      refute_received {:subscribed, ^port}
      assert MapSet.member?(state.subscribed_ports, port)
    end
  end

  defp bind_throttle(%{test: test} = context) do
    {:ok, train} =
      TrainContext.create_train(%{
        name: "Latency Train",
        identifiers: [%{identifier: "latency_train_#{System.unique_integer([:positive])}"}]
      })

    {:ok, element} = TrainContext.create_element(train.id, %{name: "Throttle", type: :lever})

    {:ok, lever_config} =
      TrainContext.create_lever_config(element.id, %{
        min_endpoint: "CurrentDrivableActor/Throttle(Lever).Min",
        max_endpoint: "CurrentDrivableActor/Throttle(Lever).Max",
        value_endpoint: Map.get(context, :endpoint, @endpoint),
        lever_type: :continuous
      })

    {:ok, _notch} =
      TrainContext.create_notch(lever_config.id, %{
        index: 0,
        type: :linear,
        input_min: 0.0,
        input_max: 1.0,
        sim_input_min: 0.0,
        sim_input_max: 1.0,
        min_value: 0.0,
        max_value: 1.0
      })

    {:ok, device} = Hardware.create_device(%{name: "Pro Micro #{test}"})

    {:ok, input} =
      Hardware.create_input(device.id, %{
        pin: 2,
        input_type: :analog,
        name: "Throttle pot"
      })

    {:ok, _calibration} =
      Hardware.save_calibration(input.id, %{
        max_hardware_value: 1023,
        min_value: 0,
        max_value: 1000,
        has_rollover: false,
        is_inverted: false
      })

    {:ok, _binding} = TrainContext.bind_input(lever_config.id, input.id)

    device_conn = %DeviceConnection{
      port: "/dev/cu.usbmodem#{System.unique_integer([:positive])}",
      status: :connected,
      device_config_id: device.config_id
    }

    Mimic.stub(Trenino.Serial.Connection, :list_devices, fn -> [device_conn] end)
    send(Process.whereis(LeverController), {:train_changed, train})
    send(Process.whereis(LeverController), {:devices_updated, [device_conn]})
    LeverController.get_state()

    %{port: device_conn.port, pin: input.pin, device: device, lever_config: lever_config}
  end

  @control_path "CurrentDrivableActor/Throttle(Lever)"

  defp send_input(%{port: port, pin: pin}, raw),
    do: send(LeverController, {:input_value_updated, port, pin, raw})

  # Stands in for LeverAnalyzer.analyze/3: takes the sweep lock and registers
  # the control from its own process, as the analyzer does.
  defp start_sweep(control_path \\ @control_path) do
    test_pid = self()

    pid =
      spawn(fn ->
        lock = {{Trenino.Simulator.LeverAnalyzer, control_path}, self()}
        true = :global.set_lock(lock, [node()], 0)
        :ok = LeverController.sweep_started(control_path)
        send(test_pid, {:sweeping, self()})

        receive do
          :finish ->
            :ok = LeverController.sweep_finished(control_path)
            :global.del_lock(lock, [node()])
            send(test_pid, {:finished, self()})
        end
      end)

    assert_receive {:sweeping, ^pid}, 1_000
    %{pid: pid}
  end

  defp finish_sweep(%{pid: pid}) do
    send(pid, :finish)
    assert_receive {:finished, ^pid}, 1_000
  end

  defp wait_until(fun, attempts \\ 50)
  defp wait_until(_fun, 0), do: flunk("condition never became true")

  defp wait_until(fun, attempts) do
    unless fun.() do
      Process.sleep(5)
      wait_until(fun, attempts - 1)
    end
  end

  defp connect_simulator do
    client = %Client{base_url: "http://localhost:31270", api_key: "test"}

    Mimic.stub(Trenino.Simulator.Connection, :get_status, fn ->
      %ConnectionState{status: :connected, client: client}
    end)

    client
  end

  defp start_blocked_write(context) do
    client = connect_simulator()
    test_pid = self()

    Mimic.stub(Client, :set, fn ^client, @endpoint, value ->
      send(test_pid, {:attempt, value, self()})
      receive do: ({:finish, result} -> result)
    end)

    controller = Process.whereis(LeverController)
    send(controller, {:input_value_updated, context.port, context.pin, 500})
    assert_receive {:attempt, 0.5, writer}, 1_000
    {controller, writer}
  end

  # Every write runs in a writer task held in `pending` until it reports back,
  # so with no writer left every write already happened: a refute after this
  # sees everything the controller sent for the inputs so far.
  defp settle, do: wait_for_writer_release(Process.whereis(LeverController))

  defp wait_for_writer_release(controller, attempts \\ 200)

  defp wait_for_writer_release(_controller, 0),
    do: flunk("a writer never released its pending slot")

  defp wait_for_writer_release(controller, attempts) do
    if Enum.any?(LeverController.get_state().pending, fn {_, {_, _, task}} ->
         match?(%Task{}, task)
       end) do
      Process.sleep(5)
      wait_for_writer_release(controller, attempts - 1)
    end
  end
end
