defmodule TreninoWeb.OutputBindingWizardTest do
  # The train page and its wizard call the simulator client from the LiveView
  # process, so the Mimic stubs are global.
  use TreninoWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias Trenino.Hardware
  alias Trenino.Simulator
  alias Trenino.Simulator.{Client, ConnectionState}
  alias Trenino.Train, as: TrainContext
  alias Trenino.Train.{OutputBinding, OutputController}

  setup :set_mimic_global

  @speed "CurrentDrivableActor.Function.HUD_GetSpeed"

  setup do
    client = Client.new("http://localhost:31270", "key")

    stub(Simulator, :get_status, fn ->
      %ConnectionState{status: :connected, client: client}
    end)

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

    stub(OutputController, :reload_bindings, fn -> :ok end)

    {:ok, device} = Hardware.create_device(%{name: "Desk panel"})
    {:ok, brake} = Hardware.create_output(device.id, %{pin: 7, name: "Brake lamp"})
    {:ok, unnamed} = Hardware.create_output(device.id, %{pin: 9})

    {:ok, train} =
      TrainContext.create_train(%{name: "Class 66", identifiers: [%{identifier: "BR_Class_66"}]})

    %{train: train, brake: brake, unnamed: unnamed}
  end

  defp open_train(conn, train) do
    {:ok, view, _} = live(conn, ~p"/trains/#{train.id}")
    # Let the nav hook pick up the (stubbed) simulator connection.
    render(view)
    view
  end

  defp open_wizard(conn, train) do
    view = open_train(conn, train)
    view |> element("#add-output-binding") |> render_click()
    view
  end

  defp choose_speed_endpoint(view) do
    view
    |> element("button[phx-click='navigate'][phx-value-node='CurrentDrivableActor']")
    |> render_click()

    view
    |> element("button[phx-click='select'][phx-value-path='#{@speed}']")
    |> render_click()
  end

  defp choose_output(view, output) do
    view
    |> element("button[phx-click='select_output'][phx-value-output-id='#{output.id}']")
    |> render_click()
  end

  defp choose_led(view) do
    view
    |> element("button[phx-click='select_output_type'][phx-value-type='led']")
    |> render_click()
  end

  defp condition(view, params) do
    view |> element("#output-binding-condition-form") |> render_change(params)
  end

  defp save_button(view), do: element(view, "button[phx-click='save']")

  test "walks the four steps and saves a numeric binding", %{
    conn: conn,
    train: train,
    brake: brake
  } do
    view = open_wizard(conn, train)
    assert render(view) =~ "Add output binding"

    choose_speed_endpoint(view)
    assert render(view) =~ "Select output"
    assert has_element?(view, "button[phx-click='select_output']", "Brake lamp")
    assert has_element?(view, "button[phx-click='select_output']", "Desk panel - Pin")
    # An output with no name is shown by its pin.
    assert has_element?(view, "button[phx-click='select_output']", "Output 9")

    choose_output(view, brake)
    assert render(view) =~ "Select output type"

    choose_led(view)
    assert has_element?(view, "#output-binding-condition-form")
    assert render(view) =~ @speed
    assert render(view) =~ "Brake lamp (Desk panel)"

    # Nothing to save until the binding has a name.
    assert has_element?(view, "button[phx-click='save'][disabled]")
    assert render(view) =~ "LED turns ON when value &gt; 0.0"

    condition(view, %{"name" => "Overspeed", "operator" => "gte", "value_a" => "44.704"})
    refute has_element?(view, "button[phx-click='save'][disabled]")
    assert render(view) =~ "LED turns ON when value &gt;= 44.7"

    expect(OutputController, :reload_bindings, fn -> :ok end)
    save_button(view) |> render_click()

    assert [
             %OutputBinding{
               name: "Overspeed",
               endpoint: @speed,
               output_id: output_id,
               output_type: :led,
               operator: :gte,
               value_a: 44.7,
               value_b: nil
             }
           ] = TrainContext.list_output_bindings(train.id)

    assert output_id == brake.id
    refute has_element?(view, "#output-binding-condition-form")
    assert render(view) =~ "Output binding saved"
    assert has_element?(view, "#output-bindings td", "Overspeed")
  end

  test "between needs both ends, and only between keeps the second value", %{
    conn: conn,
    train: train,
    brake: brake
  } do
    view = open_wizard(conn, train)
    choose_speed_endpoint(view)
    choose_output(view, brake)
    choose_led(view)

    condition(view, %{"name" => "Window", "operator" => "between", "value_a" => "10"})
    assert render(view) =~ "LED turns ON when 10.0 &lt;= value &lt;= ?"
    assert has_element?(view, "input[name='value_b']")
    assert has_element?(view, "button[phx-click='save'][disabled]")

    condition(view, %{"operator" => "between", "value_a" => "10", "value_b" => "20.456"})
    assert render(view) =~ "LED turns ON when 10.0 &lt;= value &lt;= 20.46"
    refute has_element?(view, "button[phx-click='save'][disabled]")

    # Switching away from between drops the second value on save.
    condition(view, %{"operator" => "lt", "value_a" => "10"})
    refute has_element?(view, "input[name='value_b']")
    save_button(view) |> render_click()

    assert [%OutputBinding{operator: :lt, value_a: 10.0, value_b: nil}] =
             TrainContext.list_output_bindings(train.id)
  end

  test "boolean conditions hide the value inputs", %{conn: conn, train: train, brake: brake} do
    view = open_wizard(conn, train)
    choose_speed_endpoint(view)
    choose_output(view, brake)
    choose_led(view)

    condition(view, %{"name" => "Doors", "operator" => "eq_false"})
    refute has_element?(view, "input[name='value_a']")
    assert render(view) =~ "LED turns ON when value is false"

    save_button(view) |> render_click()
    assert [%OutputBinding{operator: :eq_false}] = TrainContext.list_output_bindings(train.id)
  end

  test "a value that is not a number keeps the last good one", %{
    conn: conn,
    train: train,
    brake: brake
  } do
    view = open_wizard(conn, train)
    choose_speed_endpoint(view)
    choose_output(view, brake)
    choose_led(view)

    condition(view, %{"name" => "Speed", "operator" => "gt", "value_a" => "12.5"})
    condition(view, %{"value_a" => "abc"})

    assert render(view) =~ "LED turns ON when value &gt; 12.5"
    assert has_element?(view, "input[name='value_a'][value='12.5']")
  end

  test "back steps through the wizard to the endpoint browser", %{
    conn: conn,
    train: train,
    brake: brake
  } do
    view = open_wizard(conn, train)
    choose_speed_endpoint(view)
    choose_output(view, brake)
    choose_led(view)

    back = fn -> view |> element("button[phx-click='back']") |> render_click() end

    back.()
    assert render(view) =~ "Select output type"
    back.()
    assert render(view) =~ "Select output"
    # The chosen output stays highlighted.
    assert has_element?(view, "button[phx-value-output-id='#{brake.id}'].border-primary")
    back.()

    assert has_element?(
             view,
             "button[phx-click='navigate'][phx-value-node='CurrentDrivableActor']"
           )
  end

  test "edits a saved binding from its condition step", %{
    conn: conn,
    train: train,
    brake: brake,
    unnamed: unnamed
  } do
    {:ok, binding} =
      TrainContext.create_output_binding(train.id, %{
        name: "Window",
        output_id: brake.id,
        endpoint: @speed,
        operator: :between,
        value_a: 10.0,
        value_b: 20.0
      })

    view = open_train(conn, train)
    view |> element("#edit-output-binding-#{binding.id}") |> render_click()

    assert render(view) =~ "Edit output binding"
    assert has_element?(view, "#output-binding-condition-form input[name='name'][value='Window']")
    assert has_element?(view, "option[value='between'][selected]")
    assert has_element?(view, "input[name='value_b'][value='20.0']")

    # Change the output too: back twice, pick another, return to the condition.
    view |> element("button[phx-click='back']") |> render_click()
    view |> element("button[phx-click='back']") |> render_click()
    choose_output(view, unnamed)
    choose_led(view)
    assert render(view) =~ "Output 9 (Desk panel)"

    condition(view, %{
      "name" => "Window 2",
      "operator" => "between",
      "value_a" => "5",
      "value_b" => "15"
    })

    save_button(view) |> render_click()

    assert [%OutputBinding{id: id, name: "Window 2", value_a: 5.0, value_b: 15.0, output_id: out}] =
             TrainContext.list_output_bindings(train.id)

    assert id == binding.id
    assert out == unnamed.id
  end

  test "a save the database refuses keeps the wizard open with the reason", %{
    conn: conn,
    train: train,
    brake: brake,
    unnamed: unnamed
  } do
    {:ok, _} =
      TrainContext.create_output_binding(train.id, %{
        name: "Existing",
        output_id: brake.id,
        endpoint: @speed,
        operator: :eq_true
      })

    view = open_wizard(conn, train)
    choose_speed_endpoint(view)
    choose_output(view, brake)
    choose_led(view)
    condition(view, %{"name" => "Duplicate", "operator" => "eq_true"})

    test_pid = self()
    stub(OutputController, :reload_bindings, fn -> send(test_pid, :reloaded) end)
    save_button(view) |> render_click()

    refute_received :reloaded
    assert has_element?(view, "#output-binding-condition-form")

    assert has_element?(
             view,
             "#output-binding-save-error",
             "output_id: already has a binding on this train; choose another output"
           )

    assert [%OutputBinding{name: "Existing"}] = TrainContext.list_output_bindings(train.id)

    # Editing the condition clears the stale reason.
    condition(view, %{"name" => "Duplicate 2"})
    refute has_element?(view, "#output-binding-save-error")

    # So does going back for another output, the fix the reason asks for.
    save_button(view) |> render_click()
    assert has_element?(view, "#output-binding-save-error")
    view |> element("button[phx-click='back']") |> render_click()
    view |> element("button[phx-click='back']") |> render_click()
    choose_output(view, unnamed)
    choose_led(view)
    refute has_element?(view, "#output-binding-save-error")

    refute_received :reloaded
    save_button(view) |> render_click()
    assert_received :reloaded
    assert length(TrainContext.list_output_bindings(train.id)) == 2
  end

  test "the close button and the explorer's close both cancel", %{conn: conn, train: train} do
    view = open_wizard(conn, train)
    view |> element("button.btn-circle[phx-click='cancel']") |> render_click()
    refute has_element?(view, "h2", "Add output binding")

    view |> element("#add-output-binding") |> render_click()
    assert has_element?(view, "h2", "Add output binding")
    send(view.pid, {:api_explorer_close})
    # The page hands the close to the wizard, which tells the page to cancel.
    _ = render(view)
    refute has_element?(view, "h2", "Add output binding")
    assert TrainContext.list_output_bindings(train.id) == []
  end

  test "cannot open without a simulator connection", %{conn: conn, train: train} do
    stub(Simulator, :get_status, fn -> %ConnectionState{status: :disconnected} end)
    view = open_train(conn, train)

    assert has_element?(view, "#add-output-binding[disabled]")
    assert has_element?(view, "#output-prerequisites", "Connect to the simulator")

    render_click(view, "open_add_output_binding", %{})
    assert render(view) =~ "Connect to the simulator to add output bindings"
    refute has_element?(view, "h2", "Add output binding")
  end

  test "cannot open without a hardware output", %{
    conn: conn,
    train: train,
    brake: brake,
    unnamed: unnamed
  } do
    {:ok, _} = Hardware.delete_output(brake)
    {:ok, _} = Hardware.delete_output(unnamed)
    view = open_train(conn, train)

    assert has_element?(
             view,
             "#output-prerequisites",
             "Add an output to a hardware configuration"
           )

    render_click(view, "open_add_output_binding", %{})
    assert render(view) =~ "No outputs configured"
    refute has_element?(view, "button[phx-click='select_output']")
  end
end
