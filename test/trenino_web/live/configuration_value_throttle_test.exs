defmodule TreninoWeb.ConfigurationValueThrottleTest do
  use TreninoWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias Trenino.Hardware
  alias Trenino.Serial.Connection.DeviceConnection

  setup :set_mimic_global

  @port "/dev/cu.usbmodem-throttle"

  setup %{conn: conn} do
    Mimic.stub(Circuits.UART, :enumerate, fn -> %{} end)
    {:ok, device} = Hardware.create_device(%{name: "Desk"})
    {:ok, lever} = Hardware.create_input(device.id, %{pin: 3, input_type: :analog})
    {:ok, button} = Hardware.create_input(device.id, %{pin: 5, input_type: :button, debounce: 5})

    {:ok, view, _} = live(conn, ~p"/configurations/#{device.config_id}")

    send(
      view.pid,
      {:devices_updated,
       [
         %DeviceConnection{
           port: @port,
           status: :connected,
           device_config_id: device.config_id,
           device_version: "3.5.0"
         }
       ]}
    )

    %{view: view, lever: lever, button: button}
  end

  defp value_cell(view, input), do: view |> element("#input-value-#{input.id}") |> render()

  test "a flood of values is shown at the page's pace and marked as throttled",
       %{view: view, lever: lever} do
    for value <- 100..400, do: send(view.pid, {:input_value_updated, @port, lever.pin, value})

    # The first value shows at once, the rest wait for the flush.
    assert value_cell(view, lever) =~ "100"
    refute has_element?(view, "#input-throttled-#{lever.id}")

    send(view.pid, :flush_input_values)
    assert value_cell(view, lever) =~ "400"
    assert has_element?(view, "#input-throttled-#{lever.id}", "Throttled")
  end

  test "a button press and release are both shown and never marked",
       %{view: view, button: button} do
    send(view.pid, {:input_value_updated, @port, button.pin, 1})
    assert value_cell(view, button) =~ "Pressed"

    send(view.pid, {:input_value_updated, @port, button.pin, 0})
    send(view.pid, :flush_input_values)
    assert value_cell(view, button) =~ "Released"
    refute has_element?(view, "#input-throttled-#{button.id}")
  end
end
