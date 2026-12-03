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

    %{view: view, device: device, lever: lever, button: button}
  end

  defp connected(device) do
    %DeviceConnection{
      port: @port,
      status: :connected,
      device_config_id: device.config_id,
      device_version: "3.5.0"
    }
  end

  # The text of the value cell, without its markup.
  defp value_cell(view, input) do
    view
    |> element("#input-value-#{input.id}")
    |> render()
    |> String.replace(~r/<[^>]*>/, " ")
  end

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

  test "a button shows every press and release at once and is never marked",
       %{view: view, button: button, lever: lever} do
    # A busy lever must not delay the button.
    for value <- 1..10, do: send(view.pid, {:input_value_updated, @port, lever.pin, value})

    for _ <- 1..3 do
      send(view.pid, {:input_value_updated, @port, button.pin, 1})
      assert value_cell(view, button) =~ "Pressed"
      send(view.pid, {:input_value_updated, @port, button.pin, 0})
      assert value_cell(view, button) =~ "Released"
    end

    send(view.pid, :flush_input_values)
    refute has_element?(view, "#input-throttled-#{button.id}")
  end

  test "applying again does not deliver each value twice",
       %{view: view, device: device, lever: lever} do
    for _ <- 1..3, do: send(view.pid, {:configuration_applied, @port, device, device.config_id})
    send(view.pid, {:devices_updated, []})
    send(view.pid, {:devices_updated, [connected(device)]})
    render(view)

    topic = "hardware:input_values:#{@port}"
    Phoenix.PubSub.broadcast(Trenino.PubSub, topic, {:input_value_updated, @port, lever.pin, 10})
    Phoenix.PubSub.broadcast(Trenino.PubSub, topic, {:input_value_updated, @port, lever.pin, 20})
    assert value_cell(view, lever) =~ "10"

    # One held value is a short delay. A second copy of it would count as throttling.
    send(view.pid, :flush_input_values)
    assert value_cell(view, lever) =~ "20"
    refute has_element?(view, "#input-throttled-#{lever.id}")
  end

  test "a pin the page does not list is throttled too", %{view: view} do
    # A deleted input keeps sending until the next Apply.
    for value <- 1..50, do: send(view.pid, {:input_value_updated, @port, 9, value})
    render(view)
    assert :sys.get_state(view.pid).socket.assigns.input_values[9] == 1

    send(view.pid, :flush_input_values)
    render(view)
    assert :sys.get_state(view.pid).socket.assigns.input_values[9] == 50
  end

  test "applying again drops values held from before", %{view: view, device: device, lever: lever} do
    send(view.pid, {:input_value_updated, @port, lever.pin, 111})
    send(view.pid, {:input_value_updated, @port, lever.pin, 222})
    send(view.pid, {:configuration_applied, @port, device, device.config_id})
    send(view.pid, :flush_input_values)
    refute value_cell(view, lever) =~ "222"
  end

  test "matrix buttons are shown at once, other virtual pins are throttled", %{conn: conn} do
    {:ok, device} = Hardware.create_device(%{name: "Panel"})

    {:ok, _matrix} =
      Hardware.create_matrix(device.id, %{name: "Keys", row_pins: [2, 3], col_pins: [4, 5]})

    {:ok, view, _} = live(conn, ~p"/configurations/#{device.config_id}")
    send(view.pid, {:devices_updated, [connected(device)]})

    values = fn pin -> :sys.get_state(view.pid).socket.assigns.input_values[pin] end

    # Pins 128..131 are the matrix; 140 is nothing this page knows.
    for pin <- [131, 140],
        value <- [1, 0, 1],
        do: send(view.pid, {:input_value_updated, @port, pin, value})

    render(view)
    assert values.(131) == 1
    assert values.(140) in [nil, 1]

    send(view.pid, {:input_value_updated, @port, 131, 0})
    send(view.pid, {:input_value_updated, @port, 140, 0})
    render(view)
    assert values.(131) == 0
    refute values.(140) == 0
  end

  test "values from another controller are ignored", %{view: view, lever: lever} do
    send(view.pid, {:input_value_updated, "/dev/other", lever.pin, 777})
    refute value_cell(view, lever) =~ "777"
  end

  test "a value held when the controller goes away never shows",
       %{view: view, device: device, lever: lever} do
    for value <- 100..400, do: send(view.pid, {:input_value_updated, @port, lever.pin, value})
    send(view.pid, :flush_input_values)
    assert has_element?(view, "#input-throttled-#{lever.id}")

    for value <- 500..600, do: send(view.pid, {:input_value_updated, @port, lever.pin, value})
    send(view.pid, {:devices_updated, []})
    send(view.pid, :flush_input_values)

    refute value_cell(view, lever) =~ "600"
    refute has_element?(view, "#input-throttled-#{lever.id}")

    # Back on the same port: values show again, without the old label.
    send(view.pid, {:devices_updated, [connected(device)]})
    send(view.pid, {:input_value_updated, @port, lever.pin, 42})
    send(view.pid, :flush_input_values)
    assert value_cell(view, lever) =~ "42"
    refute has_element?(view, "#input-throttled-#{lever.id}")
  end
end
