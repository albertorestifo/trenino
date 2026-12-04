defmodule Trenino.Hardware.InputFaultsTest do
  use ExUnit.Case, async: true

  alias Trenino.Hardware.Input
  alias Trenino.Hardware.Input.Calibration
  alias Trenino.Hardware.InputFaults
  alias Trenino.Hardware.InputFaults.Fault

  defp adc(pin, min, max, cal_opts \\ []) do
    %Input{
      pin: pin,
      input_type: :analog,
      sensor: :adc,
      calibration:
        struct(
          %Calibration{min_value: min, max_value: max, max_hardware_value: 1023},
          cal_opts
        )
    }
  end

  defp tracker(inputs),
    do: InputFaults.put_limits(InputFaults.new(), InputFaults.rail_limits(inputs))

  describe "rail_limits/1" do
    test "watches the rails the calibrated range stays away from" do
      assert %{0 => %{low: 3, high: 1020}} = InputFaults.rail_limits([adc(0, 100, 900)])
      assert %{0 => %{low: 3, high: 1020}} = InputFaults.rail_limits([adc(0, 900, 100)])
      assert %{0 => %{low: nil, high: 1020}} = InputFaults.rail_limits([adc(0, 10, 900)])
      assert %{0 => %{low: 3, high: nil}} = InputFaults.rail_limits([adc(0, 100, 1010)])
    end

    test "leaves out inputs whose range reaches both rails, uncalibrated, rollover and angle sensors" do
      assert %{} ==
               InputFaults.rail_limits([
                 adc(0, 5, 1020),
                 %Input{pin: 1, input_type: :analog, sensor: :adc, calibration: nil},
                 adc(2, 100, 900, has_rollover: true),
                 %{adc(3, 100, 900) | sensor: :mt6701},
                 %{adc(4, 100, 900) | input_type: :button}
               ])
    end
  end

  describe "value/4" do
    test "passes values inside the range" do
      assert {:pass, _} = InputFaults.value(tracker([adc(0, 100, 900)]), 0, 1019)
      assert {:pass, _} = InputFaults.value(tracker([adc(0, 100, 900)]), 0, 4)
      assert {:pass, _} = InputFaults.value(tracker([adc(0, 100, 900)]), 7, 1023)
    end

    test "passes everything before the limits are loaded" do
      assert {:pass, _} = InputFaults.value(InputFaults.new(), 0, 1023)
    end

    test "holds back a value at a rail, and confirms it once" do
      t = tracker([adc(0, 100, 900)])
      assert {:suspect, t, :stuck_high, true} = InputFaults.value(t, 0, 1023)
      assert {:suspect, t, :stuck_high, false} = InputFaults.value(t, 0, 1022)
      assert {t, true} = InputFaults.confirm(t, 0, :stuck_high)
      assert %{0 => %Fault{reason: :stuck_high, recovered: false}} = InputFaults.faults(t)
      assert {t, false} = InputFaults.confirm(t, 0, :stuck_high)
      assert {:drop, _, false} = InputFaults.value(t, 0, 1023)
    end

    test "a value back in range before the check cancels it" do
      t = tracker([adc(0, 100, 900)])
      {:suspect, t, :stuck_low, true} = InputFaults.value(t, 0, 0)
      {:pass, t} = InputFaults.value(t, 0, 120)
      assert {_, false} = InputFaults.confirm(t, 0, :stuck_low)
    end

    test "skips the rail check when told to" do
      assert {:pass, _} = InputFaults.value(tracker([adc(0, 100, 900)]), 0, 1023, false)
    end

    test "a rail fault recovers when a value inside the range arrives" do
      t = tracker([adc(0, 100, 900)])
      {:suspect, t, :stuck_low, true} = InputFaults.value(t, 0, 0)
      {t, true} = InputFaults.confirm(t, 0, :stuck_low)
      assert {:drop, t, true} = InputFaults.value(t, 0, 500)
      assert %{0 => %Fault{recovered: true}} = InputFaults.faults(t)
      assert {:drop, _, false} = InputFaults.value(t, 0, 500)
    end
  end

  describe "device_report/3" do
    test "disables the input until it is recovered and re-enabled" do
      {t, true} = InputFaults.device_report(InputFaults.new(), 5, :open)
      assert {:drop, t, false} = InputFaults.value(t, 5, 400)
      assert {:error, :still_faulty} = InputFaults.reenable(t, 5)

      {t, true} = InputFaults.device_report(t, 5, :ok)
      assert %{5 => %Fault{reason: :open, recovered: true}} = InputFaults.faults(t)
      assert {:drop, t, false} = InputFaults.value(t, 5, 400)

      assert {:ok, t} = InputFaults.reenable(t, 5)
      assert {:pass, _} = InputFaults.value(t, 5, 400)
      assert {:error, :not_faulty} = InputFaults.reenable(t, 5)
    end

    test "a repeated report changes nothing; a new fault after recovery does" do
      {t, true} = InputFaults.device_report(InputFaults.new(), 240, :no_response)
      assert {_, false} = InputFaults.device_report(t, 240, :no_response)
      {t, true} = InputFaults.device_report(t, 240, :ok)
      assert {t, true} = InputFaults.device_report(t, 240, :no_response)
      assert %{240 => %Fault{recovered: false}} = InputFaults.faults(t)
    end

    test "ok for an input that is not faulty, or a rail fault, changes nothing" do
      assert {_, false} = InputFaults.device_report(InputFaults.new(), 5, :ok)

      t = tracker([adc(0, 100, 900)])
      {:suspect, t, :stuck_high, true} = InputFaults.value(t, 0, 1023)
      {t, true} = InputFaults.confirm(t, 0, :stuck_high)
      assert {_, false} = InputFaults.device_report(t, 0, :ok)
    end
  end
end
