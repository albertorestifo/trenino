defmodule TreninoWeb.ApiExplorerComponentTest do
  # The component calls Trenino.Simulator.Client (and Req, for SimRail) from the
  # host LiveView's process, so the Mimic stubs are global.
  use TreninoWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias Trenino.SimRailFixtures
  alias Trenino.Simulator.Backend.SimRail
  alias Trenino.Simulator.Client

  setup :set_mimic_global

  defmodule Host do
    @moduledoc false
    # Renders the explorer on its own and forwards every message it sends to
    # its parent on to the test process. The session cannot carry a client
    # (Req holds functions), so it names an Agent holding the assigns.
    use TreninoWeb, :live_view

    @impl true
    def mount(_params, %{"assigns" => agent}, socket) do
      {:ok, assign(socket, Agent.get(agent, & &1))}
    end

    @impl true
    def handle_info(msg, socket) do
      send(socket.assigns.test_pid, {:to_parent, msg})
      {:noreply, socket}
    end

    @impl true
    def render(assigns) do
      ~H"""
      <.live_component
        module={TreninoWeb.ApiExplorerComponent}
        id="explorer"
        client={@client}
        field={@field}
        mode={@mode}
        embedded={@embedded}
      />
      """
    end
  end

  @lever "CurrentDrivableActor/Throttle(Lever)"
  @horn "CurrentDrivableActor/Horn"

  # A small Train Sim World tree: a root node, a folder with a lever, a button,
  # a plain folder and an empty leaf, and two root-level endpoints.
  @tree %{
    nil => %{
      "Nodes" => [%{"NodeName" => "CurrentDrivableActor"}, %{"NodeName" => "WeatherManager"}],
      "Endpoints" => [%{"Name" => "VirtualRailDriver.Enabled", "Writable" => true}]
    },
    "CurrentDrivableActor" => %{
      "Nodes" => [
        %{"NodeName" => "Throttle(Lever)"},
        %{"NodeName" => "Horn"},
        %{"NodeName" => "Lights"},
        %{"NodeName" => "Empty"}
      ],
      "Endpoints" => [%{"Name" => "Function.HUD_GetSpeed", "Writable" => false}]
    },
    @lever => %{
      "Nodes" => [],
      "Endpoints" => [
        %{"Name" => "InputValue", "Writable" => true},
        %{"Name" => "Function.GetMinimumInputValue", "Writable" => false},
        %{"Name" => "Function.GetMaximumInputValue", "Writable" => false},
        %{"Name" => "Function.GetNotchCount", "Writable" => false},
        %{"Name" => "Function.GetCurrentNotchIndex", "Writable" => false}
      ]
    },
    @horn => %{
      "Nodes" => [],
      "Endpoints" => [
        %{"Name" => "InputValue", "Writable" => true},
        %{"Name" => "Function.GetMinimumInputValue", "Writable" => false},
        %{"Name" => "Function.GetMaximumInputValue", "Writable" => false}
      ]
    },
    "CurrentDrivableActor/Lights" => %{
      "Nodes" => [],
      "Endpoints" => [%{"Name" => "InputValue", "Writable" => true}]
    },
    "CurrentDrivableActor/Empty" => %{"Nodes" => [], "Endpoints" => []}
  }

  # Train Sim World answers /get with the value under "Values".
  @values %{
    "CurrentDrivableActor.Function.HUD_GetSpeed" => %{"Speed (ms)" => 12.5},
    "#{@lever}.InputValue" => %{"Value" => 0.25},
    "#{@horn}.Function.GetMinimumInputValue" => %{"ReturnValue" => -0.004},
    "#{@horn}.Function.GetMaximumInputValue" => %{"ReturnValue" => 1.006},
    "CurrentDrivableActor/Empty" => %{"Value" => 7}
  }

  defp stub_tsw(overrides \\ %{}) do
    tree = Map.merge(@tree, overrides)

    stub(Client, :list, fn %Client{}, path ->
      case Map.fetch(tree, path) do
        {:ok, {:error, _} = error} -> error
        {:ok, listing} -> {:ok, listing}
        :error -> {:error, :invalid_path}
      end
    end)

    stub(Client, :get, fn %Client{}, path ->
      case Map.fetch(@values, path) do
        {:ok, values} -> {:ok, %{"Result" => "Success", "Values" => values}}
        :error -> {:error, :invalid_path}
      end
    end)
  end

  defp open(conn, opts \\ []) do
    assigns = %{
      test_pid: self(),
      client: Keyword.get(opts, :client, Client.new("http://localhost:31270", "key")),
      field: Keyword.get(opts, :field, :min_endpoint),
      mode: Keyword.get(opts, :mode),
      embedded: Keyword.get(opts, :embedded, false)
    }

    agent = start_supervised!({Agent, fn -> assigns end}, id: make_ref())
    {:ok, view, _html} = live_isolated(conn, Host, session: %{"assigns" => agent})
    view
  end

  defp navigate(view, node, type \\ "node") do
    view
    |> element("button[phx-click='navigate'][phx-value-node='#{node}'][phx-value-type='#{type}']")
    |> render_click()
  end

  defp item_names(view) do
    view
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query("button[phx-click='navigate'] span.font-mono")
    |> Enum.map(&LazyHTML.text/1)
  end

  describe "Train Sim World" do
    setup do
      stub_tsw()
      :ok
    end

    test "lists the root nodes and endpoints, sorted, with the field being chosen", %{conn: conn} do
      view = open(conn)

      assert render(view) =~ "Browse Simulator API"
      assert render(view) =~ "Selecting: Minimum Value Endpoint"

      assert item_names(view) == [
               "CurrentDrivableActor",
               "VirtualRailDriver.Enabled",
               "WeatherManager"
             ]

      assert has_element?(
               view,
               "button[phx-value-node='VirtualRailDriver.Enabled'] span",
               "RW"
             )
    end

    test "names any other field by its words", %{conn: conn} do
      view = open(conn, field: :button_endpoint)
      assert render(view) =~ "Selecting: Button endpoint"
    end

    test "embedded, it drops its own modal frame and close button", %{conn: conn} do
      view = open(conn, embedded: true)

      refute render(view) =~ "Browse Simulator API"
      refute has_element?(view, "[phx-click='close']")
      assert item_names(view) != []
    end

    test "a failed root listing shows a sentence with a next step", %{conn: conn} do
      stub_tsw(%{nil => {:error, :econnrefused}})
      view = open(conn)

      assert render(view) =~ "The simulator API could not be loaded"
      assert render(view) =~ "No items found"
    end

    test "opens a folder, shows its breadcrumb, and goes back with the breadcrumb", %{conn: conn} do
      view = open(conn)
      navigate(view, "CurrentDrivableActor")

      assert item_names(view) == [
               "Empty",
               "Function.HUD_GetSpeed",
               "Horn",
               "Lights",
               "Throttle(Lever)"
             ]

      assert has_element?(
               view,
               "button[phx-click='go_back'][phx-value-index='1']",
               "CurrentDrivableActor"
             )

      navigate(view, "Lights")
      assert item_names(view) == ["InputValue"]

      view |> element("button[phx-click='go_back'][phx-value-index='1']") |> render_click()
      assert "Throttle(Lever)" in item_names(view)

      view |> element("button[phx-click='go_back'][phx-value-index='0']") |> render_click()

      assert item_names(view) == [
               "CurrentDrivableActor",
               "VirtualRailDriver.Enabled",
               "WeatherManager"
             ]

      refute has_element?(view, "button[phx-click='go_back'][phx-value-index='1']")
    end

    test "a folder that cannot be opened again keeps the user informed", %{conn: conn} do
      view = open(conn)
      navigate(view, "CurrentDrivableActor")

      stub(Client, :list, fn _client, _path -> {:error, :timeout} end)
      view |> element("button[phx-click='go_back'][phx-value-index='0']") |> render_click()

      assert render(view) =~ "This folder could not be opened"
    end

    test "searching filters the items without regard to case", %{conn: conn} do
      view = open(conn)
      navigate(view, "CurrentDrivableActor")

      view |> element("input[name='search']") |> render_keyup(%{"value" => "HORN"})
      assert item_names(view) == ["Horn"]

      view |> element("input[name='search']") |> render_keyup(%{"value" => "nothing like it"})
      assert item_names(view) == []
      assert render(view) =~ "No items found"

      view |> element("input[name='search']") |> render_keyup(%{"value" => ""})
      assert length(item_names(view)) == 5
    end

    test "clicking an endpoint previews it at its dot path and selects it from there", %{
      conn: conn
    } do
      view = open(conn, field: :value_endpoint)
      navigate(view, "CurrentDrivableActor")
      navigate(view, "Function.HUD_GetSpeed", "endpoint")

      html = render(view)
      assert html =~ "CurrentDrivableActor.Function.HUD_GetSpeed"
      assert html =~ "Speed (ms)"
      assert html =~ "12.5"

      view |> element("button", "Select This Path") |> render_click()

      assert_receive {:to_parent,
                      {:api_explorer_select, :value_endpoint,
                       "CurrentDrivableActor.Function.HUD_GetSpeed"}}
    end

    test "an endpoint that cannot be read shows a sentence with a next step", %{conn: conn} do
      view = open(conn)
      navigate(view, "CurrentDrivableActor")
      navigate(view, "Lights")
      navigate(view, "InputValue", "endpoint")

      assert render(view) =~ "This value could not be read from the simulator"
      refute render(view) =~ "Select This Path"
    end

    test "the row check selects nodes with slashes and endpoints with a dot", %{conn: conn} do
      view = open(conn, field: :endpoint)

      view
      |> element("button[phx-click='select'][phx-value-path='CurrentDrivableActor']")
      |> render_click()

      assert_receive {:to_parent, {:api_explorer_select, :endpoint, "CurrentDrivableActor"}}

      view
      |> element("button[phx-click='select'][phx-value-path='VirtualRailDriver.Enabled']")
      |> render_click()

      assert_receive {:to_parent, {:api_explorer_select, :endpoint, "VirtualRailDriver.Enabled"}}

      navigate(view, "CurrentDrivableActor")

      assert has_element?(
               view,
               "button[phx-click='select'][phx-value-path='CurrentDrivableActor/Horn']"
             )

      assert has_element?(
               view,
               "button[phx-click='select'][phx-value-path='CurrentDrivableActor.Function.HUD_GetSpeed']"
             )
    end

    test "the eye button previews a readable item and ignores an unreadable one", %{conn: conn} do
      view = open(conn)
      navigate(view, "CurrentDrivableActor")

      view
      |> element("button[phx-click='preview'][phx-value-node='Horn']")
      |> render_click()

      refute render(view) =~ "Select This Path"
      refute render(view) =~ "could not be read"

      view
      |> element("button[phx-click='preview'][phx-value-node='Empty']")
      |> render_click()

      assert render(view) =~ "Select This Path"

      assert has_element?(
               view,
               "button[phx-value-path='CurrentDrivableActor/Empty']",
               "Select This Path"
             )
    end

    test "an empty folder shows its own value as a preview", %{conn: conn} do
      view = open(conn)
      navigate(view, "CurrentDrivableActor")
      navigate(view, "Empty")

      assert has_element?(view, "button[phx-click='go_back'][phx-value-index='2']", "Empty")
      assert render(view) =~ "No items found"

      assert has_element?(
               view,
               "button[phx-value-path='CurrentDrivableActor/Empty']",
               "Select This Path"
             )
    end

    test "a node that cannot be listed but can be read is previewed", %{conn: conn} do
      stub_tsw(%{"CurrentDrivableActor/Empty" => {:error, :invalid_path}})
      view = open(conn)
      navigate(view, "CurrentDrivableActor")
      navigate(view, "Empty")

      refute render(view) =~ "could not be"

      assert has_element?(
               view,
               "button[phx-value-path='CurrentDrivableActor/Empty']",
               "Select This Path"
             )
    end

    test "a node that can be neither listed nor read shows an error", %{conn: conn} do
      view = open(conn)
      navigate(view, "WeatherManager")

      assert render(view) =~ "This value could not be read from the simulator"
    end

    test "the close button and the backdrop tell the parent", %{conn: conn} do
      view = open(conn)

      view |> element("button.btn-circle[phx-click='close']") |> render_click()
      assert_receive {:to_parent, {:api_explorer_close}}

      view |> element("div.bg-black\\/50[phx-click='close']") |> render_click()
      assert_receive {:to_parent, {:api_explorer_close}}
    end
  end

  describe "lever detection" do
    setup do
      stub_tsw()
      :ok
    end

    test "offers every lever endpoint at once, including the notches", %{conn: conn} do
      view = open(conn, mode: :lever)
      navigate(view, "CurrentDrivableActor")
      refute render(view) =~ "Lever Control Detected"

      navigate(view, "Throttle(Lever)")
      assert render(view) =~ "Lever Control Detected"
      assert render(view) =~ "(with notches)"

      view |> element("button", "Configure All Endpoints") |> render_click()

      assert_receive {:to_parent, {:api_explorer_auto_configure, endpoints}}

      assert endpoints == %{
               min_endpoint: "#{@lever}.Function.GetMinimumInputValue",
               max_endpoint: "#{@lever}.Function.GetMaximumInputValue",
               value_endpoint: "#{@lever}.InputValue",
               notch_count_endpoint: "#{@lever}.Function.GetNotchCount",
               notch_index_endpoint: "#{@lever}.Function.GetCurrentNotchIndex"
             }

      view |> element("button", "Choose Individual Endpoints") |> render_click()
      assert_receive {:to_parent, {:api_explorer_individual_selection}}
    end

    test "a lever without notch endpoints leaves them out", %{conn: conn} do
      stub_tsw(%{
        @lever => %{
          "Nodes" => [],
          "Endpoints" => [
            %{"Name" => "InputValue", "Writable" => true},
            %{"Name" => "Function.GetMinimumInputValue", "Writable" => false},
            %{"Name" => "Function.GetMaximumInputValue", "Writable" => false}
          ]
        }
      })

      view = open(conn, mode: :lever)
      navigate(view, "CurrentDrivableActor")
      navigate(view, "Throttle(Lever)")

      assert render(view) =~ "Lever Control Detected"
      refute render(view) =~ "(with notches)"

      view |> element("button", "Configure All Endpoints") |> render_click()
      assert_receive {:to_parent, {:api_explorer_auto_configure, endpoints}}
      assert %{notch_count_endpoint: nil, notch_index_endpoint: nil} = endpoints
    end

    test "a read-only InputValue is not a lever", %{conn: conn} do
      stub_tsw(%{
        @lever => %{
          "Nodes" => [],
          "Endpoints" => [
            %{"Name" => "InputValue", "Writable" => false},
            %{"Name" => "Function.GetMinimumInputValue", "Writable" => false},
            %{"Name" => "Function.GetMaximumInputValue", "Writable" => false}
          ]
        }
      })

      view = open(conn)
      navigate(view, "CurrentDrivableActor")
      navigate(view, "Throttle(Lever)")

      refute render(view) =~ "Lever Control Detected"
      refute render(view) =~ "Button Endpoint Found"
    end

    test "is detected again after going back to the lever", %{conn: conn} do
      view = open(conn, mode: :lever)
      navigate(view, "CurrentDrivableActor")
      navigate(view, "Throttle(Lever)")
      view |> element("button[phx-click='go_back'][phx-value-index='1']") |> render_click()
      refute render(view) =~ "Lever Control Detected"

      navigate(view, "Throttle(Lever)")
      view |> element("button[phx-click='go_back'][phx-value-index='2']") |> render_click()
      assert render(view) =~ "Lever Control Detected"
    end

    test "is off in button, sequence and none modes", %{conn: conn} do
      for mode <- [:button, :sequence, :none] do
        view = open(conn, mode: mode)
        navigate(view, "CurrentDrivableActor")
        navigate(view, "Throttle(Lever)")
        refute render(view) =~ "Lever Control Detected", "shown in #{mode} mode"
      end
    end
  end

  describe "button detection" do
    setup do
      stub_tsw()
      :ok
    end

    test "suggests on and off values from the control's range, rounded", %{conn: conn} do
      view = open(conn, mode: :button)
      navigate(view, "CurrentDrivableActor")
      navigate(view, "Horn")

      assert render(view) =~ "Button Endpoint Found"
      assert render(view) =~ "#{@horn}.InputValue"

      view |> element("button", "Use This Endpoint") |> render_click()
      assert_receive {:to_parent, {:api_explorer_button_detected, detection}}

      # -0.004 rounds to 0.0, never -0.0.
      assert %{
               node_path: @horn,
               endpoint: "#{@horn}.InputValue",
               suggested_off: +0.0,
               suggested_on: 1.01,
               has_min_max: true
             } = detection
    end

    test "falls back to 0 and 1 without a range", %{conn: conn} do
      view = open(conn, mode: :button)
      navigate(view, "CurrentDrivableActor")
      navigate(view, "Lights")

      view |> element("button", "Use This Endpoint") |> render_click()
      assert_receive {:to_parent, {:api_explorer_button_detected, detection}}
      assert %{suggested_off: +0.0, suggested_on: 1.0, has_min_max: false} = detection
    end

    test "auto-detect mode shows both banners on a lever", %{conn: conn} do
      view = open(conn)
      navigate(view, "CurrentDrivableActor")
      navigate(view, "Throttle(Lever)")

      assert render(view) =~ "Lever Control Detected"
      assert render(view) =~ "Button Endpoint Found"
    end

    test "is off in lever and none modes", %{conn: conn} do
      for mode <- [:lever, :none] do
        view = open(conn, mode: mode)
        navigate(view, "CurrentDrivableActor")
        navigate(view, "Lights")
        refute render(view) =~ "Button Endpoint Found", "shown in #{mode} mode"
      end
    end
  end

  describe "SimRail" do
    @profile "4e_eu07-193"

    setup do
      {:ok, handle} = SimRail.connect(%{url: "http://127.0.0.1:31275", api_key: nil})
      schema = SimRailFixtures.schema(@profile)
      values = SimRailFixtures.values(@profile)

      stub(Req, :get, fn
        _req, [url: "/api/v1/vehicle"] ->
          {:ok, Req.Response.new(status: 200, body: schema)}

        _req, [url: "/api/v1/values", params: [paths: pattern]] ->
          body =
            if String.ends_with?(pattern, "*") do
              prefix = String.trim_trailing(pattern, "*")
              Map.filter(values, fn {path, _} -> String.starts_with?(path, prefix) end)
            else
              Map.take(values, [pattern])
            end

          {:ok, Req.Response.new(status: 200, body: body)}
      end)

      %{handle: handle}
    end

    test "lists the train's IO groups at the root", %{conn: conn, handle: handle} do
      view = open(conn, client: handle, field: :endpoint, mode: :none)

      assert item_names(view) == [
               "Physics_Input_EU07",
               "Physics_Input_General",
               "Physics_Output_EU07",
               "Physics_Output_General"
             ]
    end

    test "a group's fields show their values; inputs are writable, outputs read-only", %{
      conn: conn,
      handle: handle
    } do
      view = open(conn, client: handle, field: :endpoint)

      navigate(view, "Physics_Output_EU07")
      assert has_element?(view, "button[phx-value-node='brakecyl1_pressure']", "4.14")
      assert has_element?(view, "button[phx-value-node='brakecyl1_pressure'] span", "RO")

      view |> element("button[phx-click='go_back'][phx-value-index='0']") |> render_click()
      navigate(view, "Physics_Input_General")
      assert has_element?(view, "button[phx-value-node='drive_handle'] span", "RW")
    end

    test "previews a field at its Group.field path and selects it", %{conn: conn, handle: handle} do
      view = open(conn, client: handle, field: :endpoint)
      navigate(view, "Physics_Output_EU07")
      navigate(view, "brakecyl1_pressure", "endpoint")

      assert render(view) =~ "Physics_Output_EU07.brakecyl1_pressure"
      assert render(view) =~ "4.14"

      view |> element("button", "Select This Path") |> render_click()

      assert_receive {:to_parent,
                      {:api_explorer_select, :endpoint, "Physics_Output_EU07.brakecyl1_pressure"}}
    end

    test "never offers Train Sim World control detection", %{conn: conn, handle: handle} do
      view = open(conn, client: handle, field: :endpoint)
      navigate(view, "Physics_Input_General")

      refute render(view) =~ "Button Endpoint Found"
      refute render(view) =~ "Lever Control Detected"
    end
  end
end
