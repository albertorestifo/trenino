defmodule Trenino.Hardware.InputDetectionSessionTest do
  use Trenino.DataCase, async: false

  alias Trenino.Hardware
  alias Trenino.Hardware.InputDetectionSession

  @test_port "test_port"
  @input_values_topic "hardware:input_values"

  # Helper to broadcast a simulated hardware input event
  defp broadcast_input(port, pin, value) do
    Phoenix.PubSub.broadcast(
      Trenino.PubSub,
      "#{@input_values_topic}:#{port}",
      {:input_value_updated, port, pin, value}
    )
  end

  describe "start/2" do
    test "starts successfully with valid options" do
      assert {:ok, pid} = InputDetectionSession.start(self(), input_type: :any)
      assert is_pid(pid)
      InputDetectionSession.stop(pid)
    end

    test "stops the session when stop/1 is called" do
      {:ok, pid} = InputDetectionSession.start(self(), input_type: :any)
      assert Process.alive?(pid)
      InputDetectionSession.stop(pid)
      refute Process.alive?(pid)
    end
  end

  describe "button detection" do
    setup do
      {:ok, device} = Hardware.create_device(%{name: "Test Device"})

      {:ok, button} =
        Hardware.create_input(device.id, %{pin: 5, input_type: :button, debounce: 50})

      {:ok, pid} = InputDetectionSession.start(self(), input_type: :button, timeout_ms: 5_000)

      on_exit(fn ->
        try do
          InputDetectionSession.stop(pid)
        catch
          :exit, _ -> :ok
        end
      end)

      %{device: device, button: button, pid: pid}
    end

    test "detects button press (0 to 1)", %{button: button} do
      # Establish baseline
      broadcast_input(@test_port, button.pin, 0)
      # Trigger change
      broadcast_input(@test_port, button.pin, 1)

      assert_receive {:input_detected, detection}, 1_000
      assert detection.pin == button.pin
      assert detection.input_type == :button
      assert detection.value == 1
    end

    test "detects button release (1 to 0)", %{button: button} do
      # Establish baseline
      broadcast_input(@test_port, button.pin, 1)
      # Trigger change
      broadcast_input(@test_port, button.pin, 0)

      assert_receive {:input_detected, detection}, 1_000
      assert detection.pin == button.pin
      assert detection.input_type == :button
      assert detection.value == 0
    end

    test "includes input metadata in detection", %{device: device, button: button} do
      broadcast_input(@test_port, button.pin, 0)
      broadcast_input(@test_port, button.pin, 1)

      assert_receive {:input_detected, detection}, 1_000
      assert detection.input_id == button.id
      assert detection.pin == button.pin
      assert detection.input_type == :button
      assert detection.name == button.name
      assert detection.device_id == device.id
      assert detection.device_name == device.name
    end

    test "does not trigger on same value repeated", %{button: button, pid: pid} do
      broadcast_input(@test_port, button.pin, 0)
      broadcast_input(@test_port, button.pin, 0)

      # The session handles inputs in order, so once it answers it has seen them all.
      :sys.get_state(pid)
      refute_received {:input_detected, _}
    end

    test "does not detect analog inputs when filtering for buttons", %{device: device, pid: pid} do
      {:ok, analog} =
        Hardware.create_input(device.id, %{pin: 10, input_type: :analog})

      broadcast_input(@test_port, analog.pin, 0)
      broadcast_input(@test_port, analog.pin, 1023)

      # The session handles inputs in order, so once it answers it has seen them all.
      :sys.get_state(pid)
      refute_received {:input_detected, _}
    end
  end

  describe "analog detection" do
    setup do
      {:ok, device} = Hardware.create_device(%{name: "Test Device"})

      {:ok, analog} =
        Hardware.create_input(device.id, %{pin: 10, input_type: :analog})

      {:ok, pid} = InputDetectionSession.start(self(), input_type: :analog, timeout_ms: 5_000)

      on_exit(fn ->
        try do
          InputDetectionSession.stop(pid)
        catch
          :exit, _ -> :ok
        end
      end)

      %{device: device, analog: analog, pid: pid}
    end

    test "detects analog change above threshold", %{analog: analog} do
      # Establish baseline at 500
      broadcast_input(@test_port, analog.pin, 500)
      # Move by more than 50 units
      broadcast_input(@test_port, analog.pin, 600)

      assert_receive {:input_detected, detection}, 1_000
      assert detection.pin == analog.pin
      assert detection.input_type == :analog
      assert detection.value == 600
    end

    test "does not detect small analog change below threshold", %{analog: analog, pid: pid} do
      broadcast_input(@test_port, analog.pin, 500)
      # Change of 30 is below threshold of 50
      broadcast_input(@test_port, analog.pin, 530)

      # The session handles inputs in order, so once it answers it has seen them all.
      :sys.get_state(pid)
      refute_received {:input_detected, _}
    end

    test "detects analog change in negative direction", %{analog: analog} do
      broadcast_input(@test_port, analog.pin, 500)
      broadcast_input(@test_port, analog.pin, 430)

      assert_receive {:input_detected, detection}, 1_000
      assert detection.pin == analog.pin
      assert detection.value == 430
    end

    test "does not detect button inputs when filtering for analog", %{device: device, pid: pid} do
      {:ok, button} =
        Hardware.create_input(device.id, %{pin: 5, input_type: :button, debounce: 50})

      broadcast_input(@test_port, button.pin, 0)
      broadcast_input(@test_port, button.pin, 1)

      # The session handles inputs in order, so once it answers it has seen them all.
      :sys.get_state(pid)
      refute_received {:input_detected, _}
    end
  end

  describe "magnetic angle sensor detection" do
    setup do
      {:ok, device} = Hardware.create_device(%{name: "Angle Device"})

      {:ok, sensor} =
        Hardware.create_input(device.id, %{
          input_type: :analog,
          sensor: :mt6701,
          i2c_address: 0x06
        })

      {:ok, pid} = InputDetectionSession.start(self(), input_type: :analog, timeout_ms: 5_000)

      on_exit(fn ->
        try do
          InputDetectionSession.stop(pid)
        catch
          :exit, _ -> :ok
        end
      end)

      %{sensor: sensor, pid: pid}
    end

    test "ignores a move under 3 degrees, which is more than 50 counts", %{
      sensor: sensor,
      pid: pid
    } do
      broadcast_input(@test_port, sensor.pin, 8000)
      broadcast_input(@test_port, sensor.pin, 8120)

      # The session handles inputs in order, so once it answers it has seen them all.
      :sys.get_state(pid)
      refute_received {:input_detected, _}
    end

    test "ignores jitter across the 16383/0 point", %{sensor: sensor, pid: pid} do
      broadcast_input(@test_port, sensor.pin, 16_380)
      broadcast_input(@test_port, sensor.pin, 3)

      # The session handles inputs in order, so once it answers it has seen them all.
      :sys.get_state(pid)
      refute_received {:input_detected, _}
    end

    test "detects a move over 3 degrees, also across 0", %{sensor: sensor} do
      broadcast_input(@test_port, sensor.pin, 16_300)
      broadcast_input(@test_port, sensor.pin, 100)

      assert_receive {:input_detected, detection}, 1_000
      assert detection.pin == sensor.pin
      assert detection.value == 100
    end
  end

  describe "any input type detection" do
    setup do
      {:ok, device} = Hardware.create_device(%{name: "Test Device"})

      {:ok, button} =
        Hardware.create_input(device.id, %{pin: 5, input_type: :button, debounce: 50})

      {:ok, analog} =
        Hardware.create_input(device.id, %{pin: 10, input_type: :analog})

      {:ok, pid} = InputDetectionSession.start(self(), input_type: :any, timeout_ms: 5_000)

      on_exit(fn ->
        try do
          InputDetectionSession.stop(pid)
        catch
          :exit, _ -> :ok
        end
      end)

      %{device: device, button: button, analog: analog, pid: pid}
    end

    test "detects button inputs", %{button: button} do
      broadcast_input(@test_port, button.pin, 0)
      broadcast_input(@test_port, button.pin, 1)

      assert_receive {:input_detected, detection}, 1_000
      assert detection.pin == button.pin
      assert detection.input_type == :button
    end

    test "detects analog inputs", %{analog: analog} do
      broadcast_input(@test_port, analog.pin, 500)
      broadcast_input(@test_port, analog.pin, 600)

      assert_receive {:input_detected, detection}, 1_000
      assert detection.pin == analog.pin
      assert detection.input_type == :analog
    end
  end

  describe "timeout" do
    test "sends detection_timeout after configured timeout" do
      {:ok, pid} = InputDetectionSession.start(self(), input_type: :any, timeout_ms: 100)
      ref = Process.monitor(pid)

      assert_receive {:detection_timeout}, 500
      assert_receive {:DOWN, ^ref, :process, ^pid, :normal}, 500
    end

    test "uses default timeout of 60 seconds when not specified" do
      # We can't wait 60 seconds, so just verify the session is still alive after a short wait
      {:ok, pid} = InputDetectionSession.start(self(), input_type: :any)

      refute_receive {:detection_timeout}, 100
      assert Process.alive?(pid)

      InputDetectionSession.stop(pid)
    end
  end

  describe "callback_pid monitoring" do
    test "stops when callback_pid dies" do
      callback_pid =
        spawn(fn ->
          receive do
            :die -> :ok
          end
        end)

      {:ok, session_pid} = InputDetectionSession.start(callback_pid, input_type: :any)
      assert Process.alive?(session_pid)

      ref = Process.monitor(session_pid)
      send(callback_pid, :die)

      # The session notices the monitor and stops.
      assert_receive {:DOWN, ^ref, :process, ^session_pid, _}, 1_000
    end
  end

  describe "unknown pin" do
    setup do
      {:ok, pid} = InputDetectionSession.start(self(), input_type: :any, timeout_ms: 5_000)

      on_exit(fn ->
        try do
          InputDetectionSession.stop(pid)
        catch
          :exit, _ -> :ok
        end
      end)

      %{pid: pid}
    end

    test "ignores events for pins not in any device configuration", %{pid: pid} do
      # Pin 99 is not configured in any device
      broadcast_input(@test_port, 99, 0)
      broadcast_input(@test_port, 99, 1)

      # The session handles inputs in order, so once it answers it has seen them all.
      :sys.get_state(pid)
      refute_received {:input_detected, _}
    end
  end
end
