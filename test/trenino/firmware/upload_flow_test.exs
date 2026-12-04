defmodule Trenino.Firmware.UploadFlowTest do
  use Trenino.DataCase, async: false

  alias Trenino.AvrdudeFixtures
  alias Trenino.Firmware.Avrdude
  alias Trenino.Firmware.AvrdudeRunner
  alias Trenino.Firmware.Uploader

  setup do
    load_test_devices()

    hex_file =
      Path.join(System.tmp_dir!(), "test_firmware_#{System.unique_integer([:positive])}.hex")

    File.write!(hex_file, ":00000001FF\n")
    on_exit(fn -> File.rm(hex_file) end)

    stub(Avrdude, :executable_path, fn -> {:ok, "/fake/avrdude"} end)
    stub(Avrdude, :conf_path, fn -> {:error, :not_found} end)

    {:ok, hex_file: hex_file}
  end

  describe "successful upload" do
    test "returns ok with duration and output", %{hex_file: hex_file} do
      stub(AvrdudeRunner, :run, fn _path, _args, _cb ->
        {:ok, AvrdudeFixtures.successful_upload()}
      end)

      assert {:ok, %{duration_ms: duration, output: output}} =
               Uploader.upload("COM3", "uno", hex_file)

      assert is_integer(duration) and duration >= 0
      assert output =~ "avrdude done"
    end
  end

  describe "non-retrying errors" do
    test "returns :wrong_board_type immediately on device signature mismatch", %{
      hex_file: hex_file
    } do
      stub(AvrdudeRunner, :run, fn _path, _args, _cb ->
        {:error, AvrdudeFixtures.device_signature_mismatch()}
      end)

      assert {:error, :wrong_board_type, output} = Uploader.upload("COM3", "uno", hex_file)
      assert output =~ "device signature"
    end

    test "returns :permission_denied immediately without retry", %{hex_file: hex_file} do
      stub(AvrdudeRunner, :run, fn _path, _args, _cb ->
        {:error, AvrdudeFixtures.permission_denied()}
      end)

      assert {:error, :permission_denied, _output} = Uploader.upload("COM3", "uno", hex_file)
    end

    test "returns :verification_failed immediately without retry", %{hex_file: hex_file} do
      stub(AvrdudeRunner, :run, fn _path, _args, _cb ->
        {:error, AvrdudeFixtures.verification_error()}
      end)

      assert {:error, :verification_failed, _output} = Uploader.upload("COM3", "uno", hex_file)
    end

    test "returns :hex_file_not_found when hex file does not exist" do
      assert {:error, :hex_file_not_found, message} =
               Uploader.upload("COM3", "uno", "/nonexistent/firmware.hex")

      assert message =~ "not found"
    end

    test "returns :unknown_device for unrecognised environment", %{hex_file: hex_file} do
      assert {:error, :unknown_device, message} =
               Uploader.upload("COM3", "totally_unknown_board", hex_file)

      assert message =~ "Unknown device environment"
    end
  end

  describe "baud-rate retry (old-bootloader Nano)" do
    test "retries at 57600 when 115200 fails with not-in-sync", %{hex_file: hex_file} do
      stub(AvrdudeRunner, :run, fn _path, args, _cb ->
        baud = Enum.at(args, Enum.find_index(args, &(&1 == "-b")) + 1)

        if baud == "115200" do
          {:error, AvrdudeFixtures.old_bootloader_nano_115200_fail()}
        else
          {:ok, AvrdudeFixtures.successful_upload()}
        end
      end)

      assert {:ok, %{duration_ms: _, output: _}} =
               Uploader.upload("COM3", "nanoatmega328", hex_file)
    end

    test "returns :bootloader_not_responding when all baud rates fail", %{hex_file: hex_file} do
      stub(AvrdudeRunner, :run, fn _path, _args, _cb ->
        {:error, AvrdudeFixtures.old_bootloader_nano_115200_fail()}
      end)

      assert {:error, :bootloader_not_responding, _} =
               Uploader.upload("COM3", "nanoatmega328", hex_file)
    end
  end

  describe "1200bps touch + bootloader port polling" do
    test "succeeds when bootloader COM port takes three polls to appear (Windows scenario)", %{
      hex_file: hex_file
    } do
      # Simulate Windows COM port enumeration sequence:
      # call 0 — before touch: COM5 present
      # call 1 — first poll after touch: port disappeared
      # call 2 — second poll: still gone
      # call 3+ — third poll: bootloader appeared on COM6
      # The old code (single retry) fails at call 2; the polling loop succeeds at call 3.
      {:ok, mock_uart} = Agent.start_link(fn -> :ok end)
      {:ok, enum_agent} = Agent.start_link(fn -> 0 end)

      on_exit(fn ->
        if Process.alive?(mock_uart), do: Agent.stop(mock_uart)
        if Process.alive?(enum_agent), do: Agent.stop(enum_agent)
      end)

      stub(Circuits.UART, :start_link, fn -> {:ok, mock_uart} end)
      stub(Circuits.UART, :open, fn ^mock_uart, "COM5", [speed: 1200] -> :ok end)
      stub(Circuits.UART, :close, fn ^mock_uart -> :ok end)

      stub(Circuits.UART, :enumerate, fn ->
        call_n = Agent.get_and_update(enum_agent, fn n -> {n, n + 1} end)

        case call_n do
          0 -> %{"COM5" => %{}}
          1 -> %{}
          2 -> %{}
          _ -> %{"COM5" => %{}, "COM6" => %{}}
        end
      end)

      stub(AvrdudeRunner, :run, fn _path, args, _cb ->
        assert "COM6" in args
        {:ok, AvrdudeFixtures.successful_upload()}
      end)

      assert {:ok, %{duration_ms: duration_ms, output: _}} =
               Uploader.upload("COM5", "micro", hex_file)

      # avrdude waits for the new port to settle before opening it.
      assert duration_ms >= 500
    end

    test "waits for the original port to drop and re-enumerate (macOS/Linux scenario)", %{
      hex_file: hex_file
    } do
      # The sketch keeps the port for ~500ms after the touch, then the
      # bootloader re-enumerates under the same name. Running avrdude while
      # the sketch still owns the port hangs it, so it must wait for the drop.
      port = "/dev/cu.usbmodem111101"
      {:ok, mock_uart} = Agent.start_link(fn -> :ok end)
      {:ok, enum_agent} = Agent.start_link(fn -> 0 end)

      on_exit(fn ->
        if Process.alive?(mock_uart), do: Agent.stop(mock_uart)
        if Process.alive?(enum_agent), do: Agent.stop(enum_agent)
      end)

      stub(Circuits.UART, :start_link, fn -> {:ok, mock_uart} end)
      stub(Circuits.UART, :open, fn ^mock_uart, ^port, [speed: 1200] -> :ok end)
      stub(Circuits.UART, :close, fn ^mock_uart -> :ok end)

      stub(Circuits.UART, :enumerate, fn ->
        call_n = Agent.get_and_update(enum_agent, fn n -> {n, n + 1} end)

        case call_n do
          n when n in [0, 1, 2] -> %{port => %{}}
          3 -> %{}
          _ -> %{port => %{}}
        end
      end)

      stub(AvrdudeRunner, :run, fn _path, args, _cb ->
        assert port in args
        assert Agent.get(enum_agent, & &1) == 5
        {:ok, AvrdudeFixtures.successful_upload()}
      end)

      assert {:ok, %{duration_ms: _, output: _}} =
               Uploader.upload(port, "micro", hex_file)
    end

    test "falls back to the original port when it never resets", %{hex_file: hex_file} do
      port = "/dev/cu.usbmodem111101"
      {:ok, mock_uart} = Agent.start_link(fn -> :ok end)
      on_exit(fn -> if Process.alive?(mock_uart), do: Agent.stop(mock_uart) end)

      stub(Circuits.UART, :start_link, fn -> {:ok, mock_uart} end)
      stub(Circuits.UART, :open, fn ^mock_uart, ^port, [speed: 1200] -> :ok end)
      stub(Circuits.UART, :close, fn ^mock_uart -> :ok end)
      stub(Circuits.UART, :enumerate, fn -> %{port => %{}} end)

      stub(AvrdudeRunner, :run, fn _path, args, _cb ->
        assert port in args
        {:ok, AvrdudeFixtures.successful_upload()}
      end)

      assert {:ok, %{duration_ms: duration_ms}} = Uploader.upload(port, "micro", hex_file)
      assert duration_ms >= 2_000
    end

    test "ignores enumeration failures instead of treating every port as new", %{
      hex_file: hex_file
    } do
      # The baseline enumerate fails (circuits_uart helper could not run), and
      # so does one poll. COM7 is an unrelated port: without a baseline it must
      # not be mistaken for the bootloader, so the original port is used.
      {:ok, mock_uart} = Agent.start_link(fn -> :ok end)
      {:ok, enum_agent} = Agent.start_link(fn -> 0 end)

      on_exit(fn ->
        if Process.alive?(mock_uart), do: Agent.stop(mock_uart)
        if Process.alive?(enum_agent), do: Agent.stop(enum_agent)
      end)

      stub(Circuits.UART, :start_link, fn -> {:ok, mock_uart} end)
      stub(Circuits.UART, :open, fn ^mock_uart, "COM5", [speed: 1200] -> :ok end)
      stub(Circuits.UART, :close, fn ^mock_uart -> :ok end)

      stub(Circuits.UART, :enumerate, fn ->
        case Agent.get_and_update(enum_agent, fn n -> {n, n + 1} end) do
          0 -> raise ArgumentError
          1 -> :erlang.error(:eacces)
          2 -> %{"COM7" => %{}}
          _ -> %{"COM5" => %{}, "COM7" => %{}}
        end
      end)

      stub(AvrdudeRunner, :run, fn _path, args, _cb ->
        assert "COM5" in args
        refute "COM7" in args
        {:ok, AvrdudeFixtures.successful_upload()}
      end)

      assert {:ok, _} = Uploader.upload("COM5", "micro", hex_file)
    end

    test "finds a bootloader on a new port when the baseline enumerate failed", %{
      hex_file: hex_file
    } do
      # Windows: the baseline fails, the first successful poll shows COM5
      # gone (COM7 is unrelated and already present), then the bootloader
      # appears on COM6. That first poll becomes the baseline.
      {:ok, mock_uart} = Agent.start_link(fn -> :ok end)
      {:ok, enum_agent} = Agent.start_link(fn -> 0 end)

      on_exit(fn ->
        if Process.alive?(mock_uart), do: Agent.stop(mock_uart)
        if Process.alive?(enum_agent), do: Agent.stop(enum_agent)
      end)

      stub(Circuits.UART, :start_link, fn -> {:ok, mock_uart} end)
      stub(Circuits.UART, :open, fn ^mock_uart, "COM5", [speed: 1200] -> :ok end)
      stub(Circuits.UART, :close, fn ^mock_uart -> :ok end)

      stub(Circuits.UART, :enumerate, fn ->
        case Agent.get_and_update(enum_agent, fn n -> {n, n + 1} end) do
          0 -> raise ArgumentError
          1 -> %{"COM7" => %{}}
          2 -> %{"COM7" => %{}}
          _ -> %{"COM6" => %{}, "COM7" => %{}}
        end
      end)

      stub(AvrdudeRunner, :run, fn _path, args, _cb ->
        assert "COM6" in args
        refute "COM7" in args
        {:ok, AvrdudeFixtures.successful_upload()}
      end)

      assert {:ok, _} = Uploader.upload("COM5", "micro", hex_file)
    end

    # Update all flashes boards one after another: the board flashed just
    # before can re-enumerate running its new sketch while this one waits for
    # its bootloader. That port must not be taken for the bootloader.
    test "skips a new port whose USB id is a running sketch and takes the bootloader", %{
      hex_file: hex_file
    } do
      {:ok, mock_uart} = Agent.start_link(fn -> :ok end)
      {:ok, enum_agent} = Agent.start_link(fn -> 0 end)

      on_exit(fn ->
        if Process.alive?(mock_uart), do: Agent.stop(mock_uart)
        if Process.alive?(enum_agent), do: Agent.stop(enum_agent)
      end)

      stub(Circuits.UART, :start_link, fn -> {:ok, mock_uart} end)
      stub(Circuits.UART, :open, fn ^mock_uart, "COM5", [speed: 1200] -> :ok end)
      stub(Circuits.UART, :close, fn ^mock_uart -> :ok end)

      sketch = %{vendor_id: 0x1B4F, product_id: 0x9206}
      bootloader = %{vendor_id: 0x1B4F, product_id: 0x9205}

      stub(Circuits.UART, :enumerate, fn ->
        case Agent.get_and_update(enum_agent, fn n -> {n, n + 1} end) do
          0 -> %{"COM5" => sketch}
          # The other board's sketch port appears first
          1 -> %{"COM9" => sketch}
          2 -> %{"COM9" => sketch}
          _ -> %{"COM9" => sketch, "COM7" => bootloader}
        end
      end)

      stub(AvrdudeRunner, :run, fn _path, args, _cb ->
        assert "COM7" in args
        refute "COM9" in args
        {:ok, AvrdudeFixtures.successful_upload()}
      end)

      assert {:ok, _} = Uploader.upload("COM5", "micro", hex_file)
    end

    test "prefers a new bootloader port over other new ports", %{hex_file: hex_file} do
      {:ok, mock_uart} = Agent.start_link(fn -> :ok end)
      {:ok, enum_agent} = Agent.start_link(fn -> 0 end)

      on_exit(fn ->
        if Process.alive?(mock_uart), do: Agent.stop(mock_uart)
        if Process.alive?(enum_agent), do: Agent.stop(enum_agent)
      end)

      stub(Circuits.UART, :start_link, fn -> {:ok, mock_uart} end)
      stub(Circuits.UART, :open, fn ^mock_uart, "COM5", [speed: 1200] -> :ok end)
      stub(Circuits.UART, :close, fn ^mock_uart -> :ok end)

      stub(Circuits.UART, :enumerate, fn ->
        case Agent.get_and_update(enum_agent, fn n -> {n, n + 1} end) do
          0 -> %{"COM5" => %{}}
          # COM9 is unlisted (no USB ids); COM3 is the Micro bootloader
          _ -> %{"COM3" => %{vendor_id: 0x2341, product_id: 0x0037}, "COM9" => %{}}
        end
      end)

      stub(AvrdudeRunner, :run, fn _path, args, _cb ->
        assert "COM3" in args
        {:ok, AvrdudeFixtures.successful_upload()}
      end)

      assert {:ok, _} = Uploader.upload("COM5", "micro", hex_file)
    end
  end
end
