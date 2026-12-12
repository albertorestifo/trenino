defmodule TreninoWeb.GaugeBindingWizardTest do
  # Complements the "train gauge bindings" tests in gauge_setup_test.exs (adding a
  # binding, the enable gate, stale feedback) with editing, the endpoint browser,
  # deleting, toggling and the card states. The wizard calls Trenino.Hardware and
  # the simulator client from the LiveView process, so the Mimic stubs are global.
  use TreninoWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import Trenino.GaugeFixtures

  alias Trenino.Hardware
  alias Trenino.Simulator
  alias Trenino.Simulator.{Client, ConnectionState}
  alias Trenino.Train
  alias Trenino.Train.GaugeBinding

  setup :set_mimic_global

  # The wizard component's root element, for events sent without a button.
  @wizard "[data-phx-component]:has(> #gauge-bindings)"

  setup do
    stub(Hardware, :gauge_link, fn _ -> {:ok, "/dev/ttyGAUGE"} end)
    {:ok, device} = Hardware.create_device(%{name: "Panel"})
    gauge = gauge_fixture(device.id, %{name: "Speed dial"})

    {:ok, _} =
      Hardware.save_dial_calibration(gauge, %{
        points: [%{value: 0, position: 0}, %{value: 160, position: 3000}],
        output_unit: :kmh,
        reviewed: true
      })

    {:ok, calibrated} = Hardware.get_gauge(gauge.id)

    {:ok, train} =
      Train.create_train(%{name: "Class 323", identifiers: [%{identifier: "Class323"}]})

    %{device: device, train: train, calibrated: calibrated}
  end

  defp connect_simulator do
    client = Client.new("http://localhost:31270", "key")
    stub(Simulator, :get_status, fn -> %ConnectionState{status: :connected, client: client} end)

    stub(Client, :list, fn
      _client, nil ->
        {:ok, %{"Nodes" => [%{"NodeName" => "CurrentDrivableActor"}], "Endpoints" => []}}

      _client, "CurrentDrivableActor" ->
        {:ok,
         %{
           "Nodes" => [],
           "Endpoints" => [%{"Name" => "Function.HUD_GetSpeed", "Writable" => false}]
         }}
    end)
  end

  defp open_train(conn, train) do
    {:ok, view, _} = live(conn, ~p"/trains/#{train.id}")
    render(view)
    view
  end

  defp binding_fixture(train, gauge, attrs \\ %{}) do
    {:ok, binding} =
      Train.create_gauge_binding(
        train.id,
        Map.merge(
          %{gauge_id: gauge.id, name: "Speedometer", endpoint: "Speed", input_unit: :mps},
          attrs
        )
      )

    binding
  end

  # The page forwards runtime events with send_update, one message later.
  defp push_runtime(view, binding, status) do
    send(view.pid, {:gauge_binding_updated, binding.id, status})
    _ = render(view)
    render(view)
  end

  test "edits a saved binding in place", %{conn: conn, train: train, calibrated: gauge} do
    binding = binding_fixture(train, gauge, %{multiplier: 3.6, stale_after_ms: 2000})
    view = open_train(conn, train)

    view |> element("#gauge-edit-#{binding.id}") |> render_click()

    assert has_element?(view, "input[name='gauge_binding[name]'][value='Speedometer']")
    assert has_element?(view, "input[name='gauge_binding[endpoint]'][value='Speed']")
    assert has_element?(view, "input[name='gauge_binding[multiplier]'][value='3.6']")
    assert has_element?(view, "input[name='gauge_binding[stale_after_ms]'][value='2000']")

    view
    |> form("#gauge-binding-form",
      gauge_binding: %{name: "Speed (km/h)", endpoint: "HUD_GetSpeed", offset: "1.5"}
    )
    |> render_submit()

    assert [%GaugeBinding{id: id, name: "Speed (km/h)", endpoint: "HUD_GetSpeed", offset: 1.5}] =
             Train.list_gauge_bindings(train.id)

    assert id == binding.id
    refute has_element?(view, "#gauge-binding-form")
    assert render(view) =~ "Gauge binding saved"
  end

  test "an invalid save keeps the form and names the problem", %{conn: conn, train: train} do
    view = open_train(conn, train)
    view |> element("#gauge-add") |> render_click()

    view
    |> form("#gauge-binding-form",
      gauge_binding: %{name: "", endpoint: "Speed", stale_after_ms: "10"}
    )
    |> render_submit()

    assert has_element?(view, "#gauge-binding-form")
    assert render(view) =~ "can&#39;t be blank"
    assert render(view) =~ "must be greater than or equal to 500"
    assert Train.list_gauge_bindings(train.id) == []
  end

  test "cancel closes the form without saving", %{conn: conn, train: train} do
    view = open_train(conn, train)
    view |> element("#gauge-add") |> render_click()

    view
    |> form("#gauge-binding-form", gauge_binding: %{name: "Draft"})
    |> render_change()

    view |> element("#gauge-binding-form button", "Cancel") |> render_click()

    refute has_element?(view, "#gauge-binding-form")
    assert Train.list_gauge_bindings(train.id) == []
  end

  test "events that need an open form are refused without one", %{conn: conn, train: train} do
    view = open_train(conn, train)

    view
    |> with_target(@wizard)
    |> render_click("save", %{"gauge_binding" => %{"name" => "Sneaky"}})

    assert render(view) =~ "Open a gauge configuration before continuing."
    assert Train.list_gauge_bindings(train.id) == []
  end

  test "a stale binding id is reported, not crashed on", %{
    conn: conn,
    train: train,
    calibrated: gauge
  } do
    binding = binding_fixture(train, gauge)
    view = open_train(conn, train)

    view |> with_target(@wizard) |> render_click("edit", %{"id" => "#{binding.id + 1000}"})
    assert render(view) =~ "Binding not found"

    view |> with_target(@wizard) |> render_click("delete", %{"id" => "#{binding.id + 1000}"})
    assert [%GaugeBinding{}] = Train.list_gauge_bindings(train.id)
  end

  test "deletes a binding", %{conn: conn, train: train, calibrated: gauge} do
    binding = binding_fixture(train, gauge)
    view = open_train(conn, train)
    assert has_element?(view, "#gauge-binding-#{binding.id}")

    view |> element("#gauge-delete-#{binding.id}") |> render_click()

    refute has_element?(view, "#gauge-binding-#{binding.id}")
    assert Train.list_gauge_bindings(train.id) == []
    assert has_element?(view, "#gauge-bindings [data-section-empty]")
  end

  test "toggles a binding on a calibrated gauge on and off", %{
    conn: conn,
    train: train,
    calibrated: gauge
  } do
    binding = binding_fixture(train, gauge)
    view = open_train(conn, train)
    assert has_element?(view, "#gauge-status-#{binding.id}", "Off")

    view |> element("#gauge-toggle-#{binding.id}") |> render_click()
    assert [%GaugeBinding{enabled: true}] = Train.list_gauge_bindings(train.id)

    view |> element("#gauge-toggle-#{binding.id}") |> render_click()
    assert [%GaugeBinding{enabled: false}] = Train.list_gauge_bindings(train.id)
  end

  describe "with the simulator connected" do
    setup do
      connect_simulator()
      :ok
    end

    test "the endpoint browser fills in the endpoint", %{conn: conn, train: train} do
      view = open_train(conn, train)
      view |> element("#gauge-add") |> render_click()
      refute render(view) =~ "Offline editing"

      view |> element("#gauge-binding-form button", "Browse simulator API") |> render_click()

      view
      |> element("button[phx-click='navigate'][phx-value-node='CurrentDrivableActor']")
      |> render_click()

      view
      |> element(
        "button[phx-click='select'][phx-value-path='CurrentDrivableActor.Function.HUD_GetSpeed']"
      )
      |> render_click()

      # The page routes the selection to the wizard with send_update.
      _ = render(view)

      assert has_element?(
               view,
               "input[name='gauge_binding[endpoint]'][value='CurrentDrivableActor.Function.HUD_GetSpeed']"
             )

      # The browser toggles closed again.
      view |> element("#gauge-binding-form button", "Browse simulator API") |> render_click()
      refute has_element?(view, "button[phx-value-node='Function.HUD_GetSpeed']")
    end

    test "a selection meant for an earlier form is ignored", %{conn: conn, train: train} do
      view = open_train(conn, train)
      view |> element("#gauge-add") |> render_click()

      view
      |> form("#gauge-binding-form", gauge_binding: %{endpoint: "Typed"})
      |> render_change()

      send(view.pid, {:api_explorer_select, "gauge:0", "Somewhere.Else"})
      _ = render(view)

      assert has_element?(view, "input[name='gauge_binding[endpoint]'][value='Typed']")
    end

    test "an enabled binding with a live sample shows its value in the dial's unit", %{
      conn: conn,
      train: train,
      calibrated: gauge
    } do
      binding = binding_fixture(train, gauge, %{enabled: true})
      view = open_train(conn, train)
      assert has_element?(view, "#gauge-status-#{binding.id}", "Ready")

      push_runtime(view, binding, %{
        sample: 20.0,
        value: 72.0,
        target: 1361,
        stale: false,
        failure: nil
      })

      assert has_element?(view, "#gauge-status-#{binding.id}", "Live")
      assert has_element?(view, "#gauge-binding-#{binding.id} .tabular-nums", "72.0 km/h")
    end

    test "a hardware failure explains why the needle is still", %{
      conn: conn,
      train: train,
      calibrated: gauge
    } do
      binding = binding_fixture(train, gauge, %{enabled: true})
      view = open_train(conn, train)

      push_runtime(view, binding, %{
        sample: 20.0,
        value: 72.0,
        target: 1361,
        stale: false,
        failure: {:error, :device_not_connected}
      })

      assert has_element?(view, "#gauge-status-#{binding.id}", "Not moving")
      assert has_element?(view, "#gauge-note-#{binding.id}")
    end

    test "a device that needs an Apply blocks the binding and links to the gauge", %{
      conn: conn,
      train: train,
      calibrated: gauge
    } do
      stub(Hardware, :gauge_link, fn _ -> {:error, :needs_apply} end)
      binding = binding_fixture(train, gauge, %{enabled: true})
      view = open_train(conn, train)

      assert has_element?(view, "#gauge-status-#{binding.id}", "Not moving")
      assert has_element?(view, "#gauge-blocker-#{binding.id}", "Apply the configuration first")
      assert has_element?(view, "#gauge-binding-#{binding.id} a.btn", "Open gauge")
    end
  end

  test "offline, an enabled binding says the simulator is not connected", %{
    conn: conn,
    train: train,
    calibrated: gauge
  } do
    binding = binding_fixture(train, gauge, %{enabled: true})
    view = open_train(conn, train)

    assert has_element?(view, "#gauge-blocker-#{binding.id}", "The simulator is not connected")
    refute has_element?(view, "#gauge-binding-#{binding.id} a.btn")

    view |> element("#gauge-add") |> render_click()
    assert render(view) =~ "Offline editing"
    refute has_element?(view, "#gauge-binding-form button", "Browse simulator API")
  end
end
