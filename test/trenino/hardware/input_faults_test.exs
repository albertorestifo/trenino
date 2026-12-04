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
      assert %{0 => %{lo: 200, hi: 800, low_rail: 50, high_rail: 973}} =
               InputFaults.rail_limits([adc(0, 200, 800)])

      assert %{0 => %{low_rail: 50, high_rail: 973}} = InputFaults.rail_limits([adc(0, 800, 200)])

      assert %{0 => %{low_rail: nil, high_rail: 973}} =
               InputFaults.rail_limits([adc(0, 60, 800)])

      assert %{0 => %{low_rail: 50, high_rail: nil}} = InputFaults.rail_limits([adc(0, 200, 960)])
    end

    test "leaves out inputs whose range reaches both rails, uncalibrated, rollover and angle sensors" do
      assert %{} ==
               InputFaults.rail_limits([
                 adc(0, 50, 950),
                 %Input{pin: 1, input_type: :analog, sensor: :adc, calibration: nil},
                 adc(2, 200, 800, has_rollover: true),
                 %{adc(3, 200, 800) | sensor: :mt6701},
                 %{adc(4, 200, 800) | input_type: :button}
               ])
    end
  end

  describe "value/5" do
    test "passes values inside the range, and the tolerance past its ends" do
      t = tracker([adc(0, 200, 800)])
      assert {:pass, _} = InputFaults.value(t, 0, 500, 0)
      assert {:pass, _} = InputFaults.value(t, 0, 820, 0)
      assert {:pass, _} = InputFaults.value(t, 0, 180, 0)
      assert {:pass, _} = InputFaults.value(t, 7, 1023, 0)
    end

    test "passes everything before the limits are loaded" do
      assert {:pass, _} = InputFaults.value(InputFaults.new(), 0, 1023, 0)
    end

    test "holds back values past the end, and confirms a fault at the rail once" do
      t = tracker([adc(0, 200, 800)])
      assert {:suspect, t, token} = InputFaults.value(t, 0, 900, 10)
      assert is_reference(token)
      assert {:suspect, t, nil} = InputFaults.value(t, 0, 1023, 20)
      assert {:fault, t, nil} = InputFaults.confirm(t, 0, token)
      assert %{0 => %Fault{reason: :stuck_high, recovered: false}} = InputFaults.faults(t)
      assert {:none, t} = InputFaults.confirm(t, 0, token)
      assert {:drop, _, false} = InputFaults.value(t, 0, 1023, 400)
    end

    test "a fault restores the value from before the filter's ramp" do
      t = tracker([adc(0, 200, 800)])
      {:pass, t} = InputFaults.value(t, 0, 400, 0)
      {:pass, t} = InputFaults.value(t, 0, 410, 900)
      {:pass, t} = InputFaults.value(t, 0, 600, 1000)
      {:pass, t} = InputFaults.value(t, 0, 790, 1010)
      {:suspect, t, token} = InputFaults.value(t, 0, 950, 1020)
      {:suspect, t, nil} = InputFaults.value(t, 0, 1023, 1030)
      assert {:fault, _, 410} = InputFaults.confirm(t, 0, token)
    end

    test "the restore value is the last one passed when all are older" do
      t = tracker([adc(0, 200, 800)])
      {:pass, t} = InputFaults.value(t, 0, 400, 0)
      {:suspect, t, token} = InputFaults.value(t, 0, 0, 5_000)
      assert {:fault, _, 400} = InputFaults.confirm(t, 0, token)
    end

    test "past the end but not at the rail: released, and further values pass until back in range" do
      t = tracker([adc(0, 200, 800)])
      {:suspect, t, token} = InputFaults.value(t, 0, 860, 0)
      {:suspect, t, nil} = InputFaults.value(t, 0, 870, 10)
      assert {:release, t, 870} = InputFaults.confirm(t, 0, token)
      assert InputFaults.faults(t) == %{}
      assert {:pass, t} = InputFaults.value(t, 0, 880, 400)

      # At the rail it is checked again.
      assert {:suspect, t, rail_token} = InputFaults.value(t, 0, 1023, 410)
      assert {:fault, _, _} = InputFaults.confirm(t, 0, rail_token)

      # Back in range, the release ends.
      {:pass, t} = InputFaults.value(InputFaults.clear_limits(t) |> reload(), 0, 500, 0)
      {:suspect, t, token} = InputFaults.value(t, 0, 860, 10)
      {:release, t, _} = InputFaults.confirm(t, 0, token)
      {:pass, t} = InputFaults.value(t, 0, 500, 400)
      assert {:suspect, _, ref} = InputFaults.value(t, 0, 860, 410)
      assert is_reference(ref)
    end

    test "a heavily smoothed value that settles a few counts short of the rail is a fault" do
      t = tracker([adc(0, 200, 800)])
      {:suspect, t, token} = InputFaults.value(t, 0, 900, 0)
      {:suspect, t, nil} = InputFaults.value(t, 0, 1019, 200)
      assert {:fault, t, _} = InputFaults.confirm(t, 0, token)
      assert %{0 => %Fault{reason: :stuck_high}} = InputFaults.faults(t)
    end

    test "released values past the end are not used as the restore value" do
      t = tracker([adc(0, 200, 800)])
      {:pass, t} = InputFaults.value(t, 0, 500, 0)
      {:suspect, t, token} = InputFaults.value(t, 0, 860, 300)
      {:release, t, 860} = InputFaults.confirm(t, 0, token)
      {:pass, t} = InputFaults.value(t, 0, 870, 610)
      {:suspect, t, token} = InputFaults.value(t, 0, 1023, 620)
      assert {:fault, _, 500} = InputFaults.confirm(t, 0, token)
    end

    test "a check whose timer was skipped starts over" do
      t = tracker([adc(0, 200, 800)])
      {:suspect, t, skipped} = InputFaults.value(t, 0, 950, 0)
      assert {:suspect, t, nil} = InputFaults.value(t, 0, 950, 5_000)
      t = InputFaults.skip_check(t, 0, skipped)
      assert {:suspect, t, token} = InputFaults.value(t, 0, 1023, 5_100)
      assert is_reference(token)
      assert {:none, t} = InputFaults.confirm(t, 0, skipped)
      assert {:fault, _, _} = InputFaults.confirm(t, 0, token)
    end

    test "12-bit inputs get rails scaled to their range" do
      assert %{0 => %{low_rail: 200, high_rail: 3895}} =
               InputFaults.rail_limits([
                 %{
                   adc(0, 800, 3200)
                   | calibration: %Calibration{
                       min_value: 800,
                       max_value: 3200,
                       max_hardware_value: 4095
                     }
                 }
               ])
    end

    test "a value back in range before the check cancels it" do
      t = tracker([adc(0, 200, 800)])
      {:suspect, t, token} = InputFaults.value(t, 0, 0, 0)
      {:pass, t} = InputFaults.value(t, 0, 220, 10)
      assert {:none, _} = InputFaults.confirm(t, 0, token)
    end

    test "a stale check does not confirm a newer episode" do
      t = tracker([adc(0, 200, 800)])
      {:suspect, t, old} = InputFaults.value(t, 0, 0, 0)
      {:pass, t} = InputFaults.value(t, 0, 220, 10)
      {:suspect, t, new} = InputFaults.value(t, 0, 0, 20)
      assert {:none, t} = InputFaults.confirm(t, 0, old)
      assert InputFaults.faults(t) == %{}
      assert {:fault, _, _} = InputFaults.confirm(t, 0, new)
    end

    test "skips the rail check when told to" do
      assert {:pass, _} = InputFaults.value(tracker([adc(0, 200, 800)]), 0, 1023, 0, false)
    end

    test "a rail fault recovers inside the range, and stops looking recovered past it" do
      t = tracker([adc(0, 200, 800)])
      {:suspect, t, token} = InputFaults.value(t, 0, 0, 0)
      {:fault, t, _} = InputFaults.confirm(t, 0, token)
      assert {:drop, t, true} = InputFaults.value(t, 0, 500, 10)
      assert %{0 => %Fault{recovered: true}} = InputFaults.faults(t)
      assert {:drop, t, false} = InputFaults.value(t, 0, 500, 20)
      assert {:drop, t, true} = InputFaults.value(t, 0, 0, 30)
      assert %{0 => %Fault{recovered: false}} = InputFaults.faults(t)
    end
  end

  describe "reenable/2" do
    test "a rail fault can be re-enabled at once; its rails are then no longer watched" do
      t = tracker([adc(0, 200, 800)])
      {:suspect, t, token} = InputFaults.value(t, 0, 1023, 0)
      {:fault, t, _} = InputFaults.confirm(t, 0, token)
      assert {:ok, t, nil} = InputFaults.reenable(t, 0)
      assert {:pass, t} = InputFaults.value(t, 0, 1023, 10)

      # Until the limits are reloaded.
      t = t |> InputFaults.clear_limits() |> reload()
      assert {:suspect, _, _} = InputFaults.value(t, 0, 1023, 20)
    end
  end

  describe "device_report/3" do
    test "disables the input until it is recovered and re-enabled" do
      {t, true} = InputFaults.device_report(InputFaults.new(), 5, :open)
      assert {:drop, t, false} = InputFaults.value(t, 5, 400, 0)
      assert {:error, :still_faulty} = InputFaults.reenable(t, 5)

      {t, true} = InputFaults.device_report(t, 5, :ok)
      assert %{5 => %Fault{reason: :open, recovered: true}} = InputFaults.faults(t)
      assert {:drop, t, false} = InputFaults.value(t, 5, 400, 0)

      assert {:ok, t, 400} = InputFaults.reenable(t, 5)
      assert {:pass, _} = InputFaults.value(t, 5, 400, 0)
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

      t = tracker([adc(0, 200, 800)])
      {:suspect, t, token} = InputFaults.value(t, 0, 1023, 0)
      {:fault, t, _} = InputFaults.confirm(t, 0, token)
      assert {_, false} = InputFaults.device_report(t, 0, :ok)
    end
  end

  defp reload(t), do: InputFaults.put_limits(t, InputFaults.rail_limits([adc(0, 200, 800)]))
end
