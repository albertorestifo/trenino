defmodule TreninoWeb.CalibrationWizardNoiseTest do
  use TreninoWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import Trenino.PubSubHelpers

  alias Trenino.Hardware
  alias Trenino.Hardware.Calibration.Session
  alias Trenino.Hardware.Input
  alias Trenino.Serial.Connection
  alias Trenino.Serial.Connection.DeviceConnection
  alias Trenino.Serial.Protocol.SetRawStream

  setup :set_mimic_global

  setup do
    test_pid = self()
    port = "/dev/cu.wizard#{System.unique_integer([:positive])}"

    stub(Circuits.UART, :enumerate, fn -> %{} end)

    stub(Connection, :send_message, fn to_port, message ->
      send(test_pid, {:sent, to_port, message})
      :ok
    end)

    {:ok, device} = Hardware.create_device(%{name: "Noise desk"})
    {:ok, input} = Hardware.create_input(device.id, %{pin: 5, input_type: :analog})

    %{device: device, input: input, port: port}
  end

  defp connect_controller(device, port, version) do
    conn = %DeviceConnection{
      port: port,
      status: :connected,
      device_config_id: device.config_id,
      device_version: version
    }

    stub(Connection, :connected_devices, fn -> [conn] end)
    stub(Connection, :list_devices, fn -> [conn] end)
    conn
  end

  defp open_wizard(conn, device, input, port, version) do
    connect_controller(device, port, version)
    {:ok, view, _} = live(conn, ~p"/configurations/#{device.config_id}")

    view
    |> element("#input-actions-#{input.id} button[phx-click=start_calibration]")
    |> render_click()

    on_exit(fn ->
      for pid <- session_pids(input.id), do: Session.cancel(pid)
    end)

    view
  end

  defp session_pids(input_id), do: List.wrap(Session.whereis(input_id))

  defp raw(port, pin, values) do
    for v <- values,
        do:
          Phoenix.PubSub.broadcast(
            Trenino.PubSub,
            "hardware:raw_samples:#{port}",
            {:raw_sample, port, pin, v}
          )
  end

  defp sync(input_id) do
    [pid] = session_pids(input_id)
    Session.get_public_state(pid)
  end

  defp still(center, n), do: for(i <- 1..n, do: center + rem(i, 2))

  defp count_received(message, acc \\ 0) do
    receive do
      ^message -> count_received(message, acc + 1)
    after
      100 -> acc
    end
  end

  # Ready -> noise check (still capture or the given one) -> both holds -> saved.
  defp calibrate(view, port, input, noise) do
    :ok = wait_for_subscriber("hardware:raw_samples:#{port}")
    raw(port, 5, [500])
    sync(input.id)
    view |> element("button[phx-click=advance_step]") |> render_click()
    raw(port, 5, noise)
    assert sync(input.id).current_step == :collecting_min

    [pid] = session_pids(input.id)
    raw(port, 5, List.duplicate(100, 125))
    sync(input.id)
    :ok = Session.advance_step(pid)
    raw(port, 5, Enum.to_list(100..900//5))
    sync(input.id)
    :ok = Session.advance_step(pid)
    raw(port, 5, List.duplicate(900, 125))
    sync(input.id)

    ref = Process.monitor(pid)
    :ok = Session.advance_step(pid)
    assert_receive {:DOWN, ^ref, :process, ^pid, :normal}, 1_000
    pid
  end

  test "older firmware: no noise step, and a hint to update", %{
    conn: conn,
    device: device,
    input: input,
    port: port
  } do
    view = open_wizard(conn, device, input, port, "3.4.0")

    assert has_element?(view, "#calibration-firmware-hint", "3.5.0")
    refute_received {:sent, ^port, %SetRawStream{}}

    view |> element("button[phx-click=advance_step]") |> render_click()
    refute has_element?(view, "#calibration-noise-step")
    assert render(view) =~ "Set Minimum Position"
  end

  test "firmware 3.5.0: noise check, retry, result and one automatic apply", %{
    conn: conn,
    device: device,
    input: input,
    port: port
  } do
    test_pid = self()

    stub(Hardware, :apply_configuration, fn ^port, device_id ->
      send(test_pid, {:applied, device_id})
      {:ok, device.config_id}
    end)

    view = open_wizard(conn, device, input, port, "3.5.0")
    assert_receive {:sent, ^port, %SetRawStream{pin: 5, enable: true}}
    refute has_element?(view, "#calibration-firmware-hint")

    :ok = wait_for_subscriber("hardware:raw_samples:#{port}")
    raw(port, 5, [500])
    sync(input.id)
    view |> element("button[phx-click=advance_step]") |> render_click()

    assert has_element?(view, "#calibration-noise-step", "Noise check")
    assert render(view) =~ "Take your hand off the lever."
    # Hands-off: no Next button while measuring.
    refute has_element?(view, "button[phx-click=advance_step]")

    # The lever drifts: measured again.
    raw(port, 5, List.duplicate(500, 400) ++ List.duplicate(540, 100))
    assert sync(input.id).noise_attempt == 2

    assert has_element?(
             view,
             "#calibration-noise-retry",
             "The lever moved or was touched, measuring again"
           )

    raw(port, 5, still(540, 500))
    assert sync(input.id).current_step == :collecting_min
    assert render(view) =~ "Set Minimum Position"

    [pid] = session_pids(input.id)
    raw(port, 5, List.duplicate(100, 125))
    sync(input.id)
    :ok = Session.advance_step(pid)
    raw(port, 5, Enum.to_list(100..900//5))
    sync(input.id)
    :ok = Session.advance_step(pid)
    raw(port, 5, List.duplicate(900, 125))
    sync(input.id)

    ref = Process.monitor(pid)
    :ok = Session.advance_step(pid)
    assert_receive {:DOWN, ^ref, :process, ^pid, :normal}, 1_000
    assert_receive {:sent, ^port, %SetRawStream{pin: 5, enable: false}}

    html = render(view)
    assert has_element?(view, "#calibration-filtering-result", "Light · noise ±1")
    refute html =~ "This input is noisy"
    # The result is handled once: its flash is not overwritten by a second pass.
    assert html =~ "Calibration saved. Sending the new filtering to the controller."

    # The filter values changed from the defaults: they were sent to the controller, once.
    device_id = device.id
    assert_receive {:applied, ^device_id}
    assert count_received({:applied, device_id}) == 0
    assert {:ok, %Input{filter_hysteresis: 2, filter_smoothing: 4}} = Hardware.get_input(input.id)

    view |> element("#calibration-filtering-result ~ div button", "Done") |> render_click()
    refute has_element?(view, "#calibration-filtering-result")
    assert has_element?(view, "#input-filtering-#{input.id}", "Light")
  end

  test "a noisy input gets the wiring warning; a failed apply start is tried once", %{
    conn: conn,
    device: device,
    input: input,
    port: port
  } do
    test_pid = self()

    stub(Hardware, :apply_configuration, fn _port, _device_id ->
      send(test_pid, :apply_attempt)
      {:error, :busy}
    end)

    view = open_wizard(conn, device, input, port, "3.5.0")
    noisy = for i <- 1..500, do: 500 + rem(i * 37, 41) - 20
    calibrate(view, port, input, noisy)

    html = render(view)
    assert html =~ "This input is noisy. Check its wiring"
    # The automatic apply could not start: the page asks for an apply as usual.
    assert html =~ "Apply the configuration to send the new filtering to the controller."
    assert_received :apply_attempt
    assert count_received(:apply_attempt) == 0
  end

  test "the session stops with the page that started it", %{
    conn: conn,
    device: device,
    input: input,
    port: port
  } do
    view = open_wizard(conn, device, input, port, "3.5.0")
    [pid] = session_pids(input.id)
    assert_receive {:sent, ^port, %SetRawStream{pin: 5, enable: true}}

    session_ref = Process.monitor(pid)
    # The test client's proxy goes down with the page, and it is linked to the test.
    Process.flag(:trap_exit, true)
    Process.exit(view.pid, :kill)

    assert_receive {:DOWN, ^session_ref, :process, ^pid, :normal}, 1_000
    assert_receive {:sent, ^port, %SetRawStream{pin: 5, enable: false}}
    assert session_pids(input.id) == []
  end

  test "a second wizard for the input replaces the first one's session", %{
    conn: conn,
    device: device,
    input: input,
    port: port
  } do
    first = open_wizard(conn, device, input, port, "3.5.0")
    [old] = session_pids(input.id)
    assert_receive {:sent, ^port, %SetRawStream{pin: 5, enable: true}}

    second = open_wizard(conn, device, input, port, "3.5.0")
    [new] = session_pids(input.id)
    refute new == old
    refute Process.alive?(old)

    # The old session's "stream off" came before the new session's "stream on".
    assert_receive {:sent, ^port, %SetRawStream{pin: 5, enable: false}}
    assert_receive {:sent, ^port, %SetRawStream{pin: 5, enable: true}}

    assert render(first) =~ "started again in another window"
    refute has_element?(first, "#calibration-wizard")

    # The new wizard follows its own session only.
    :ok = wait_for_subscriber("hardware:raw_samples:#{port}")
    raw(port, 5, [500])
    sync(input.id)
    second |> element("button[phx-click=advance_step]") |> render_click()
    assert has_element?(second, "#calibration-noise-step")
  end

  test "events and results of another session are ignored", %{
    conn: conn,
    device: device,
    input: input,
    port: port
  } do
    view = open_wizard(conn, device, input, port, "3.5.0")
    state = sync(input.id)
    stranger = spawn(fn -> :ok end)

    send(view.pid, {:step_changed, %{state | session: stranger, current_step: :collecting_max}})
    refute render(view) =~ "Set Maximum Position"

    {:ok, other} = Hardware.create_input(device.id, %{pin: 6, input_type: :analog})

    {:ok, calibration} =
      Hardware.save_calibration(other.id, %{
        min_value: 1,
        max_value: 2,
        max_hardware_value: 1023,
        is_inverted: false,
        has_rollover: false,
        filter_level: 9
      })

    send(view.pid, {:calibration_result, stranger, {:ok, calibration}})
    html = render(view)
    refute html =~ "Calibration saved"
    assert has_element?(view, "#calibration-wizard")
    assert html =~ "Ready to Calibrate"
  end

  test "the wizard says when no data arrives", %{
    conn: conn,
    device: device,
    input: input,
    port: port
  } do
    view = open_wizard(conn, device, input, port, "3.5.0")
    state = sync(input.id)
    refute has_element?(view, "#calibration-stalled")

    send(view.pid, {:sample_collected, %{state | stalled: true}})

    assert has_element?(
             view,
             "#calibration-stalled",
             "No data from the controller. Apply the configuration to the controller and check its cable."
           )

    send(view.pid, {:sample_collected, state})
    refute has_element?(view, "#calibration-stalled")
  end

  test "a step that cannot advance yet says why on the page", %{
    conn: conn,
    device: device,
    input: input,
    port: port
  } do
    # Firmware without the noise check goes straight from Start to the minimum.
    view = open_wizard(conn, device, input, port, "3.4.0")

    # Start the calibration, then try to move on before any sample has arrived.
    view |> element("button[phx-click='advance_step']") |> render_click()
    assert sync(input.id).current_step == :collecting_min

    # The button is disabled without samples, so send its event directly.
    view
    |> with_target("[data-phx-component]:has(button[phx-click='advance_step'])")
    |> render_click("advance_step", %{})

    # The wizard hands the message to the page, which shows it one message later.
    render(view)
    assert has_element?(view, "#flash-error", "Need more samples. Keep the input steady.")
  end
end
