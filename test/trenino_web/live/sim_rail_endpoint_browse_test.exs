defmodule TreninoWeb.SimRailEndpointBrowseTest do
  use TreninoWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias Trenino.Hardware
  alias Trenino.SimRailFixtures
  alias Trenino.Simulator
  alias Trenino.Simulator.Backend.SimRail
  alias Trenino.Simulator.ConnectionState
  alias Trenino.Train, as: TrainContext

  setup :set_mimic_global

  @profile "4e_eu07-193"

  setup do
    {:ok, handle} = SimRail.connect(%{url: "http://127.0.0.1:31275", api_key: nil})
    schema = SimRailFixtures.schema(@profile)
    values = SimRailFixtures.values(@profile)

    stub(Simulator, :get_status, fn ->
      %ConnectionState{status: :connected, backend: SimRail, client: handle}
    end)

    stub(Req, :get, fn
      _req, [url: "/api/v1/vehicle"] ->
        {:ok, Req.Response.new(status: 200, body: schema)}

      _req, [url: "/api/v1/values", params: [paths: pattern]] ->
        prefix = String.trim_trailing(pattern, "*")
        body = Map.filter(values, fn {path, _} -> String.starts_with?(path, prefix) end)
        {:ok, Req.Response.new(status: 200, body: body)}
    end)

    {:ok, device} = Hardware.create_device(%{name: "Panel"})
    {:ok, _output} = Hardware.create_output(device.id, %{pin: 7, name: "Brake lamp"})

    {:ok, train} =
      TrainContext.create_train(%{name: "EU07", identifiers: [%{identifier: "4e/eu07-193"}]})

    %{train: train}
  end

  test "the LED output wizard browses SimRail groups and selects a Group.field path", %{
    conn: conn,
    train: train
  } do
    {:ok, view, _} = live(conn, ~p"/trains/#{train.id}")
    view |> element("#add-output-binding") |> render_click()

    group = "button[phx-click='navigate'][phx-value-node='Physics_Output_EU07']"
    assert has_element?(view, group)

    view |> element(group) |> render_click()

    # Fields list with their current values (rounded for display).
    assert has_element?(view, "button[phx-value-node='brakecyl1_pressure']", "4.14")

    view
    |> element("button[phx-click='select'][phx-value-path='Physics_Output_EU07.velocity']")
    |> render_click()

    assert render(view) =~ "Select output"
  end

  test "the button wizard hides auto-detect, which only works with Train Sim World", %{
    conn: conn,
    train: train
  } do
    {:ok, element} = TrainContext.create_element(train.id, %{name: "Horn", type: :button})

    {:ok, view, _} = live(conn, ~p"/trains/#{train.id}")
    # Let the nav hook load the (stubbed) SimRail connection first.
    render(view)
    view |> element("#configure-element-#{element.id}") |> render_click()
    view |> element("button[phx-click='choose_simulator_binding']") |> render_click()

    assert has_element?(view, "button[phx-value-node='Physics_Output_EU07']")
    refute render(view) =~ "Auto-Detect Control"
  end

  describe "the button wizard" do
    setup %{train: train} do
      {:ok, element} = TrainContext.create_element(train.id, %{name: "Horn", type: :button})
      %{element: element}
    end

    defp browse_to_drive_handle(view, element, open? \\ true) do
      if open? do
        # Let the nav hook load the (stubbed) SimRail connection first.
        render(view)
        view |> element("#configure-element-#{element.id}") |> render_click()
      end

      view |> element("button[phx-click='choose_simulator_binding']") |> render_click()

      view
      |> element("button[phx-click='navigate'][phx-value-node='Physics_Input_General']")
      |> render_click()

      view |> element("input[name='search']") |> render_keyup(%{"value" => "drive"})
    end

    defp assert_test_step(view) do
      refute has_element?(view, "button[phx-value-node='drive_handle']")
      assert render(view) =~ "Selected Endpoint"
      assert render(view) =~ "Physics_Input_General.drive_handle"
    end

    test "selecting a found field from the list moves on to the test step", %{
      conn: conn,
      train: train,
      element: element
    } do
      {:ok, view, _} = live(conn, ~p"/trains/#{train.id}")
      browse_to_drive_handle(view, element)

      view
      |> element(
        "button[phx-click='select'][phx-value-path='Physics_Input_General.drive_handle']"
      )
      |> render_click()

      assert_test_step(view)
    end

    test "Select This Path in the preview moves on to the test step", %{
      conn: conn,
      train: train,
      element: element
    } do
      {:ok, view, _} = live(conn, ~p"/trains/#{train.id}")
      browse_to_drive_handle(view, element)

      view
      |> element("button[phx-click='navigate'][phx-value-node='drive_handle']")
      |> render_click()

      view |> element("button", "Select This Path") |> render_click()

      assert_test_step(view)
    end

    defp select_drive_handle(view) do
      view
      |> element(
        "button[phx-click='select'][phx-value-path='Physics_Input_General.drive_handle']"
      )
      |> render_click()
    end

    test "a path picked after backing out of Trigger Sequence binds the simulator", %{
      conn: conn,
      train: train,
      element: element
    } do
      {:ok, view, _} = live(conn, ~p"/trains/#{train.id}")
      render(view)
      view |> element("#configure-element-#{element.id}") |> render_click()
      view |> element("button[phx-click='choose_sequence_binding']") |> render_click()
      view |> element("button[phx-click='back_to_browsing']") |> render_click()

      browse_to_drive_handle(view, element, false)
      select_drive_handle(view)

      assert_test_step(view)
    end

    test "a sequence binding switched to a picked path saves as a simulator binding", %{
      conn: conn,
      train: train,
      element: element
    } do
      {:ok, device} = Hardware.create_device(%{name: "Buttons"})

      {:ok, input} =
        Hardware.create_input(device.id, %{pin: 5, input_type: :button, debounce: 20})

      {:ok, on_seq} = TrainContext.create_sequence(train.id, %{name: "On"})
      {:ok, off_seq} = TrainContext.create_sequence(train.id, %{name: "Off"})

      {:ok, _} =
        TrainContext.create_button_binding(element.id, input.id, %{
          mode: :sequence,
          hardware_type: :latching,
          on_sequence_id: on_seq.id,
          off_sequence_id: off_seq.id
        })

      {:ok, view, _} = live(conn, ~p"/trains/#{train.id}")
      render(view)
      view |> element("#configure-element-#{element.id}") |> render_click()
      # The existing binding opens on the test step; back leads to the type choice.
      view |> element("button[phx-click='back_to_browsing']") |> render_click()

      browse_to_drive_handle(view, element, false)
      select_drive_handle(view)
      view |> element("button[phx-click='save_button_config']") |> render_click()

      assert {:ok, binding} = TrainContext.get_button_binding(element.id)
      assert binding.mode == :simple
      assert binding.endpoint == "Physics_Input_General.drive_handle"
      assert binding.on_sequence_id == nil
      assert binding.off_sequence_id == nil
    end

    test "a newly picked path starts value detection over", %{
      conn: conn,
      train: train,
      element: element
    } do
      {:ok, view, _} = live(conn, ~p"/trains/#{train.id}")
      browse_to_drive_handle(view, element)
      select_drive_handle(view)

      view |> element("button", "Start Detection") |> render_click()
      refute has_element?(view, "button", "Start Detection")

      view |> element("button[phx-click='back_to_browsing']") |> render_click()

      view
      |> element("button[phx-click='navigate'][phx-value-node='Physics_Input_General']")
      |> render_click()

      select_drive_handle(view)

      assert_test_step(view)
      assert has_element?(view, "button", "Start Detection")
    end

    test "a keystroke chosen after a detected endpoint survives a reconnect", %{
      conn: conn,
      train: train,
      element: element
    } do
      {:ok, view, _} = live(conn, ~p"/trains/#{train.id}")
      browse_to_drive_handle(view, element)

      send(
        view.pid,
        {:api_explorer_button_detected,
         %{endpoint: "Physics_Input_General.drive_handle", suggested_on: 1.0, suggested_off: 0.0}}
      )

      assert_test_step(view)

      view
      |> element("#button-binding-fields-form")
      |> render_change(%{"binding_mode" => "keystroke"})

      view |> element("button[phx-click='start_keystroke_capture']") |> render_click()

      view
      |> element("#keystroke-capture")
      |> render_hook("keystroke_captured", %{"keystroke" => "CTRL+Q"})

      assert render(view) =~ "CTRL+Q"

      {:ok, new_handle} = SimRail.connect(%{url: "http://127.0.0.1:31275", api_key: "new"})

      send(
        view.pid,
        {:simulator_status_changed,
         %ConnectionState{status: :connected, backend: SimRail, client: new_handle}}
      )

      assert render(view) =~ "CTRL+Q"
    end

    test "going back keeps the wizard browsing when the connection updates", %{
      conn: conn,
      train: train,
      element: element
    } do
      {:ok, view, _} = live(conn, ~p"/trains/#{train.id}")
      browse_to_drive_handle(view, element)

      view
      |> element(
        "button[phx-click='select'][phx-value-path='Physics_Input_General.drive_handle']"
      )
      |> render_click()

      assert_test_step(view)
      view |> element("button[phx-click='back_to_browsing']") |> render_click()

      # A reconnect hands the wizard a new client and the page's other assigns
      # again; the earlier selection must not be applied a second time.
      {:ok, new_handle} = SimRail.connect(%{url: "http://127.0.0.1:31275", api_key: "new"})

      send(
        view.pid,
        {:simulator_status_changed,
         %ConnectionState{
           status: :connected,
           backend: SimRail,
           client: new_handle,
           last_check: DateTime.utc_now()
         }}
      )

      refute render(view) =~ "Selected Endpoint"
      assert has_element?(view, "button[phx-value-node='Physics_Input_General']")
    end
  end
end
