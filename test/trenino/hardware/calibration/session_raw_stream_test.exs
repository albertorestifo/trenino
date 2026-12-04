defmodule Trenino.Hardware.Calibration.SessionRawStreamTest do
  # Not async: the session runs under the application's supervisor and saves through the
  # shared sandbox connection; Mimic is global so the session process sees the stubs.
  use Trenino.DataCase, async: false

  alias Trenino.Hardware
  alias Trenino.Hardware.AnalogFilter.Measurement
  alias Trenino.Hardware.Calibration.Calculator
  alias Trenino.Hardware.Calibration.Session
  alias Trenino.Hardware.Input
  alias Trenino.Hardware.Input.Calibration
  alias Trenino.Serial.Connection
  alias Trenino.Serial.Protocol.SetRawStream

  import Trenino.PubSubHelpers

  setup :set_mimic_global

  setup do
    test_pid = self()
    port = "/dev/test_raw_#{System.unique_integer([:positive])}"

    # Any port: sessions of earlier tests may still be stopping.
    stub(Connection, :send_message, fn to_port, message ->
      send(test_pid, {:sent, to_port, message})
      :ok
    end)

    {:ok, device} = Hardware.create_device(%{name: "Raw Device"})
    %{device: device, port: port}
  end

  defp start(%Input{} = input, port) do
    Session.subscribe(input.id)
    {:ok, pid} = Hardware.start_calibration_session(input, port, raw_stream: true)
    on_exit(fn -> if Process.alive?(pid), do: Session.cancel(pid) end)
    pid
  end

  defp adc_input(device) do
    {:ok, input} = Hardware.create_input(device.id, %{pin: 3, input_type: :analog})
    input
  end

  defp samples(pid, port, pin, values) do
    for v <- values, do: send(pid, {:raw_sample, port, pin, v})
    # A call after the sends: they have all been handled when it returns.
    Session.get_public_state(pid)
  end

  # A clean pot flickering between two codes: level 3 (hysteresis 2, fine 1).
  defp still(center, n \\ 500), do: for(i <- 1..n, do: center + rem(i, 2))

  defp through_noise_check(pid, port, pin, center) do
    samples(pid, port, pin, [center])
    :ok = Session.advance_step(pid)
    samples(pid, port, pin, still(center))
  end

  test "turns the raw stream on, renews it and turns it off at the end", %{
    device: device,
    port: port
  } do
    input = adc_input(device)
    pid = start(input, port)

    assert_receive {:sent, ^port, %SetRawStream{pin: 3, enable: true}}
    assert Session.get_public_state(pid).raw_stream

    send(pid, :renew_raw_stream)
    assert_receive {:sent, ^port, %SetRawStream{pin: 3, enable: true}}

    ref = Process.monitor(pid)
    Session.cancel(pid)
    assert_receive {:DOWN, ^ref, :process, ^pid, :normal}
    assert_receive {:sent, ^port, %SetRawStream{pin: 3, enable: false}}
  end

  test "takes raw samples from the port's raw sample topic, not InputValue", %{
    device: device,
    port: port
  } do
    input = adc_input(device)
    pid = start(input, port)
    :ok = wait_for_subscriber("hardware:raw_samples:#{port}")

    send(pid, {:input_value_updated, port, 3, 700})
    refute Session.get_public_state(pid).current_value

    Phoenix.PubSub.broadcast(
      Trenino.PubSub,
      "hardware:raw_samples:#{port}",
      {:raw_sample, port, 3, 512}
    )

    assert Session.get_public_state(pid).current_value == 512
  end

  test "measures the noise and moves on to the min step by itself", %{
    device: device,
    port: port
  } do
    input = adc_input(device)
    pid = start(input, port)

    refute Session.get_public_state(pid).can_advance
    assert {:error, :no_reading} = Session.advance_step(pid)

    samples(pid, port, 3, [511])
    :ok = Session.advance_step(pid)
    assert_receive {:step_changed, %{current_step: :measuring_noise, can_advance: false}}

    state = samples(pid, port, 3, still(511, 499))
    assert state.current_step == :measuring_noise
    assert state.noise_sample_count == 499

    state = samples(pid, port, 3, [512])
    assert state.current_step == :collecting_min

    assert %Measurement{level: 3, hysteresis: 2, smoothing: 4, saturated: false, peak_to_peak: 1} =
             state.noise

    assert_receive {:step_changed, %{current_step: :collecting_min, noise: %Measurement{}}}
  end

  test "captures again when the lever moved during the noise check", %{
    device: device,
    port: port
  } do
    input = adc_input(device)
    pid = start(input, port)
    samples(pid, port, 3, [500])
    :ok = Session.advance_step(pid)

    state = samples(pid, port, 3, List.duplicate(500, 400) ++ List.duplicate(540, 100))
    assert state.current_step == :measuring_noise
    assert state.noise_attempt == 2
    assert state.noise_sample_count == 0
    assert state.noise == nil

    state = samples(pid, port, 3, still(540))
    assert state.current_step == :collecting_min
    assert state.noise_attempt == 2
  end

  test "a bump or a glitch during the noise check is measured again", %{
    device: device,
    port: port
  } do
    input = adc_input(device)
    pid = start(input, port)
    samples(pid, port, 3, [512])
    :ok = Session.advance_step(pid)

    bump = List.duplicate(512, 200) ++ List.duplicate(700, 100) ++ List.duplicate(512, 200)
    state = samples(pid, port, 3, bump)
    assert state.current_step == :measuring_noise
    assert state.noise_attempt == 2

    state = samples(pid, port, 3, still(512, 250) ++ [900] ++ still(512, 249))
    assert state.current_step == :measuring_noise
    assert state.noise_attempt == 3

    state = samples(pid, port, 3, still(512))
    assert state.current_step == :collecting_min
    assert state.noise.level == 3
  end

  test "after 3 rejected captures the next one is taken as it is", %{
    device: device,
    port: port
  } do
    input = adc_input(device)
    pid = start(input, port)
    samples(pid, port, 3, [512])
    :ok = Session.advance_step(pid)

    bump = List.duplicate(512, 200) ++ List.duplicate(700, 100) ++ List.duplicate(512, 200)

    for attempt <- 2..4 do
      state = samples(pid, port, 3, bump)
      assert state.current_step == :measuring_noise
      assert state.noise_attempt == attempt
    end

    state = samples(pid, port, 3, bump)
    assert state.current_step == :collecting_min
    assert state.noise_attempt == 4
    assert %Measurement{level: level} = state.noise
    assert level >= 8
  end

  test "Gaussian noise is not mistaken for a disturbance", %{device: device, port: port} do
    for sigma <- [1, 3, 8], seed <- 1..3 do
      {:ok, input} =
        Hardware.create_input(device.id, %{pin: 10 + sigma * 4 + seed, input_type: :analog})

      pid = start(input, port)
      :rand.seed(:exsss, {seed, sigma, 7})
      samples(pid, port, input.pin, [512])
      :ok = Session.advance_step(pid)

      state =
        samples(pid, port, input.pin, for(_ <- 1..500, do: round(512 + sigma * :rand.normal())))

      assert state.current_step == :collecting_min, "sigma #{sigma}, seed #{seed}"
      assert state.noise_attempt == 1
      Session.cancel(pid)
    end
  end

  test "a hold needs 125 raw samples", %{device: device, port: port} do
    input = adc_input(device)
    pid = start(input, port)
    through_noise_check(pid, port, 3, 500)

    state = samples(pid, port, 3, List.duplicate(100, 124))
    assert state.hold_required == 125
    refute state.can_advance
    assert {:error, :insufficient_samples} = Session.advance_step(pid)

    # No distinct values needed.
    assert samples(pid, port, 3, [100]).can_advance
  end

  test "calibrates from the medians of the last 125 samples, pulled inward", %{
    device: device,
    port: port
  } do
    input = adc_input(device)
    pid = start(input, port)
    through_noise_check(pid, port, 3, 500)

    # Moving into place first: only the last 125 samples count.
    samples(pid, port, 3, Enum.to_list(300..120//-1) ++ still(100, 200))
    :ok = Session.advance_step(pid)

    samples(pid, port, 3, Enum.flat_map(100..900, &[&1, &1]))
    assert Session.get_public_state(pid).sweep_sample_count < 801
    :ok = Session.advance_step(pid)

    samples(pid, port, 3, still(900, 200))
    :ok = Session.advance_step(pid)

    assert_receive {:calibration_result, _session, {:ok, %Calibration{} = cal}}, 1_000

    # fine = max(1, 2 div 2) = 1
    assert cal.min_value == 101
    assert cal.max_value == 899
    refute cal.is_inverted
    refute cal.has_rollover
    refute cal.circular
    assert cal.filter_level == 3
    refute cal.filter_saturated
    assert cal.noise_peak_to_peak == 1
    assert is_float(cal.noise_sigma)

    assert {:ok, %Input{filter_hysteresis: 2, filter_smoothing: 4}} = Hardware.get_input(input.id)
  end

  test "an inverted lever is pulled inward the other way", %{device: device, port: port} do
    input = adc_input(device)
    pid = start(input, port)
    through_noise_check(pid, port, 3, 500)

    samples(pid, port, 3, List.duplicate(900, 125))
    :ok = Session.advance_step(pid)
    samples(pid, port, 3, Enum.to_list(900..100//-1))
    :ok = Session.advance_step(pid)
    samples(pid, port, 3, List.duplicate(100, 125))
    :ok = Session.advance_step(pid)

    assert_receive {:calibration_result, _session, {:ok, %Calibration{} = cal}}, 1_000
    assert cal.is_inverted
    assert cal.min_value == 899
    assert cal.max_value == 101
  end

  test "a hold flickering across the 1023/0 wrap is the range's edge", %{
    device: device,
    port: port
  } do
    input = adc_input(device)
    pid = start(input, port)
    through_noise_check(pid, port, 3, 500)

    samples(pid, port, 3, for(i <- 1..125, do: if(rem(i, 2) == 0, do: 0, else: 1023)))
    :ok = Session.advance_step(pid)
    samples(pid, port, 3, Enum.to_list(0..400))
    :ok = Session.advance_step(pid)
    samples(pid, port, 3, List.duplicate(400, 125))
    :ok = Session.advance_step(pid)

    assert_receive {:calibration_result, _session, {:ok, %Calibration{} = cal}}, 1_000
    refute cal.is_inverted
    refute cal.has_rollover
    assert cal.min_value == 1
    assert cal.max_value == 399
  end

  test "the direction comes from the holds, not a there-and-back sweep", %{
    device: device,
    port: port
  } do
    input = adc_input(device)
    pid = start(input, port)
    through_noise_check(pid, port, 3, 500)

    samples(pid, port, 3, List.duplicate(100, 125))
    :ok = Session.advance_step(pid)
    samples(pid, port, 3, Enum.to_list(100..900) ++ Enum.to_list(900..100//-1))
    :ok = Session.advance_step(pid)
    samples(pid, port, 3, List.duplicate(900, 125))
    :ok = Session.advance_step(pid)

    assert_receive {:calibration_result, _session, {:ok, %Calibration{} = cal}}, 1_000
    refute cal.is_inverted
    refute cal.has_rollover
    assert cal.min_value == 101
    assert cal.max_value == 899
  end

  describe "a lever whose travel crosses the 1023/0 wrap" do
    # Min at 252, travelling down through 0 to max at 995: 281 counts.
    defp calibrate_across_wrap(device, port, sweep) do
      input = adc_input(device)
      pid = start(input, port)
      through_noise_check(pid, port, 3, 252)

      samples(pid, port, 3, List.duplicate(252, 125))
      :ok = Session.advance_step(pid)
      samples(pid, port, 3, sweep)
      :ok = Session.advance_step(pid)
      samples(pid, port, 3, List.duplicate(995, 125))
      :ok = Session.advance_step(pid)

      assert_receive {:calibration_result, _session, {:ok, %Calibration{} = cal}}, 1_000
      cal
    end

    defp assert_wrapped_calibration(%Calibration{} = cal) do
      assert cal.is_inverted
      assert cal.has_rollover
      assert cal.min_value == 251
      assert cal.max_value == 996
      assert Calculator.total_travel(cal) == 279

      # Monotonic through the wrap: 0 and 1023 are one count apart.
      assert Calculator.normalize(251, cal) == 0
      assert Calculator.normalize(0, cal) == 251
      assert Calculator.normalize(1023, cal) == 252
      assert Calculator.normalize(996, cal) == 279
    end

    test "with a clean jump", %{device: device, port: port} do
      cal =
        calibrate_across_wrap(
          device,
          port,
          Enum.to_list(252..0//-1) ++ Enum.to_list(1023..995//-1)
        )

      assert_wrapped_calibration(cal)
    end

    test "crossed in several steps, as a sensor sampled mid-transition reads it", %{
      device: device,
      port: port
    } do
      sweep = Enum.to_list(252..0//-1) ++ [380, 640, 870] ++ Enum.to_list(1023..995//-1)
      cal = calibrate_across_wrap(device, port, sweep)
      assert_wrapped_calibration(cal)
    end

    test "with a floating stretch at the wrap", %{device: device, port: port} do
      floating = for i <- 1..40, do: 300 + rem(i * 157, 680)
      sweep = Enum.to_list(252..0//-1) ++ floating ++ Enum.to_list(1023..995//-1)
      cal = calibrate_across_wrap(device, port, sweep)
      assert_wrapped_calibration(cal)
    end

    test "swept there and back", %{device: device, port: port} do
      across = Enum.to_list(252..0//-1) ++ [500] ++ Enum.to_list(1023..995//-1)
      cal = calibrate_across_wrap(device, port, across ++ Enum.reverse(across) ++ across)
      assert_wrapped_calibration(cal)
    end
  end

  test "stops when its owner goes away", %{device: device, port: port} do
    input = adc_input(device)
    owner = spawn(fn -> Process.sleep(:infinity) end)

    {:ok, pid} =
      Hardware.start_calibration_session(input, port, raw_stream: true, owner: owner)

    assert_receive {:sent, ^port, %SetRawStream{pin: 3, enable: true}}
    ref = Process.monitor(pid)
    Process.exit(owner, :kill)

    assert_receive {:DOWN, ^ref, :process, ^pid, :normal}, 1_000
    assert_receive {:sent, ^port, %SetRawStream{pin: 3, enable: false}}
    assert Session.whereis(input.id) == nil
  end

  test "a new session for the input replaces the running one", %{device: device, port: port} do
    input = adc_input(device)
    old = start(input, port)
    assert_receive {:sent, ^port, %SetRawStream{pin: 3, enable: true}}
    assert Session.whereis(input.id) == old

    {:ok, new} = Hardware.start_calibration_session(input, port, raw_stream: true)
    on_exit(fn -> if Process.alive?(new), do: Session.cancel(new) end)

    refute Process.alive?(old)
    assert Session.whereis(input.id) == new
    assert_receive {:calibration_result, ^old, {:error, :superseded}}

    # The old session's "off" comes before the new session's "on".
    assert next_raw_stream(port) == false
    assert next_raw_stream(port) == true

    # The new session renews the stream soon after it starts.
    assert_receive {:sent, ^port, %SetRawStream{pin: 3, enable: true}}, 1_000
  end

  test "a still lever in the ready step is not broadcast again and again", %{
    device: device,
    port: port
  } do
    input = adc_input(device)
    pid = start(input, port)
    assert_receive {:session_started, _}

    samples(pid, port, 3, still(512, 200))
    assert count_messages(:sample_collected) == 1
    refute_receive {:sample_collected, _}, 200

    samples(pid, port, 3, [600])
    assert_receive {:sample_collected, %{current_value: 600}}
  end

  test "says when no raw samples arrive, until they do", %{device: device, port: port} do
    input = adc_input(device)
    Session.subscribe(input.id)

    {:ok, pid} =
      Hardware.start_calibration_session(input, port, raw_stream: true, stall_ms: 0)

    on_exit(fn -> if Process.alive?(pid), do: Session.cancel(pid) end)

    send(pid, :check_stall)
    assert Session.get_public_state(pid).stalled
    assert_receive {:sample_collected, %{stalled: true}}

    # The sample clears it at once (stall_ms 0 lets the next check set it again).
    samples(pid, port, 3, [512])
    assert_receive {:sample_collected, %{stalled: false, current_value: 512}}
  end

  test "a noisy input gets a heavy filter", %{device: device, port: port} do
    input = adc_input(device)
    pid = start(input, port)
    samples(pid, port, 3, [500])
    :ok = Session.advance_step(pid)

    noisy = for i <- 1..500, do: 500 + rem(i * 37, 41) - 20
    state = samples(pid, port, 3, noisy)

    assert state.current_step == :collecting_min
    assert %Measurement{level: level} = state.noise
    assert level >= 8
  end

  test "an angle sensor is unwrapped across its 0", %{device: device, port: port} do
    {:ok, input} =
      Hardware.create_input(device.id, %{input_type: :analog, sensor: :mt6701, i2c_address: 0x06})

    pin = input.pin
    pid = start(input, port)

    # Noise around 0: 16383 and 0 are neighbours, not 16383 counts apart.
    samples(pid, port, pin, [0])
    :ok = Session.advance_step(pid)
    state = samples(pid, port, pin, for(i <- 1..500, do: if(rem(i, 2) == 0, do: 0, else: 16_383)))
    assert state.current_step == :collecting_min
    assert state.noise.level == 3

    samples(pid, port, pin, List.duplicate(16_000, 125))
    :ok = Session.advance_step(pid)
    samples(pid, port, pin, Enum.map(16_000..17_384//4, &rem(&1, 16_384)))
    :ok = Session.advance_step(pid)
    samples(pid, port, pin, List.duplicate(1000, 125))
    :ok = Session.advance_step(pid)

    assert_receive {:calibration_result, _session, {:ok, %Calibration{} = cal}}, 1_000
    assert cal.circular
    assert cal.has_rollover
    refute cal.is_inverted
    assert cal.min_value == 16_001
    assert cal.max_value == 999
    assert cal.filter_level == 3
  end

  test "sample broadcasts are throttled", %{device: device, port: port} do
    input = adc_input(device)
    pid = start(input, port)
    assert_receive {:session_started, _}

    samples(pid, port, 3, List.duplicate(512, 200))

    count = count_messages(:sample_collected)
    assert count >= 1
    assert count < 10
  end

  defp next_raw_stream(port) do
    receive do
      {:sent, ^port, %SetRawStream{enable: enable}} -> enable
    after
      1_000 -> flunk("no SetRawStream sent")
    end
  end

  defp count_messages(event, acc \\ 0) do
    receive do
      {^event, _} -> count_messages(event, acc + 1)
    after
      0 -> acc
    end
  end
end
