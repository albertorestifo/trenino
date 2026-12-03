defmodule TreninoWeb.CalibrationWizardNoiseTest do
  use TreninoWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import Trenino.PubSubHelpers

  alias Trenino.Hardware
  alias Trenino.Hardware.Calibration.Session
  alias Trenino.Hardware.Calibration.SessionSupervisor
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

  defp session_pids(input_id) do
    for {_, pid, _, _} <- DynamicSupervisor.which_children(SessionSupervisor),
        is_pid(pid),
        Session.get_state(pid).input_id == input_id,
        do: pid
  end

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

  test "firmware 3.5.0: noise check, retry, result and automatic apply", %{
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
    assert has_element?(view, "#calibration-noise-retry", "The lever moved, measuring again")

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

    assert has_element?(view, "#calibration-filtering-result", "Light · noise ±1")
    refute render(view) =~ "This input is noisy"

    # The filter values changed from the defaults: they were sent to the controller.
    device_id = device.id
    assert_receive {:applied, ^device_id}
    assert {:ok, %Input{filter_hysteresis: 2, filter_smoothing: 4}} = Hardware.get_input(input.id)

    view |> element("#calibration-filtering-result ~ div button", "Done") |> render_click()
    refute has_element?(view, "#calibration-filtering-result")
    assert has_element?(view, "#input-filtering-#{input.id}", "Light")
  end

  test "a noisy input gets the wiring warning", %{
    conn: conn,
    device: device,
    input: input,
    port: port
  } do
    stub(Hardware, :apply_configuration, fn _port, _device_id -> {:error, :busy} end)

    view = open_wizard(conn, device, input, port, "3.5.0")
    :ok = wait_for_subscriber("hardware:raw_samples:#{port}")
    raw(port, 5, [500])
    sync(input.id)
    view |> element("button[phx-click=advance_step]") |> render_click()

    raw(port, 5, for(i <- 1..500, do: 500 + rem(i * 37, 41) - 20))
    assert sync(input.id).noise.level >= 8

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

    html = render(view)
    assert html =~ "This input is noisy. Check its wiring"
    # The automatic apply could not start: the page asks for an apply as usual.
    assert html =~ "Apply the configuration to send the new filtering to the controller."
  end
end
