defmodule Trenino.Train.ButtonControllerTest do
  use Trenino.DataCase, async: false

  alias Trenino.Hardware
  alias Trenino.Serial.Connection.DeviceConnection
  alias Trenino.Simulator
  alias Trenino.Train, as: TrainContext
  alias Trenino.Train.ButtonController
  alias Trenino.Train.Detection
  alias Trenino.Train.Detection.State, as: DetectionState

  # These tests run the ButtonController in isolation
  # They test the state management and binding loading logic

  setup do
    :sys.replace_state(Process.whereis(Detection), fn _state -> %DetectionState{} end)
    :ok
  end

  describe "get_state/0" do
    setup do
      # Start the ButtonController for this test
      start_supervised!(ButtonController)
      :ok
    end

    test "returns initial state with no active train" do
      state = ButtonController.get_state()

      assert state.active_train == nil
      assert state.binding_lookup == %{}
      assert state.last_sent_values == %{}
    end
  end

  describe "reload_bindings/0" do
    setup do
      start_supervised!(ButtonController)

      {:ok, train} =
        TrainContext.create_train(%{
          name: "Test Train",
          identifiers: [%{identifier: "test_train"}]
        })

      {:ok, element} = TrainContext.create_element(train.id, %{name: "Horn", type: :button})
      {:ok, device} = Hardware.create_device(%{name: "Test Device"})

      {:ok, input} =
        Hardware.create_input(device.id, %{pin: 5, input_type: :button, debounce: 20})

      {:ok, _binding} =
        TrainContext.create_button_binding(element.id, input.id, %{
          endpoint: "CurrentDrivableActor/Horn.InputValue",
          on_value: 1.0,
          off_value: 0.0
        })

      %{train: train, input: input, element: element}
    end

    test "does nothing when no active train" do
      # No active train, reload should be a no-op
      assert :ok = ButtonController.reload_bindings()

      state = ButtonController.get_state()
      assert state.binding_lookup == %{}
    end

    test "reloads bindings when train is active", %{train: train, input: input} do
      # Simulate train activation by sending the message directly
      send(Process.whereis(ButtonController), {:train_changed, train})

      state = ButtonController.get_state()

      assert state.active_train.id == train.id
      # Button inputs use input_id as key
      assert Map.has_key?(state.binding_lookup, input.id)
    end
  end

  describe "train detection handling" do
    setup do
      start_supervised!(ButtonController)

      {:ok, train} =
        TrainContext.create_train(%{
          name: "Test Train",
          identifiers: [%{identifier: "test_train"}]
        })

      {:ok, element} = TrainContext.create_element(train.id, %{name: "Horn", type: :button})
      {:ok, device} = Hardware.create_device(%{name: "Test Device"})

      {:ok, input} =
        Hardware.create_input(device.id, %{pin: 5, input_type: :button, debounce: 20})

      {:ok, _binding} =
        TrainContext.create_button_binding(element.id, input.id, %{
          endpoint: "CurrentDrivableActor/Horn.InputValue"
        })

      %{train: train, input: input}
    end

    test "loads bindings when train is activated", %{train: train, input: input} do
      # Simulate train activation
      send(Process.whereis(ButtonController), {:train_changed, train})

      state = ButtonController.get_state()

      assert state.active_train.id == train.id
      # Button inputs use input_id as key
      assert Map.has_key?(state.binding_lookup, input.id)

      binding_info = state.binding_lookup[input.id]
      assert binding_info.endpoint == "CurrentDrivableActor/Horn.InputValue"
      assert binding_info.on_value == 1.0
      assert binding_info.off_value == 0.0
    end

    test "clears bindings when train is deactivated", %{train: train} do
      # Activate train
      send(Process.whereis(ButtonController), {:train_changed, train})

      # Verify train is active
      state = ButtonController.get_state()
      assert state.active_train != nil

      # Deactivate train
      send(Process.whereis(ButtonController), {:train_changed, nil})

      state = ButtonController.get_state()
      assert state.active_train == nil
      assert state.binding_lookup == %{}
      assert state.last_sent_values == %{}
    end

    test "only loads enabled bindings", %{train: train, input: input} do
      # Disable the binding
      TrainContext.set_button_binding_enabled(
        (TrainContext.list_button_elements(train.id) |> hd()).id,
        false
      )

      # Activate train
      send(Process.whereis(ButtonController), {:train_changed, train})

      state = ButtonController.get_state()

      # Should not have the binding since it's disabled
      # Button inputs use input_id as key
      refute Map.has_key?(state.binding_lookup, input.id)
    end
  end

  describe "binding with custom values" do
    setup do
      start_supervised!(ButtonController)

      {:ok, train} =
        TrainContext.create_train(%{
          name: "Test Train",
          identifiers: [%{identifier: "test_train"}]
        })

      {:ok, element} = TrainContext.create_element(train.id, %{name: "Horn", type: :button})
      {:ok, device} = Hardware.create_device(%{name: "Test Device"})

      {:ok, input} =
        Hardware.create_input(device.id, %{pin: 5, input_type: :button, debounce: 20})

      {:ok, _binding} =
        TrainContext.create_button_binding(element.id, input.id, %{
          endpoint: "CurrentDrivableActor/Horn.InputValue",
          on_value: 100.0,
          off_value: -50.0
        })

      %{train: train, input: input}
    end

    test "stores custom on/off values in binding lookup", %{train: train, input: input} do
      # Activate train
      send(Process.whereis(ButtonController), {:train_changed, train})

      state = ButtonController.get_state()
      # Button inputs use input_id as key
      binding_info = state.binding_lookup[input.id]

      assert binding_info.on_value == 100.0
      assert binding_info.off_value == -50.0
    end
  end

  describe "mode and hardware_type fields" do
    setup do
      start_supervised!(ButtonController)

      {:ok, train} =
        TrainContext.create_train(%{
          name: "Test Train",
          identifiers: [%{identifier: "test_train"}]
        })

      {:ok, element} = TrainContext.create_element(train.id, %{name: "Horn", type: :button})
      {:ok, device} = Hardware.create_device(%{name: "Test Device"})

      {:ok, input} =
        Hardware.create_input(device.id, %{pin: 5, input_type: :button, debounce: 20})

      %{train: train, element: element, input: input}
    end

    test "simple mode binding includes mode field", %{
      train: train,
      element: element,
      input: input
    } do
      {:ok, _binding} =
        TrainContext.create_button_binding(element.id, input.id, %{
          endpoint: "CurrentDrivableActor/Horn.InputValue",
          mode: :simple
        })

      send(Process.whereis(ButtonController), {:train_changed, train})

      state = ButtonController.get_state()
      binding_info = state.binding_lookup[input.id]

      assert binding_info.mode == :simple
      assert binding_info.hardware_type == :momentary
    end

    test "momentary mode binding includes mode and repeat_interval_ms", %{
      train: train,
      element: element,
      input: input
    } do
      {:ok, _binding} =
        TrainContext.create_button_binding(element.id, input.id, %{
          endpoint: "CurrentDrivableActor/Horn.InputValue",
          mode: :momentary,
          repeat_interval_ms: 200
        })

      send(Process.whereis(ButtonController), {:train_changed, train})

      state = ButtonController.get_state()
      binding_info = state.binding_lookup[input.id]

      assert binding_info.mode == :momentary
      assert binding_info.repeat_interval_ms == 200
    end

    test "latching hardware_type is stored correctly", %{
      train: train,
      element: element,
      input: input
    } do
      {:ok, _binding} =
        TrainContext.create_button_binding(element.id, input.id, %{
          endpoint: "CurrentDrivableActor/Lights.InputValue",
          hardware_type: :latching
        })

      send(Process.whereis(ButtonController), {:train_changed, train})

      state = ButtonController.get_state()
      binding_info = state.binding_lookup[input.id]

      assert binding_info.hardware_type == :latching
    end
  end

  describe "momentary mode" do
    setup do
      start_supervised!(ButtonController)

      {:ok, train} =
        TrainContext.create_train(%{
          name: "Test Train",
          identifiers: [%{identifier: "test_train"}]
        })

      {:ok, element} = TrainContext.create_element(train.id, %{name: "Horn", type: :button})
      {:ok, device} = Hardware.create_device(%{name: "Test Device"})

      {:ok, input} =
        Hardware.create_input(device.id, %{pin: 5, input_type: :button, debounce: 20})

      {:ok, _binding} =
        TrainContext.create_button_binding(element.id, input.id, %{
          endpoint: "CurrentDrivableActor/Horn.InputValue",
          mode: :momentary,
          repeat_interval_ms: 50,
          on_value: 1.0,
          off_value: 0.0
        })

      # Activate train
      send(Process.whereis(ButtonController), {:train_changed, train})

      # Inject input_lookup mapping since we don't have actual serial connections
      :sys.replace_state(Process.whereis(ButtonController), fn state ->
        %{state | input_lookup: Map.put(state.input_lookup, {"COM1", 5}, input.id)}
      end)

      %{train: train, element: element, input: input}
    end

    test "tracks active button when pressed", %{element: element} do
      state = ButtonController.get_state()
      assert state.active_buttons == %{}

      # Simulate button press
      send(Process.whereis(ButtonController), {:input_value_updated, "COM1", 5, 1})

      state = ButtonController.get_state()
      assert Map.has_key?(state.active_buttons, element.id)
      # Current implementation uses self-messaging loop, not timers
      assert state.active_buttons[element.id].element_id == element.id
    end

    test "clears active button when released", %{element: element} do
      # Press button
      send(Process.whereis(ButtonController), {:input_value_updated, "COM1", 5, 1})

      state = ButtonController.get_state()
      assert Map.has_key?(state.active_buttons, element.id)

      # Release button
      send(Process.whereis(ButtonController), {:input_value_updated, "COM1", 5, 0})

      state = ButtonController.get_state()
      refute Map.has_key?(state.active_buttons, element.id)
    end

    test "button is removed from active_buttons on release", %{element: element} do
      # Press button
      send(Process.whereis(ButtonController), {:input_value_updated, "COM1", 5, 1})

      state = ButtonController.get_state()
      assert Map.has_key?(state.active_buttons, element.id)

      # Release button
      send(Process.whereis(ButtonController), {:input_value_updated, "COM1", 5, 0})

      # Button should be removed from active_buttons (which stops the repeat loop)
      state = ButtonController.get_state()
      refute Map.has_key?(state.active_buttons, element.id)
    end

    test "cancels active buttons on train change", %{element: element} do
      # Press button
      send(Process.whereis(ButtonController), {:input_value_updated, "COM1", 5, 1})

      state = ButtonController.get_state()
      assert Map.has_key?(state.active_buttons, element.id)

      # Change train (deactivate)
      send(Process.whereis(ButtonController), {:train_changed, nil})

      state = ButtonController.get_state()
      assert state.active_buttons == %{}
    end

    test "cancels active buttons on reload_bindings", %{train: train, element: element} do
      # Press button
      send(Process.whereis(ButtonController), {:input_value_updated, "COM1", 5, 1})

      state = ButtonController.get_state()
      assert Map.has_key?(state.active_buttons, element.id)

      # Reload bindings
      ButtonController.reload_bindings()

      state = ButtonController.get_state()
      # Active buttons should be cleared
      assert state.active_buttons == %{}
      # Train should still be active
      assert state.active_train.id == train.id
    end

    test "ignores stale momentary_repeat messages after release", %{element: element} do
      # Press button
      send(Process.whereis(ButtonController), {:input_value_updated, "COM1", 5, 1})

      # Release button
      send(Process.whereis(ButtonController), {:input_value_updated, "COM1", 5, 0})

      # Send a stale momentary_repeat message (shouldn't crash)
      send(Process.whereis(ButtonController), {:momentary_repeat, element.id})

      # Controller should still be running
      state = ButtonController.get_state()
      refute Map.has_key?(state.active_buttons, element.id)
    end
  end

  describe "momentary writes per simulator" do
    setup :set_mimic_global

    setup context do
      start_supervised!(ButtonController)

      {:ok, train} =
        TrainContext.create_train(%{
          name: "Test Train",
          identifiers: [%{identifier: "test_train"}]
        })

      {:ok, element} = TrainContext.create_element(train.id, %{name: "Horn", type: :button})
      {:ok, device} = Hardware.create_device(%{name: "Test Device"})

      {:ok, input} =
        Hardware.create_input(device.id, %{pin: 5, input_type: :button, debounce: 20})

      {:ok, _binding} =
        TrainContext.create_button_binding(element.id, input.id, %{
          endpoint: context.endpoint,
          mode: :momentary,
          repeat_interval_ms: 5_000,
          on_value: 1.0,
          off_value: 0.0
        })

      test_pid = self()
      stub(Simulator, :current, fn -> context.simulator end)

      stub(Simulator, :set, fn path, value ->
        send(test_pid, {:simulator_set, path, value})
        :ok
      end)

      send(Process.whereis(ButtonController), {:train_changed, train})

      :sys.replace_state(Process.whereis(ButtonController), fn state ->
        %{state | input_lookup: Map.put(state.input_lookup, {"COM1", 5}, input.id)}
      end)

      :ok
    end

    @tag simulator: :tsw, endpoint: "CurrentDrivableActor/Horn.InputValue"
    test "TSW sets Interacting around the value" do
      send(Process.whereis(ButtonController), {:input_value_updated, "COM1", 5, 1})
      assert_receive {:simulator_set, "CurrentDrivableActor/Horn.Interacting", 1}
      assert_receive {:simulator_set, "CurrentDrivableActor/Horn.InputValue", 1.0}

      send(Process.whereis(ButtonController), {:input_value_updated, "COM1", 5, 0})
      assert_receive {:simulator_set, "CurrentDrivableActor/Horn.InputValue", +0.0}
      assert_receive {:simulator_set, "CurrentDrivableActor/Horn.Interacting", 0}
    end

    @tag simulator: :simrail, endpoint: "Physics_Input_EN57.horn"
    test "SimRail writes only the configured path" do
      send(Process.whereis(ButtonController), {:input_value_updated, "COM1", 5, 1})
      assert_receive {:simulator_set, "Physics_Input_EN57.horn", 1.0}

      send(Process.whereis(ButtonController), {:input_value_updated, "COM1", 5, 0})
      assert_receive {:simulator_set, "Physics_Input_EN57.horn", +0.0}

      ButtonController.get_state()
      refute_received {:simulator_set, "Physics_Input_EN57.Interacting", _}
    end
  end

  describe "simple mode (default)" do
    setup do
      start_supervised!(ButtonController)

      {:ok, train} =
        TrainContext.create_train(%{
          name: "Test Train",
          identifiers: [%{identifier: "test_train"}]
        })

      {:ok, element} = TrainContext.create_element(train.id, %{name: "Light", type: :button})
      {:ok, device} = Hardware.create_device(%{name: "Test Device"})

      {:ok, input} =
        Hardware.create_input(device.id, %{pin: 10, input_type: :button, debounce: 20})

      {:ok, _binding} =
        TrainContext.create_button_binding(element.id, input.id, %{
          endpoint: "CurrentDrivableActor/Light.InputValue",
          mode: :simple,
          on_value: 1.0,
          off_value: 0.0
        })

      # Activate train
      send(Process.whereis(ButtonController), {:train_changed, train})

      # Inject input_lookup mapping since we don't have actual serial connections
      :sys.replace_state(Process.whereis(ButtonController), fn state ->
        %{state | input_lookup: Map.put(state.input_lookup, {"COM1", 10}, input.id)}
      end)

      %{train: train, element: element, input: input}
    end

    test "does not create active button entry when pressed", %{element: element} do
      # Simulate button press
      send(Process.whereis(ButtonController), {:input_value_updated, "COM1", 10, 1})

      state = ButtonController.get_state()
      # Simple mode should NOT track active buttons (no timer needed)
      refute Map.has_key?(state.active_buttons, element.id)
    end

    test "updates last_sent_values on press and release", %{element: element} do
      # Press button
      send(Process.whereis(ButtonController), {:input_value_updated, "COM1", 10, 1})

      state = ButtonController.get_state()
      assert state.last_sent_values[element.id] == 1.0

      # Release button
      send(Process.whereis(ButtonController), {:input_value_updated, "COM1", 10, 0})

      state = ButtonController.get_state()
      assert state.last_sent_values[element.id] == 0.0
    end
  end

  describe "sequence mode" do
    setup do
      start_supervised!(ButtonController)

      {:ok, train} =
        TrainContext.create_train(%{
          name: "Test Train",
          identifiers: [%{identifier: "test_train"}]
        })

      {:ok, element} = TrainContext.create_element(train.id, %{name: "Door", type: :button})
      {:ok, device} = Hardware.create_device(%{name: "Test Device"})

      {:ok, input} =
        Hardware.create_input(device.id, %{pin: 15, input_type: :button, debounce: 20})

      # Create sequences - use longer delays for reliable task lifecycle testing
      {:ok, on_sequence} = TrainContext.create_sequence(train.id, %{name: "Door Open"})

      TrainContext.set_sequence_commands(on_sequence, [
        %{endpoint: "DoorKey.InputValue", value: 1.0, delay_ms: 100},
        %{endpoint: "DoorOpen.InputValue", value: 1.0, delay_ms: 0}
      ])

      {:ok, off_sequence} = TrainContext.create_sequence(train.id, %{name: "Door Close"})

      TrainContext.set_sequence_commands(off_sequence, [
        %{endpoint: "DoorClose.InputValue", value: 1.0, delay_ms: 0}
      ])

      %{
        train: train,
        element: element,
        input: input,
        on_sequence: on_sequence,
        off_sequence: off_sequence
      }
    end

    test "loads sequence info with binding", ctx do
      {:ok, _binding} =
        TrainContext.create_button_binding(ctx.element.id, ctx.input.id, %{
          mode: :sequence,
          on_sequence_id: ctx.on_sequence.id
        })

      send(Process.whereis(ButtonController), {:train_changed, ctx.train})

      state = ButtonController.get_state()
      binding_info = state.binding_lookup[ctx.input.id]

      assert binding_info.mode == :sequence
      assert binding_info.on_sequence != nil
      assert binding_info.on_sequence.id == ctx.on_sequence.id
      assert length(binding_info.on_sequence.commands) == 2
    end

    test "loads off_sequence for latching hardware", ctx do
      {:ok, _binding} =
        TrainContext.create_button_binding(ctx.element.id, ctx.input.id, %{
          mode: :sequence,
          hardware_type: :latching,
          on_sequence_id: ctx.on_sequence.id,
          off_sequence_id: ctx.off_sequence.id
        })

      send(Process.whereis(ButtonController), {:train_changed, ctx.train})

      state = ButtonController.get_state()
      binding_info = state.binding_lookup[ctx.input.id]

      assert binding_info.off_sequence != nil
      assert binding_info.off_sequence.id == ctx.off_sequence.id
    end

    test "tracks active button during sequence execution", ctx do
      {:ok, _binding} =
        TrainContext.create_button_binding(ctx.element.id, ctx.input.id, %{
          mode: :sequence,
          on_sequence_id: ctx.on_sequence.id
        })

      send(Process.whereis(ButtonController), {:train_changed, ctx.train})

      :sys.replace_state(Process.whereis(ButtonController), fn state ->
        %{state | input_lookup: Map.put(state.input_lookup, {"COM1", 15}, ctx.input.id)}
      end)

      # Press button
      send(Process.whereis(ButtonController), {:input_value_updated, "COM1", 15, 1})

      state = ButtonController.get_state()
      assert Map.has_key?(state.active_buttons, ctx.element.id)
      assert state.active_buttons[ctx.element.id].sequence_task != nil
    end

    test "clears active button when sequence completes", ctx do
      {:ok, _binding} =
        TrainContext.create_button_binding(ctx.element.id, ctx.input.id, %{
          mode: :sequence,
          on_sequence_id: ctx.on_sequence.id
        })

      send(Process.whereis(ButtonController), {:train_changed, ctx.train})

      :sys.replace_state(Process.whereis(ButtonController), fn state ->
        %{state | input_lookup: Map.put(state.input_lookup, {"COM1", 15}, ctx.input.id)}
      end)

      # Press button
      send(Process.whereis(ButtonController), {:input_value_updated, "COM1", 15, 1})
      task_pid = ButtonController.get_state().active_buttons[ctx.element.id].sequence_task
      ref = Process.monitor(task_pid)

      # The sequence (one command after a 100ms delay) finishes on its own.
      assert_receive {:DOWN, ^ref, :process, ^task_pid, _}, 1_000

      wait_until(fn ->
        not Map.has_key?(ButtonController.get_state().active_buttons, ctx.element.id)
      end)
    end

    test "a momentary release lets the sequence finish", ctx do
      {:ok, _binding} =
        TrainContext.create_button_binding(ctx.element.id, ctx.input.id, %{
          mode: :sequence,
          hardware_type: :momentary,
          on_sequence_id: ctx.on_sequence.id
        })

      send(Process.whereis(ButtonController), {:train_changed, ctx.train})

      :sys.replace_state(Process.whereis(ButtonController), fn state ->
        %{state | input_lookup: Map.put(state.input_lookup, {"COM1", 15}, ctx.input.id)}
      end)

      send(Process.whereis(ButtonController), {:input_value_updated, "COM1", 15, 1})
      state = ButtonController.get_state()
      task_pid = state.active_buttons[ctx.element.id].sequence_task
      ref = Process.monitor(task_pid)

      # A quick tap: released during the 100ms delay, before the second command.
      send(Process.whereis(ButtonController), {:input_value_updated, "COM1", 15, 0})
      ButtonController.get_state()
      assert Process.alive?(task_pid)

      # It exits normally once every command has run, not killed.
      assert_receive {:DOWN, ^ref, :process, ^task_pid, :normal}, 500
      state = ButtonController.get_state()
      refute Map.has_key?(state.active_buttons, ctx.element.id)
    end

    test "skips when no on_sequence configured", ctx do
      # Create binding with sequence, then we'll remove the sequence info to test the nil case
      {:ok, _binding} =
        TrainContext.create_button_binding(ctx.element.id, ctx.input.id, %{
          mode: :sequence,
          on_sequence_id: ctx.on_sequence.id
        })

      send(Process.whereis(ButtonController), {:train_changed, ctx.train})

      # Manually set on_sequence to nil in the binding lookup to test the nil case
      :sys.replace_state(Process.whereis(ButtonController), fn state ->
        binding_info = Map.get(state.binding_lookup, ctx.input.id)
        updated_binding = %{binding_info | on_sequence: nil}

        %{
          state
          | input_lookup: Map.put(state.input_lookup, {"COM1", 15}, ctx.input.id),
            binding_lookup: Map.put(state.binding_lookup, ctx.input.id, updated_binding)
        }
      end)

      # Press button
      send(Process.whereis(ButtonController), {:input_value_updated, "COM1", 15, 1})

      # Should skip - no active button created
      state = ButtonController.get_state()
      refute Map.has_key?(state.active_buttons, ctx.element.id)
    end

    test "a momentary press while the sequence runs is ignored", ctx do
      {:ok, _binding} =
        TrainContext.create_button_binding(ctx.element.id, ctx.input.id, %{
          mode: :sequence,
          hardware_type: :momentary,
          on_sequence_id: ctx.on_sequence.id
        })

      send(Process.whereis(ButtonController), {:train_changed, ctx.train})

      :sys.replace_state(Process.whereis(ButtonController), fn state ->
        %{state | input_lookup: Map.put(state.input_lookup, {"COM1", 15}, ctx.input.id)}
      end)

      send(Process.whereis(ButtonController), {:input_value_updated, "COM1", 15, 1})
      state = ButtonController.get_state()
      first_task_pid = state.active_buttons[ctx.element.id].sequence_task

      # Release and press again before the first run completes
      send(Process.whereis(ButtonController), {:input_value_updated, "COM1", 15, 0})
      send(Process.whereis(ButtonController), {:input_value_updated, "COM1", 15, 1})
      state = ButtonController.get_state()

      assert Process.alive?(first_task_pid)
      assert state.active_buttons[ctx.element.id].sequence_task == first_task_pid
    end

    test "sequence task is cancelled on train change", ctx do
      {:ok, _binding} =
        TrainContext.create_button_binding(ctx.element.id, ctx.input.id, %{
          mode: :sequence,
          on_sequence_id: ctx.on_sequence.id
        })

      send(Process.whereis(ButtonController), {:train_changed, ctx.train})

      :sys.replace_state(Process.whereis(ButtonController), fn state ->
        %{state | input_lookup: Map.put(state.input_lookup, {"COM1", 15}, ctx.input.id)}
      end)

      # Press button to start sequence
      send(Process.whereis(ButtonController), {:input_value_updated, "COM1", 15, 1})

      state = ButtonController.get_state()
      task_pid = state.active_buttons[ctx.element.id].sequence_task
      assert Process.alive?(task_pid)

      ref = Process.monitor(task_pid)

      # Change train (deactivate)
      send(Process.whereis(ButtonController), {:train_changed, nil})

      # Task should be killed
      assert_receive {:DOWN, ^ref, :process, ^task_pid, :killed}, 1_000

      state = ButtonController.get_state()
      assert state.active_buttons == %{}
    end

    test "a sequence with a long delay is cancelled on reload", ctx do
      {:ok, long_sequence} = TrainContext.create_sequence(ctx.train.id, %{name: "Long Delay"})

      TrainContext.set_sequence_commands(long_sequence, [
        %{endpoint: "First.InputValue", value: 1.0, delay_ms: 5000},
        %{endpoint: "Second.InputValue", value: 1.0, delay_ms: 0}
      ])

      {:ok, _binding} =
        TrainContext.create_button_binding(ctx.element.id, ctx.input.id, %{
          mode: :sequence,
          hardware_type: :momentary,
          on_sequence_id: long_sequence.id
        })

      send(Process.whereis(ButtonController), {:train_changed, ctx.train})

      :sys.replace_state(Process.whereis(ButtonController), fn state ->
        %{state | input_lookup: Map.put(state.input_lookup, {"COM1", 15}, ctx.input.id)}
      end)

      send(Process.whereis(ButtonController), {:input_value_updated, "COM1", 15, 1})
      state = ButtonController.get_state()
      task_pid = state.active_buttons[ctx.element.id].sequence_task
      ref = Process.monitor(task_pid)

      ButtonController.reload_bindings()
      assert_receive {:DOWN, ^ref, :process, ^task_pid, :killed}, 200

      state = ButtonController.get_state()
      refute Map.has_key?(state.active_buttons, ctx.element.id)
    end

    test "ignores stale sequence_complete messages", ctx do
      {:ok, _binding} =
        TrainContext.create_button_binding(ctx.element.id, ctx.input.id, %{
          mode: :sequence,
          on_sequence_id: ctx.on_sequence.id
        })

      send(Process.whereis(ButtonController), {:train_changed, ctx.train})

      # Send a stale sequence_complete message (for an element not in active_buttons)
      send(Process.whereis(ButtonController), {:sequence_complete, 999_999})

      # Controller should still be running and not crash
      state = ButtonController.get_state()
      assert state.active_train.id == ctx.train.id
    end
  end

  describe "device reconnects" do
    setup :set_mimic_global

    test "subscribes to each port once across a disconnect and reconnect" do
      test_pid = self()

      Mimic.stub(Trenino.Hardware.ConfigurationManager, :subscribe_input_values, fn port ->
        send(test_pid, {:subscribed, port})
        :ok
      end)

      {:ok, device} = Hardware.create_device(%{name: "Reconnect Device"})

      {:ok, _input} =
        Hardware.create_input(device.id, %{pin: 5, input_type: :button, debounce: 20})

      device_conn = %DeviceConnection{
        port: "/dev/cu.usbmodem#{System.unique_integer([:positive])}",
        status: :connected,
        device_config_id: device.config_id
      }

      port = device_conn.port

      Mimic.stub(Trenino.Serial.Connection, :subscribe, fn -> :ok end)
      Mimic.stub(Trenino.Serial.Connection, :list_devices, fn -> [device_conn] end)
      controller = start_supervised!(ButtonController)
      ButtonController.get_state()
      assert_received {:subscribed, ^port}

      Mimic.stub(Trenino.Serial.Connection, :list_devices, fn -> [] end)
      send(controller, {:devices_updated, []})
      ButtonController.get_state()

      Mimic.stub(Trenino.Serial.Connection, :list_devices, fn -> [device_conn] end)
      send(controller, {:devices_updated, [device_conn]})
      state = ButtonController.get_state()

      refute_received {:subscribed, ^port}
      assert MapSet.member?(state.subscribed_ports, port)
    end
  end

  describe "state held at connect" do
    setup :set_mimic_global

    test "replays a held switch for simple bindings only" do
      {:ok, train} =
        TrainContext.create_train(%{name: "Replay", identifiers: [%{identifier: "replay"}]})

      {:ok, light} = TrainContext.create_element(train.id, %{name: "Light", type: :button})
      {:ok, door} = TrainContext.create_element(train.id, %{name: "Door", type: :button})
      {:ok, device} = Hardware.create_device(%{name: "Replay Device"})

      {:ok, light_in} =
        Hardware.create_input(device.id, %{pin: 5, input_type: :button, debounce: 20})

      {:ok, door_in} =
        Hardware.create_input(device.id, %{pin: 6, input_type: :button, debounce: 20})

      {:ok, _} =
        TrainContext.create_button_binding(light.id, light_in.id, %{
          endpoint: "Light.InputValue",
          mode: :simple,
          on_value: 1.0,
          off_value: 0.0
        })

      {:ok, seq} = TrainContext.create_sequence(train.id, %{name: "Open"})
      TrainContext.set_sequence_commands(seq, [%{endpoint: "Door.InputValue", value: 1.0}])

      {:ok, _} =
        TrainContext.create_button_binding(door.id, door_in.id, %{
          mode: :sequence,
          on_sequence_id: seq.id
        })

      port = "/dev/cu.replay#{System.unique_integer([:positive])}"

      device_conn = %DeviceConnection{
        port: port,
        status: :connected,
        device_config_id: device.config_id
      }

      Mimic.stub(Trenino.Hardware.ConfigurationManager, :subscribe_input_values, fn _ -> :ok end)

      Mimic.stub(Trenino.Hardware.ConfigurationManager, :get_input_values, fn ^port ->
        %{5 => 1, 6 => 1}
      end)

      Mimic.stub(Trenino.Serial.Connection, :subscribe, fn -> :ok end)
      # The device connects before any train is active: its presses are
      # dropped then and applied when the train loads.
      Mimic.stub(Trenino.Serial.Connection, :list_devices, fn -> [] end)
      controller = start_supervised!(ButtonController)

      Mimic.stub(Trenino.Serial.Connection, :list_devices, fn -> [device_conn] end)
      send(controller, {:devices_updated, [device_conn]})
      assert ButtonController.get_state().last_sent_values == %{}

      send(controller, {:train_changed, train})
      state = ButtonController.get_state()

      assert state.last_sent_values[light.id] == 1.0
      refute Map.has_key?(state.active_buttons, door.id)

      # Saving a binding reloads without re-sending the held switch.
      ButtonController.reload_bindings()
      assert ButtonController.get_state().last_sent_values == %{}

      # An edited train announced again is not a new train either.
      send(controller, {:train_changed, %{train | name: "Replay edited"}})
      assert ButtonController.get_state().last_sent_values == %{}
    end
  end

  defp wait_until(fun, attempts \\ 100)
  defp wait_until(_fun, 0), do: flunk("condition never became true")

  defp wait_until(fun, attempts) do
    unless fun.() do
      Process.sleep(10)
      wait_until(fun, attempts - 1)
    end
  end
end
