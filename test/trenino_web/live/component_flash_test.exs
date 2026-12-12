defmodule TreninoWeb.ComponentFlashTest do
  # The train page's wizards report errors through the page's flash. The
  # wizards call the simulator from the LiveView process, so stubs are global.
  use TreninoWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias Phoenix.LiveView.Socket
  alias Trenino.Simulator
  alias Trenino.Simulator.{Client, ConnectionState}
  alias Trenino.Train, as: TrainContext
  alias TreninoWeb.ComponentFlash

  setup :set_mimic_global

  test "put/3 sends the message to the page process and returns the socket" do
    socket = %Socket{}
    assert ComponentFlash.put(socket, :error, "Nope") == socket
    assert_received {:component_flash, :error, "Nope"}
  end

  describe "on the train page" do
    setup do
      client = Client.new("http://localhost:31270", "key")
      stub(Simulator, :get_status, fn -> %ConnectionState{status: :connected, client: client} end)
      stub(Client, :list, fn _client, _path -> {:ok, %{"Nodes" => [], "Endpoints" => []}} end)

      {:ok, train} =
        TrainContext.create_train(%{
          name: "Class 66",
          identifiers: [%{identifier: "BR_Class_66"}]
        })

      %{train: train}
    end

    defp open_train(conn, train) do
      {:ok, view, _} = live(conn, ~p"/trains/#{train.id}")
      render(view)
      view
    end

    test "a button binding the database refuses shows why", %{conn: conn, train: train} do
      {:ok, element} = TrainContext.create_element(train.id, %{name: "Horn", type: :button})
      view = open_train(conn, train)

      view |> element("#configure-element-#{element.id}") |> render_click()
      view |> element("button[phx-click='choose_keystroke_binding']") |> render_click()

      # No input and no key chosen: Save stays disabled, so send its event directly.
      view
      |> with_target("[data-phx-component]:has(button[phx-click='save_button_config'])")
      |> render_click("save_button_config", %{})

      render(view)
      assert has_element?(view, "#flash-error", "can't be blank")
      assert TrainContext.get_button_binding(element.id) == {:error, :not_found}
    end

    test "testing a sequence says so", %{conn: conn, train: train} do
      test_pid = self()
      stub(Simulator, :set, fn endpoint, value -> send(test_pid, {:set, endpoint, value}) end)

      {:ok, sequence} = TrainContext.create_sequence(train.id, %{name: "Horn blast"})

      {:ok, _} =
        TrainContext.set_sequence_commands(sequence, [
          %{endpoint: "CurrentDrivableActor/Horn.InputValue", value: 1.0, delay_ms: 0}
        ])

      view = open_train(conn, train)

      view
      |> element("button[phx-click='test_sequence'][phx-value-id='#{sequence.id}']")
      |> render_click()

      render(view)
      assert has_element?(view, "#flash-info", "Testing sequence: Horn blast")
      assert_receive {:set, "CurrentDrivableActor/Horn.InputValue", 1.0}
    end

    test "testing a sequence without commands says it has none", %{conn: conn, train: train} do
      {:ok, sequence} = TrainContext.create_sequence(train.id, %{name: "Empty"})
      view = open_train(conn, train)

      # The button is disabled for an empty sequence, so send its event directly.
      view
      |> with_target("[data-phx-component]:has(button[phx-value-id='#{sequence.id}'])")
      |> render_click("test_sequence", %{"id" => "#{sequence.id}"})

      render(view)
      assert has_element?(view, "#flash-error", "Sequence has no commands to test")
    end
  end
end
