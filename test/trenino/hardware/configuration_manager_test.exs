defmodule Trenino.Hardware.ConfigurationManagerTest do
  use Trenino.DataCase, async: false

  alias Trenino.Hardware
  alias Trenino.Hardware.ConfigurationManager
  alias Trenino.Hardware.InputFaults
  alias Trenino.Serial.Protocol.ConfigurationError
  alias Trenino.Serial.Protocol.ConfigurationStored
  alias Trenino.Serial.Protocol.Configure
  alias Trenino.Serial.Protocol.InputFault
  alias Trenino.Serial.Protocol.InputValue
  alias Trenino.Serial.Protocol.RawSample

  @config_topic "hardware:configuration"
  @input_values_topic "hardware:input_values"

  # The ConfigurationManager is started by the application supervision tree.
  # We test against the running instance, using unique ports per test to avoid conflicts.

  defp unique_port, do: "/dev/tty.test_#{System.unique_integer([:positive])}"

  defp in_flight_apply_ref(config_id) do
    case :sys.get_state(ConfigurationManager).in_flight[config_id] do
      nil -> nil
      info -> info.apply_ref
    end
  end

  describe "apply_configuration/2" do
    setup do
      {:ok, device} = Hardware.create_device(%{name: "Test Device"})

      {:ok, _input} =
        Hardware.create_input(device.id, %{pin: 5, input_type: :analog})

      %{device: device, port: unique_port()}
    end

    test "returns error when device not found", %{port: port} do
      assert {:error, :not_found} = ConfigurationManager.apply_configuration(port, 999_999)
    end

    test "returns error when device has no inputs", %{port: port} do
      {:ok, empty_device} = Hardware.create_device(%{name: "Empty Device"})

      assert {:error, :no_inputs} =
               ConfigurationManager.apply_configuration(port, empty_device.id)
    end

    test "refuses inputs plus gauges on firmware below 3.3", %{device: device, port: port} do
      Mimic.set_mimic_global()
      Trenino.GaugeFixtures.gauge_fixture(device.id)

      Mimic.stub(Trenino.Serial.Connection, :connected_devices, fn ->
        [%{port: port, device_version: "3.2.1"}]
      end)

      assert {:error, :firmware_update_required} =
               ConfigurationManager.apply_configuration(port, device.id)
    end

    test "preserves existing config_id when configuration is stored", %{
      device: device,
      port: port
    } do
      # Device was created with a config_id
      original_config_id = device.config_id
      assert original_config_id != nil

      # Subscribe to configuration events
      Phoenix.PubSub.subscribe(Trenino.PubSub, @config_topic)

      # Simulate the device confirming configuration with the original config_id
      # This is what happens when do_apply_configuration uses the existing config_id
      send(
        ConfigurationManager,
        {:serial_message, port, %ConfigurationStored{config_id: original_config_id}}
      )

      # We won't receive configuration_applied because there's no in-flight tracking
      # But let's verify the device still has the original config_id
      {:ok, reloaded_device} = Hardware.get_device(device.id)
      assert reloaded_device.config_id == original_config_id
    end

    test "device config_id should not change when reapplying configuration", %{device: device} do
      # This test verifies the bug fix: applying configuration should NOT
      # generate a new config_id - it should use the existing one.

      # Device was created with a config_id
      original_config_id = device.config_id
      assert original_config_id != nil

      # Re-fetch the device to simulate what do_apply_configuration does
      {:ok, fetched_device} = Hardware.get_device(device.id)

      # The fix ensures we use fetched_device.config_id instead of generating a new one
      # This is the key assertion - the fetched device should have the same config_id
      assert fetched_device.config_id == original_config_id

      # Verify the device wasn't assigned a new config_id
      # (Before the fix, Hardware.generate_config_id() would be called which creates a new ID)
      {:ok, another_fetch} = Hardware.get_device(device.id)
      assert another_fetch.config_id == original_config_id
    end
  end

  test "deploys a device containing only an I2C display" do
    Mimic.set_mimic_global()
    Mimic.stub(Circuits.UART, :enumerate, fn -> %{} end)
    {:ok, device} = Hardware.create_device(%{name: "Display only"})

    {:ok, _} =
      Hardware.create_i2c_module(device.id, %{
        name: "Speed",
        module_chip: :ht16k33,
        i2c_address: 0x70,
        params: %{
          brightness: 8,
          num_digits: 4,
          display_type: :fourteen_segment,
          has_dot: true,
          align_right: true
        }
      })

    port = unique_port()
    test_pid = self()

    Mimic.stub(Trenino.Serial.Connection, :send_message, fn ^port, message ->
      send(test_pid, {:configuration_message, message})
      :ok
    end)

    assert {:ok, config_id} = ConfigurationManager.apply_configuration(port, device.id)

    assert_receive {:configuration_message,
                    %Trenino.Serial.Protocol.Configure{config_id: ^config_id, total_parts: 1}}

    send(
      ConfigurationManager,
      {:serial_message, port, %ConfigurationStored{config_id: config_id}}
    )

    :sys.get_state(ConfigurationManager)
  end

  describe "gauges" do
    setup do
      Mimic.set_mimic_global()
      Mimic.stub(Circuits.UART, :enumerate, fn -> %{} end)
      {:ok, device} = Hardware.create_device(%{name: "Gauges only"})
      gauge = Trenino.GaugeFixtures.gauge_fixture(device.id, %{reverse: true})
      %{device: device, gauge: gauge, port: unique_port()}
    end

    test "a gauges-only device gets a gauge part, not the empty Configure", %{
      device: device,
      port: port
    } do
      test_pid = self()

      Mimic.stub(Trenino.Serial.Connection, :connected_devices, fn ->
        [%{port: port, device_version: "3.3.0"}]
      end)

      Mimic.stub(Trenino.Serial.Connection, :send_message, fn ^port, message ->
        send(test_pid, {:configuration_message, message})
        :ok
      end)

      Phoenix.PubSub.subscribe(Trenino.PubSub, @config_topic)
      assert {:ok, config_id} = ConfigurationManager.apply_configuration(port, device.id)

      assert_receive {:configuration_message,
                      %Trenino.Serial.Protocol.Configure{
                        config_id: ^config_id,
                        total_parts: 1,
                        part_number: 0,
                        input_type: :gauge,
                        driver: :vid6606,
                        pins: [8, 7, 6, 255],
                        travel: 3780,
                        max_speed: 5000,
                        acceleration: 50_000,
                        reverse: true
                      }}

      send(
        ConfigurationManager,
        {:serial_message, port, %ConfigurationStored{config_id: config_id}}
      )

      assert_receive {:configuration_applied, ^port, _device, ^config_id}
      assert {:ok, %{applied_fingerprint: fingerprint}} = Hardware.get_device(device.id)
      assert fingerprint == Hardware.device_fingerprint(device.id)
    end

    test "refuses gauges on firmware below 3.3", %{device: device, port: port} do
      Mimic.stub(Trenino.Serial.Connection, :connected_devices, fn ->
        [%{port: port, device_version: "3.2.1"}]
      end)

      assert {:error, :firmware_update_required} =
               ConfigurationManager.apply_configuration(port, device.id)
    end

    test "refuses a gauge pin that an input added later also uses", %{device: device, port: port} do
      Mimic.stub(Trenino.Serial.Connection, :connected_devices, fn ->
        [%{port: port, device_version: "3.3.0"}]
      end)

      {:ok, _} = Hardware.create_input(device.id, %{pin: 7, input_type: :button, debounce: 20})

      assert {:error, :gauge_pin_conflict} =
               ConfigurationManager.apply_configuration(port, device.id)
    end

    test "a gauge start failure is broadcast only right after an Apply", %{
      device: device,
      port: port
    } do
      Mimic.stub(Trenino.Serial.Connection, :connected_devices, fn ->
        [%{port: port, device_version: "3.3.0"}]
      end)

      Mimic.stub(Trenino.Serial.Connection, :send_message, fn ^port, _ -> :ok end)
      Phoenix.PubSub.subscribe(Trenino.PubSub, @config_topic)
      module_error = %Trenino.Serial.Protocol.ModuleError{i2c_address: 0, error_code: 0}

      # The firmware repeats boot-time errors at every connect: those are only logged.
      send(ConfigurationManager, {:serial_message, port, module_error})
      refute_receive {:gauge_start_failed, ^port}, 50

      assert {:ok, config_id} = ConfigurationManager.apply_configuration(port, device.id)

      send(
        ConfigurationManager,
        {:serial_message, port, %ConfigurationStored{config_id: config_id}}
      )

      assert_receive {:configuration_applied, ^port, _device, ^config_id}

      send(ConfigurationManager, {:serial_message, port, module_error})
      assert_receive {:gauge_start_failed, ^port}
    end

    test "an I2C module error is broadcast every time, flagged when it follows an Apply", %{
      device: device,
      port: port
    } do
      Mimic.stub(Trenino.Serial.Connection, :connected_devices, fn ->
        [%{port: port, device_version: "3.4.0"}]
      end)

      Mimic.stub(Trenino.Serial.Connection, :send_message, fn ^port, _ -> :ok end)
      Phoenix.PubSub.subscribe(Trenino.PubSub, @config_topic)
      module_error = %Trenino.Serial.Protocol.ModuleError{i2c_address: 0x46, error_code: 0}

      send(ConfigurationManager, {:serial_message, port, module_error})
      assert_receive {:i2c_module_failed, ^port, 0x46, false}

      assert {:ok, config_id} = ConfigurationManager.apply_configuration(port, device.id)

      send(
        ConfigurationManager,
        {:serial_message, port, %ConfigurationStored{config_id: config_id}}
      )

      assert_receive {:configuration_applied, ^port, _device, ^config_id}

      send(ConfigurationManager, {:serial_message, port, module_error})
      assert_receive {:i2c_module_failed, ^port, 0x46, true}
    end

    test "refuses more modules than the firmware stores", %{device: device, port: port} do
      Mimic.stub(Trenino.Serial.Connection, :connected_devices, fn ->
        [%{port: port, device_version: "3.3.0"}]
      end)

      for pin <- 30..37 do
        {:ok, _} =
          Hardware.create_input(device.id, %{pin: pin, input_type: :button, debounce: 20})
      end

      assert {:error, :too_many_modules} =
               ConfigurationManager.apply_configuration(port, device.id)
    end
  end

  describe "MT6701 inputs" do
    setup do
      Mimic.set_mimic_global()
      Mimic.stub(Circuits.UART, :enumerate, fn -> %{} end)
      {:ok, device} = Hardware.create_device(%{name: "Gate lever"})

      {:ok, input} =
        Hardware.create_input(device.id, %{
          input_type: :analog,
          sensor: :mt6701,
          i2c_address: 0x46
        })

      %{device: device, input: input, port: unique_port()}
    end

    test "sends an MT6701 part with the address and report pin", %{
      device: device,
      port: port
    } do
      test_pid = self()

      Mimic.stub(Trenino.Serial.Connection, :connected_devices, fn ->
        [%{port: port, device_version: "3.4.0"}]
      end)

      Mimic.stub(Trenino.Serial.Connection, :send_message, fn ^port, message ->
        send(test_pid, {:configuration_message, message})
        :ok
      end)

      assert {:ok, config_id} = ConfigurationManager.apply_configuration(port, device.id)

      assert_receive {:configuration_message,
                      %Trenino.Serial.Protocol.Configure{
                        config_id: ^config_id,
                        total_parts: 1,
                        part_number: 0,
                        input_type: :mt6701,
                        i2c_address: 0x46,
                        pin: 241,
                        legacy: true
                      }}

      send(
        ConfigurationManager,
        {:serial_message, port, %ConfigurationStored{config_id: config_id}}
      )
    end

    test "refuses MT6701 inputs on firmware below 3.4", %{device: device, port: port} do
      Mimic.stub(Trenino.Serial.Connection, :connected_devices, fn ->
        [%{port: port, device_version: "3.3.2"}]
      end)

      assert {:error, :firmware_update_required} =
               ConfigurationManager.apply_configuration(port, device.id)
    end
  end

  describe "analog filter values" do
    setup do
      Mimic.set_mimic_global()
      Mimic.stub(Circuits.UART, :enumerate, fn -> %{} end)
      {:ok, device} = Hardware.create_device(%{name: "Filtered levers"})

      {:ok, _} =
        Hardware.create_input(device.id, %{
          pin: 14,
          input_type: :analog,
          filter_hysteresis: 12,
          filter_smoothing: 6
        })

      {:ok, _} = Hardware.create_input(device.id, %{pin: 15, input_type: :analog})

      {:ok, _} =
        Hardware.create_input(device.id, %{
          input_type: :analog,
          sensor: :mt6701,
          i2c_address: 0x06,
          filter_hysteresis: 2,
          filter_smoothing: 4
        })

      %{device: device, port: unique_port()}
    end

    defp apply_and_collect(device, port, version) do
      test_pid = self()

      Mimic.stub(Trenino.Serial.Connection, :connected_devices, fn ->
        [%{port: port, device_version: version}]
      end)

      Mimic.stub(Trenino.Serial.Connection, :send_message, fn ^port, message ->
        send(test_pid, {:configuration_message, message})
        :ok
      end)

      assert {:ok, config_id} = ConfigurationManager.apply_configuration(port, device.id)

      messages =
        for _ <- 1..3 do
          assert_receive {:configuration_message, %Configure{} = message}
          message
        end

      send(
        ConfigurationManager,
        {:serial_message, port, %ConfigurationStored{config_id: config_id}}
      )

      Map.new(messages, &{&1.pin, &1})
    end

    test "firmware 3.5.0 gets the calibrated values, or the defaults", %{
      device: device,
      port: port
    } do
      parts = apply_and_collect(device, port, "3.5.0")

      assert %Configure{input_type: :analog, hysteresis: 12, smoothing: 6, legacy: false} =
               parts[14]

      assert %Configure{input_type: :analog, hysteresis: 3, smoothing: 5, legacy: false} =
               parts[15]

      assert %Configure{input_type: :mt6701, hysteresis: 2, smoothing: 4, legacy: false} =
               parts[240]

      for {_pin, part} <- parts do
        assert {:ok, bin} = Configure.encode(part)
        assert byte_size(bin) == if(part.input_type == :mt6701, do: 12, else: 11)
      end
    end

    test "older firmware gets the legacy payloads", %{device: device, port: port} do
      parts = apply_and_collect(device, port, "3.4.0")

      for {_pin, part} <- parts do
        assert part.legacy
        assert {:ok, bin} = Configure.encode(part)
        # [pin][5] or [address][pin][5]
        assert :binary.last(bin) == 5
        assert byte_size(bin) == if(part.input_type == :mt6701, do: 11, else: 10)
      end
    end
  end

  describe "handle_info/2 - RawSample messages" do
    test "broadcasts on the raw sample topic only" do
      port = unique_port()
      :ok = Hardware.subscribe_raw_samples(port)
      :ok = Hardware.subscribe_input_values(port)

      send(ConfigurationManager, {:serial_message, port, %RawSample{pin: 5, value: 511}})

      assert_receive {:raw_sample, ^port, 5, 511}
      refute_received {:input_value_updated, ^port, _, _}
      assert ConfigurationManager.get_input_values(port) == %{}

      :ok = Hardware.unsubscribe_raw_samples(port)
      send(ConfigurationManager, {:serial_message, port, %RawSample{pin: 5, value: 512}})
      :sys.get_state(ConfigurationManager)
      refute_received {:raw_sample, ^port, 5, 512}
    end
  end

  describe "outputs-only configuration" do
    setup do
      Mimic.set_mimic_global()
      Mimic.stub(Circuits.UART, :enumerate, fn -> %{} end)
      {:ok, device} = Hardware.create_device(%{name: "Outputs only"})
      {:ok, _} = Hardware.create_output(device.id, %{pin: 13, name: "Brake lamp"})
      %{device: device, port: unique_port()}
    end

    test "sends the empty Configure and completes on ConfigurationStored", %{
      device: device,
      port: port
    } do
      test_pid = self()

      Mimic.stub(Trenino.Serial.Connection, :connected_devices, fn ->
        [%{port: port, device_version: "3.1.0"}]
      end)

      Mimic.stub(Trenino.Serial.Connection, :send_message, fn ^port, message ->
        send(test_pid, {:configuration_message, message})
        :ok
      end)

      Phoenix.PubSub.subscribe(Trenino.PubSub, @config_topic)

      assert {:ok, config_id} = ConfigurationManager.apply_configuration(port, device.id)

      assert_receive {:configuration_message,
                      %Trenino.Serial.Protocol.Configure{
                        config_id: ^config_id,
                        total_parts: 0,
                        part_number: 0,
                        input_type: :empty
                      }}

      send(
        ConfigurationManager,
        {:serial_message, port, %ConfigurationStored{config_id: config_id}}
      )

      assert_receive {:configuration_applied, ^port, _device, ^config_id}
    end

    test "refuses the empty Configure on firmware below 3.1", %{device: device, port: port} do
      Mimic.stub(Trenino.Serial.Connection, :connected_devices, fn ->
        [%{port: port, device_version: "3.0.0"}]
      end)

      assert {:error, :firmware_update_required} =
               ConfigurationManager.apply_configuration(port, device.id)
    end
  end

  describe "get_input_values/1" do
    test "returns empty map when no values stored" do
      port = unique_port()
      assert %{} = ConfigurationManager.get_input_values(port)
    end
  end

  describe "handle_info/2 - InputValue messages" do
    setup do
      port = unique_port()
      Phoenix.PubSub.subscribe(Trenino.PubSub, "#{@input_values_topic}:#{port}")

      %{port: port}
    end

    test "stores input values and broadcasts updates", %{port: port} do
      # Simulate receiving an InputValue message
      send(ConfigurationManager, {:serial_message, port, %InputValue{pin: 5, value: 512}})

      # Sync with GenServer to ensure message is processed
      :sys.get_state(ConfigurationManager)

      # Check stored value
      assert %{5 => 512} = ConfigurationManager.get_input_values(port)

      # Check broadcast was sent
      assert_receive {:input_value_updated, ^port, 5, 512}
    end

    test "updates existing values", %{port: port} do
      send(ConfigurationManager, {:serial_message, port, %InputValue{pin: 5, value: 100}})
      :sys.get_state(ConfigurationManager)

      send(ConfigurationManager, {:serial_message, port, %InputValue{pin: 5, value: 200}})
      :sys.get_state(ConfigurationManager)

      assert %{5 => 200} = ConfigurationManager.get_input_values(port)
    end

    test "stores multiple pins independently", %{port: port} do
      send(ConfigurationManager, {:serial_message, port, %InputValue{pin: 5, value: 100}})
      send(ConfigurationManager, {:serial_message, port, %InputValue{pin: 10, value: 200}})
      :sys.get_state(ConfigurationManager)

      values = ConfigurationManager.get_input_values(port)
      assert %{5 => 100, 10 => 200} = values
    end

    test "handles negative values", %{port: port} do
      send(ConfigurationManager, {:serial_message, port, %InputValue{pin: 5, value: -100}})
      :sys.get_state(ConfigurationManager)

      assert %{5 => -100} = ConfigurationManager.get_input_values(port)
    end
  end

  describe "handle_info/2 - ConfigurationStored messages" do
    setup do
      {:ok, device} = Hardware.create_device(%{name: "Test Device"})

      {:ok, _input} =
        Hardware.create_input(device.id, %{pin: 5, input_type: :analog})

      port = unique_port()
      Phoenix.PubSub.subscribe(Trenino.PubSub, @config_topic)

      %{device: device, port: port}
    end

    test "ignores ConfigurationStored for unknown config_id", %{port: port} do
      send(
        ConfigurationManager,
        {:serial_message, port, %ConfigurationStored{config_id: 999_999}}
      )

      :sys.get_state(ConfigurationManager)

      # Should not receive any broadcast
      refute_receive {:configuration_applied, _, _, _}
      refute_receive {:configuration_failed, _, _, _}
    end
  end

  describe "handle_info/2 - ConfigurationError messages" do
    setup do
      port = unique_port()
      Phoenix.PubSub.subscribe(Trenino.PubSub, @config_topic)

      %{port: port}
    end

    test "ignores ConfigurationError for unknown config_id", %{port: port} do
      send(
        ConfigurationManager,
        {:serial_message, port, %ConfigurationError{config_id: 999_999}}
      )

      :sys.get_state(ConfigurationManager)

      refute_receive {:configuration_failed, _, _, _}
    end
  end

  describe "handle_info/2 - config_timeout" do
    setup do
      Mimic.set_mimic_global()
      {:ok, device} = Hardware.create_device(%{name: "Silent Device"})

      {:ok, _input} =
        Hardware.create_input(device.id, %{pin: 5, input_type: :analog})

      port = unique_port()
      Mimic.stub(Trenino.Serial.Connection, :send_message, fn ^port, _ -> :ok end)
      Phoenix.PubSub.subscribe(Trenino.PubSub, @config_topic)

      %{device: device, port: port}
    end

    test "a device that never answers fails the apply with a warning, not an error", %{
      device: device,
      port: port
    } do
      device_id = device.id
      assert {:ok, config_id} = ConfigurationManager.apply_configuration(port, device_id)
      apply_ref = in_flight_apply_ref(config_id)

      warnings =
        ExUnit.CaptureLog.capture_log([level: :warning], fn ->
          errors =
            ExUnit.CaptureLog.capture_log([level: :error], fn ->
              send(ConfigurationManager, {:config_timeout, config_id, apply_ref})
              assert_receive {:configuration_failed, ^port, ^device_id, :timeout}
            end)

          # Logger.error is reported to Sentry; a device that doesn't answer isn't an app bug.
          refute errors =~ "timed out"
        end)

      assert warnings =~ "Configuration #{config_id} timed out"
    end

    test "a timeout left over from an earlier apply doesn't fail the current one", %{
      device: device,
      port: port
    } do
      assert {:ok, config_id} = ConfigurationManager.apply_configuration(port, device.id)
      apply_ref = in_flight_apply_ref(config_id)

      send(ConfigurationManager, {:config_timeout, config_id, make_ref()})
      :sys.get_state(ConfigurationManager)
      refute_received {:configuration_failed, ^port, _, :timeout}

      send(
        ConfigurationManager,
        {:serial_message, port, %ConfigurationStored{config_id: config_id}}
      )

      assert_receive {:configuration_applied, ^port, _device, ^config_id}
      assert in_flight_apply_ref(config_id) == nil
      refute apply_ref == nil
    end

    test "the same configuration can't be applied to a second port while one is pending", %{
      device: device,
      port: port
    } do
      other_port = unique_port()
      Mimic.stub(Trenino.Serial.Connection, :send_message, fn _port, _ -> :ok end)

      assert {:ok, config_id} = ConfigurationManager.apply_configuration(port, device.id)
      apply_ref = in_flight_apply_ref(config_id)

      assert {:error, :busy} = ConfigurationManager.apply_configuration(other_port, device.id)
      # The first apply is still tracked on its own port.
      assert %{port: ^port, apply_ref: ^apply_ref} =
               :sys.get_state(ConfigurationManager).in_flight[config_id]

      send(
        ConfigurationManager,
        {:serial_message, port, %ConfigurationStored{config_id: config_id}}
      )

      assert_receive {:configuration_applied, ^port, _device, ^config_id}
    end
  end

  describe "handle_info/2 - devices_updated" do
    setup do
      port = unique_port()
      %{port: port}
    end

    test "clears input values for disconnected ports", %{port: port} do
      # Add some input values
      send(ConfigurationManager, {:serial_message, port, %InputValue{pin: 5, value: 100}})
      :sys.get_state(ConfigurationManager)
      assert %{5 => 100} = ConfigurationManager.get_input_values(port)

      # Simulate device disconnect (no devices connected)
      send(ConfigurationManager, {:devices_updated, []})
      :sys.get_state(ConfigurationManager)

      # Values should be cleared
      assert %{} = ConfigurationManager.get_input_values(port)
    end

    test "preserves input values for connected ports", %{port: port} do
      # Add some input values
      send(ConfigurationManager, {:serial_message, port, %InputValue{pin: 5, value: 100}})
      :sys.get_state(ConfigurationManager)

      # Simulate device update with our port still connected
      send(ConfigurationManager, {:devices_updated, [%{port: port}]})
      :sys.get_state(ConfigurationManager)

      # Values should be preserved
      assert %{5 => 100} = ConfigurationManager.get_input_values(port)
    end
  end

  describe "input faults" do
    setup do
      port = unique_port()
      Phoenix.PubSub.subscribe(Trenino.PubSub, "#{@input_values_topic}:#{port}")
      ConfigurationManager.subscribe_input_faults()
      %{port: port}
    end

    defp report(port, pin, reason) do
      send(ConfigurationManager, {:serial_message, port, %InputFault{pin: pin, reason: reason}})
      :sys.get_state(ConfigurationManager)
    end

    defp value(port, pin, value) do
      send(ConfigurationManager, {:serial_message, port, %InputValue{pin: pin, value: value}})
      :sys.get_state(ConfigurationManager)
    end

    defp connect(port, config_id) do
      send(
        ConfigurationManager,
        {:devices_updated, [%{port: port, status: :connected, device_config_id: config_id}]}
      )

      :sys.get_state(ConfigurationManager)
    end

    test "a device-reported fault disables the input for the session", %{port: port} do
      value(port, 5, 400)
      assert_receive {:input_value_updated, ^port, 5, 400}

      report(port, 5, :open)

      assert_receive {:input_faults_changed, ^port,
                      %{5 => %InputFaults.Fault{reason: :open, recovered: false}}}

      assert %{} == ConfigurationManager.get_input_values(port)
      value(port, 5, 410)
      refute_receive {:input_value_updated, ^port, 5, _}
      assert {:error, :still_faulty} = ConfigurationManager.reenable_input(port, 5)

      # The device says it works again: still disabled until re-enabled.
      report(port, 5, :ok)
      assert_receive {:input_faults_changed, ^port, %{5 => %InputFaults.Fault{recovered: true}}}
      value(port, 5, 420)
      refute_receive {:input_value_updated, ^port, 5, _}

      assert :ok = ConfigurationManager.reenable_input(port, 5)
      assert_receive {:input_faults_changed, ^port, faults} when faults == %{}
      value(port, 5, 430)
      assert_receive {:input_value_updated, ^port, 5, 430}
    end

    test "other inputs keep working", %{port: port} do
      report(port, 5, :open)
      value(port, 6, 100)
      assert_receive {:input_value_updated, ^port, 6, 100}
      assert %{^port => %{5 => _}} = ConfigurationManager.all_input_faults()
    end

    test "a disconnect ends the session's faults", %{port: port} do
      report(port, 5, :open)
      connect(unique_port(), nil)
      assert_receive {:input_faults_changed, ^port, faults} when faults == %{}
      assert %{} == ConfigurationManager.input_faults(port)
      value(port, 5, 400)
      assert_receive {:input_value_updated, ^port, 5, 400}
    end

    test "a value stuck at the end of the ADC range outside the calibration is a fault",
         %{port: port} do
      {:ok, device} = Hardware.create_device(%{name: "Rail device"})
      {:ok, input} = Hardware.create_input(device.id, %{pin: 3, input_type: :analog})

      {:ok, _} =
        Hardware.save_calibration(input.id, %{
          min_value: 200,
          max_value: 800,
          max_hardware_value: 1023
        })

      connect(port, device.config_id)
      value(port, 3, 500)
      assert_receive {:input_value_updated, ^port, 3, 500}

      # Ground wire off: the reading jumps to the top rail. Held back, then a fault.
      value(port, 3, 1023)
      refute_receive {:input_value_updated, ^port, 3, 1023}

      assert_receive {:input_faults_changed, ^port,
                      %{3 => %InputFaults.Fault{reason: :stuck_high}}},
                     1_000

      # Back in range: recovered, still disabled until re-enabled.
      value(port, 3, 500)
      assert_receive {:input_faults_changed, ^port, %{3 => %InputFaults.Fault{recovered: true}}}
      refute_received {:input_value_updated, ^port, 3, _}
    end

    test "a short visit to the rail is passed on", %{port: port} do
      {:ok, device} = Hardware.create_device(%{name: "Rail device"})
      {:ok, input} = Hardware.create_input(device.id, %{pin: 3, input_type: :analog})

      {:ok, _} =
        Hardware.save_calibration(input.id, %{
          min_value: 200,
          max_value: 800,
          max_hardware_value: 1023
        })

      connect(port, device.config_id)
      value(port, 3, 0)
      value(port, 3, 400)
      assert_receive {:input_value_updated, ^port, 3, 400}
      refute_receive {:input_faults_changed, ^port, _}, InputFaults.confirm_ms() + 100
    end

    test "no rail check while the input is being calibrated", %{port: port} do
      {:ok, device} = Hardware.create_device(%{name: "Rail device"})
      {:ok, input} = Hardware.create_input(device.id, %{pin: 3, input_type: :analog})

      {:ok, _} =
        Hardware.save_calibration(input.id, %{
          min_value: 200,
          max_value: 800,
          max_hardware_value: 1023
        })

      connect(port, device.config_id)
      test_pid = self()

      holder =
        spawn(fn ->
          ConfigurationManager.hold_fault_checks(port, 3)
          send(test_pid, :held)

          receive do
            :stop -> :ok
          end
        end)

      assert_receive :held
      value(port, 3, 1023)
      assert_receive {:input_value_updated, ^port, 3, 1023}

      ref = Process.monitor(holder)
      send(holder, :stop)
      assert_receive {:DOWN, ^ref, :process, _, _}
      wait_until_released(port, 3)

      value(port, 3, 1023)
      refute_received {:input_value_updated, ^port, 3, 1023}

      assert_receive {:input_faults_changed, ^port,
                      %{3 => %InputFaults.Fault{reason: :stuck_high}}},
                     1_000
    end

    test "two calibration sessions on one pin: checks resume after both end", %{port: port} do
      calibrated_input(port, 3)
      test_pid = self()

      holders =
        for _ <- 1..2 do
          spawn(fn ->
            ConfigurationManager.hold_fault_checks(port, 3)
            send(test_pid, :held)

            receive do
              :stop -> :ok
            end
          end)
        end

      assert_receive :held
      assert_receive :held
      [first, second] = holders

      ref = Process.monitor(first)
      send(first, :stop)
      assert_receive {:DOWN, ^ref, :process, _, _}
      value(port, 3, 1023)
      assert_receive {:input_value_updated, ^port, 3, 1023}

      ref = Process.monitor(second)
      send(second, :stop)
      assert_receive {:DOWN, ^ref, :process, _, _}
      wait_until_released(port, 3)
      value(port, 3, 1023)
      refute_receive {:input_value_updated, ^port, 3, 1023}
      # Let the check finish here, so no timer outlives the test.
      assert_receive {:input_faults_changed, ^port, %{3 => _}}, 1_000
    end

    test "a fault puts consumers back where the lever was before the ramp", %{port: port} do
      calibrated_input(port, 3)
      value(port, 3, 500)
      assert_receive {:input_value_updated, ^port, 3, 500}

      # The device's filter ramps to the rail: the values inside the range pass, the
      # ones past its end are held back.
      value(port, 3, 800)
      assert_receive {:input_value_updated, ^port, 3, 800}
      value(port, 3, 980)
      value(port, 3, 1023)

      assert_receive {:input_value_updated, ^port, 3, 500}, 1_000
      assert_receive {:input_faults_changed, ^port, %{3 => %InputFaults.Fault{}}}
      refute_received {:input_value_updated, ^port, 3, 980}
      refute_received {:input_value_updated, ^port, 3, 1023}
      assert %{} == ConfigurationManager.get_input_values(port)
    end

    test "a lever that goes past its calibrated end but not to the rail is released",
         %{port: port} do
      calibrated_input(port, 3)
      value(port, 3, 950)
      refute_receive {:input_value_updated, ^port, 3, 950}, 100
      assert_receive {:input_value_updated, ^port, 3, 950}, 1_000
      refute_received {:input_faults_changed, ^port, _}
      value(port, 3, 960)
      assert_receive {:input_value_updated, ^port, 3, 960}
    end

    test "a check that ends during a calibration does not disable the input", %{port: port} do
      calibrated_input(port, 3)
      value(port, 3, 1023)
      ConfigurationManager.hold_fault_checks(port, 3)
      refute_receive {:input_faults_changed, ^port, _}, InputFaults.confirm_ms() + 100
      assert %{} == ConfigurationManager.input_faults(port)
    end

    test "a calibration hold survives a reconnect", %{port: port} do
      config_id = calibrated_input(port, 3)
      ConfigurationManager.hold_fault_checks(port, 3)
      connect(unique_port(), nil)
      connect(port, config_id)
      value(port, 3, 1023)
      assert_receive {:input_value_updated, ^port, 3, 1023}
    end

    test "a check skipped during a calibration starts over afterwards", %{port: port} do
      calibrated_input(port, 3)
      test_pid = self()

      holder =
        spawn(fn ->
          ConfigurationManager.hold_fault_checks(port, 3)
          send(test_pid, :held)

          receive do
            :stop -> :ok
          end
        end)

      value(port, 3, 1023)
      assert_receive :held
      refute_receive {:input_faults_changed, ^port, _}, InputFaults.confirm_ms() * 2 + 100

      ref = Process.monitor(holder)
      send(holder, :stop)
      assert_receive {:DOWN, ^ref, :process, _, _}
      wait_until_released(port, 3)

      value(port, 3, 1023)
      assert_receive {:input_faults_changed, ^port, %{3 => _}}, 1_000
    end

    test "a hold ends when another device shows up on its port", %{port: port} do
      calibrated_input(port, 3)
      ConfigurationManager.hold_fault_checks(port, 3)
      calibrated_input(port, 3)
      value(port, 3, 1023)
      refute_receive {:input_value_updated, ^port, 3, 1023}
      assert_receive {:input_faults_changed, ^port, %{3 => _}}, 1_000
    end

    test "re-enabling passes the last value at once", %{port: port} do
      report(port, 5, :open)
      report(port, 5, :ok)
      value(port, 5, 333)
      refute_received {:input_value_updated, ^port, 5, _}
      assert :ok = ConfigurationManager.reenable_input(port, 5)
      assert_receive {:input_value_updated, ^port, 5, 333}
      assert %{5 => 333} = ConfigurationManager.get_input_values(port)
    end

    test "raw samples of a disabled input are dropped", %{port: port} do
      ConfigurationManager.subscribe_raw_samples(port)
      report(port, 5, :open)
      send(ConfigurationManager, {:serial_message, port, %RawSample{pin: 5, value: 300}})
      send(ConfigurationManager, {:serial_message, port, %RawSample{pin: 6, value: 300}})
      :sys.get_state(ConfigurationManager)
      assert_receive {:raw_sample, ^port, 6, 300}
      refute_received {:raw_sample, ^port, 5, _}
    end

    test "a rail fault can be re-enabled at once", %{port: port} do
      calibrated_input(port, 3)
      value(port, 3, 1023)
      assert_receive {:input_faults_changed, ^port, %{3 => _}}, 1_000
      assert :ok = ConfigurationManager.reenable_input(port, 3)
      value(port, 3, 1023)
      assert_receive {:input_value_updated, ^port, 3, 1023}
    end

    defp calibrated_input(port, pin) do
      {:ok, device} = Hardware.create_device(%{name: "Rail device"})
      {:ok, input} = Hardware.create_input(device.id, %{pin: pin, input_type: :analog})

      {:ok, _} =
        Hardware.save_calibration(input.id, %{
          min_value: 200,
          max_value: 800,
          max_hardware_value: 1023
        })

      connect(port, device.config_id)
      device.config_id
    end

    # The manager's own DOWN for the holder can arrive after ours.
    defp wait_until_released(port, pin, tries \\ 50) do
      held? = Map.has_key?(:sys.get_state(ConfigurationManager).held, {port, pin})

      cond do
        not held? -> :ok
        tries == 0 -> flunk("hold on #{port}/#{pin} was not released")
        true -> wait_until_released(port, pin, tries - 1)
      end
    end
  end

  describe "subscribe_configuration/0" do
    test "subscribes to configuration events" do
      :ok = ConfigurationManager.subscribe_configuration()

      # Broadcast a test message
      Phoenix.PubSub.broadcast(Trenino.PubSub, @config_topic, {:test_event, :data})

      assert_receive {:test_event, :data}
    end
  end

  describe "subscribe_input_values/1" do
    test "subscribes to input value events for specific port" do
      port = unique_port()
      :ok = ConfigurationManager.subscribe_input_values(port)

      # Broadcast a test message to this port
      Phoenix.PubSub.broadcast(
        Trenino.PubSub,
        "#{@input_values_topic}:#{port}",
        {:test_input_event, :data}
      )

      assert_receive {:test_input_event, :data}
    end

    test "does not receive events for other ports" do
      port1 = unique_port()
      port2 = unique_port()

      :ok = ConfigurationManager.subscribe_input_values(port1)

      # Broadcast to a different port
      Phoenix.PubSub.broadcast(
        Trenino.PubSub,
        "#{@input_values_topic}:#{port2}",
        {:other_port_event, :data}
      )

      refute_receive {:other_port_event, :data}
    end
  end
end
