defmodule TreninoWeb.InputFaultTest do
  use TreninoWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias Trenino.Hardware
  alias Trenino.Hardware.ConfigurationManager
  alias Trenino.Serial.Connection.DeviceConnection
  alias Trenino.Serial.Protocol.InputFault

  setup :set_mimic_global

  @port "/dev/cu.usbmodem-faults"

  setup do
    Mimic.stub(Circuits.UART, :enumerate, fn -> %{} end)
    {:ok, device} = Hardware.create_device(%{name: "Desk panel"})

    {:ok, input} =
      Hardware.create_input(device.id, %{pin: 3, input_type: :analog, name: "Left lever"})

    on_exit(fn ->
      send(ConfigurationManager, {:devices_updated, []})
      :sys.get_state(ConfigurationManager)
    end)

    %{device: device, input: input}
  end

  defp connected(config_id) do
    %DeviceConnection{
      port: @port,
      status: :connected,
      device_config_id: config_id,
      device_version: "3.6.0"
    }
  end

  defp report(reason) do
    send(ConfigurationManager, {:serial_message, @port, %InputFault{pin: 3, reason: reason}})
    :sys.get_state(ConfigurationManager)
  end

  defp open_page(conn, device) do
    {:ok, view, _} = live(conn, ~p"/configurations/#{device.config_id}")
    send(view.pid, {:devices_updated, [connected(device.config_id)]})
    render(view)
    view
  end

  test "a disconnected lever shows what to check, everywhere and on its row", %{
    conn: conn,
    device: device,
    input: input
  } do
    view = open_page(conn, device)
    report(:open)
    render(view)

    assert has_element?(view, "#input-fault-banner", "Left lever")
    assert has_element?(view, "#input-fault-banner", "is disabled for this session")

    assert has_element?(
             view,
             "#input-fault-banner a[href='/configurations/#{device.config_id}#inputs']"
           )

    assert has_element?(view, "#input-fault-3", "Nothing is connected to its signal pin")
    assert has_element?(view, "#input-fault-3", "wiper")
    refute has_element?(view, "#input-fault-3 button", "Re-enable")
    assert has_element?(view, "#input-disabled-#{input.id}", "Disabled")
    refute has_element?(view, "#input-actions-#{input.id}", "Calibrate")
  end

  test "once the signal looks right the input can be re-enabled", %{
    conn: conn,
    device: device,
    input: input
  } do
    view = open_page(conn, device)
    report(:open)
    report(:ok)
    render(view)

    assert has_element?(view, "#input-disabled-#{input.id}", "Ready to re-enable")
    assert has_element?(view, "#input-fault-banner", "can be re-enabled")

    view |> element("#input-fault-3 button", "Re-enable") |> render_click()
    :sys.get_state(ConfigurationManager)
    render(view)

    refute has_element?(view, "#input-fault-3")
    refute has_element?(view, "#input-fault-banner")
    refute has_element?(view, "#input-disabled-#{input.id}")
    assert %{} == ConfigurationManager.input_faults(@port)
  end

  test "the banner shows on other pages too", %{conn: conn, device: device} do
    report(:no_response)
    {:ok, view, _} = live(conn, ~p"/trains")
    send(view.pid, {:devices_updated, [connected(device.config_id)]})

    assert has_element?(view, "#input-fault-banner", "Left lever")
    assert has_element?(view, "#input-fault-banner", "Desk panel")
  end
end
