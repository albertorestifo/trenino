defmodule TreninoWeb.ScriptEditLiveTest do
  # ScriptRunner is not started in tests; its calls are stubbed globally because
  # the LiveView process makes them.
  use TreninoWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias Trenino.Hardware
  alias Trenino.Train, as: TrainContext
  alias Trenino.Train.{Script, ScriptRunner}

  setup :set_mimic_global

  setup do
    stub(ScriptRunner, :reload_scripts, fn -> :ok end)
    stub(ScriptRunner, :run_script, fn _id -> :ok end)
    stub(ScriptRunner, :get_script_log, fn _id -> [] end)

    {:ok, train} =
      TrainContext.create_train(%{name: "Class 66", identifiers: [%{identifier: "BR_Class_66"}]})

    %{train: train}
  end

  defp script_fixture(train, attrs \\ %{}) do
    {:ok, script} =
      TrainContext.create_script(
        train.id,
        Map.merge(
          %{
            name: "Doors",
            code: "function on_change(event) end",
            triggers: ["CurrentDrivableActor/Doors.InputValue"]
          },
          attrs
        )
      )

    script
  end

  defp add_trigger(view, value) do
    view |> element("#add-trigger-form input") |> render_change(%{"value" => value})
    view |> element("#add-trigger-form") |> render_submit()
  end

  defp trigger_chips(view) do
    view
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query("button[phx-click='remove_trigger']")
    |> Enum.map(fn chip -> chip |> LazyHTML.parent_node() |> LazyHTML.text() |> String.trim() end)
  end

  describe "new script" do
    test "starts from the on_change template, without the saved-script controls", %{
      conn: conn,
      train: train
    } do
      {:ok, view, _} = live(conn, ~p"/trains/#{train.id}/scripts/new")

      assert page_title(view) =~ "New script"
      assert has_element?(view, "textarea[name='script[code]']", "function on_change(event)")
      assert has_element?(view, "button[type='submit']", "Create")
      assert render(view) =~ "No triggers added"
      refute has_element?(view, "button[phx-click='run_now']")
      refute has_element?(view, "input[phx-click='toggle_enabled']")
      refute has_element?(view, "#script-console")
      assert has_element?(view, "nav a[href='/trains/#{train.id}']", "Class 66")
    end

    test "creates the script with its triggers and opens it", %{conn: conn, train: train} do
      {:ok, view, _} = live(conn, ~p"/trains/#{train.id}/scripts/new")
      add_trigger(view, "  CurrentDrivableActor/Throttle.InputValue  ")
      assert trigger_chips(view) == ["CurrentDrivableActor/Throttle.InputValue"]

      expect(ScriptRunner, :reload_scripts, fn -> :ok end)

      {:error, {:live_redirect, %{to: to}}} =
        view
        |> form("#script-form", script: %{name: "Throttle log", code: "print('hi')"})
        |> render_submit()

      assert [%Script{id: id, name: "Throttle log", code: "print('hi')", enabled: true} = script] =
               TrainContext.list_scripts(train.id)

      assert script.triggers == ["CurrentDrivableActor/Throttle.InputValue"]
      assert to == "/trains/#{train.id}/scripts/#{id}"

      {:ok, view, _} = live(conn, to)
      assert has_element?(view, "input[name='script[name]'][value='Throttle log']")
    end

    test "a name is required, and nothing is saved without one", %{conn: conn, train: train} do
      {:ok, view, _} = live(conn, ~p"/trains/#{train.id}/scripts/new")

      view |> form("#script-form", script: %{name: ""}) |> render_change()
      assert render(view) =~ "can&#39;t be blank"

      reject(ScriptRunner, :reload_scripts, 0)
      html = view |> form("#script-form", script: %{name: ""}) |> render_submit()

      assert html =~ "The script could not be created"
      assert TrainContext.list_scripts(train.id) == []
    end

    test "a name already used on this train is refused", %{conn: conn, train: train} do
      script_fixture(train)
      {:ok, view, _} = live(conn, ~p"/trains/#{train.id}/scripts/new")

      html = view |> form("#script-form", script: %{name: "Doors"}) |> render_submit()

      assert html =~ "The script could not be created"
      # Shown under the name field, which the message tells the user to fix.
      assert has_element?(
               view,
               ".fieldset:has(input[name='script[name]'])",
               "is already used by another script on this train"
             )

      assert length(TrainContext.list_scripts(train.id)) == 1
    end

    test "run and toggle do nothing before the first save", %{conn: conn, train: train} do
      {:ok, view, _} = live(conn, ~p"/trains/#{train.id}/scripts/new")
      reject(ScriptRunner, :run_script, 1)

      assert render_click(view, "run_now", %{}) =~ "Save the script first"
      render_click(view, "toggle_enabled", %{})
      assert TrainContext.list_scripts(train.id) == []
    end

    test "an unknown train sends the user back to the train list", %{conn: conn} do
      assert {:error, {:redirect, %{to: "/trains", flash: flash}}} =
               live(conn, ~p"/trains/999999/scripts/new")

      assert flash["error"] =~ "That train no longer exists"
    end
  end

  describe "saved script" do
    test "loads its name, code and triggers", %{conn: conn, train: train} do
      script = script_fixture(train)
      {:ok, view, _} = live(conn, ~p"/trains/#{train.id}/scripts/#{script.id}")

      assert page_title(view) =~ "Edit script - Doors"
      assert has_element?(view, "input[name='script[name]'][value='Doors']")
      assert has_element?(view, "textarea[name='script[code]']", "function on_change(event) end")
      assert trigger_chips(view) == ["CurrentDrivableActor/Doors.InputValue"]
      assert has_element?(view, "button[type='submit']", "Save")
      assert render(view) =~ "Enabled"
    end

    test "saves edits, keeping the trigger list as edited", %{conn: conn, train: train} do
      script = script_fixture(train)
      {:ok, view, _} = live(conn, ~p"/trains/#{train.id}/scripts/#{script.id}")

      add_trigger(view, "CurrentDrivableActor.Function.HUD_GetSpeed")
      view |> element("button[phx-click='remove_trigger'][phx-value-index='0']") |> render_click()
      # Validating the form must not drop the edited triggers.
      view |> form("#script-form", script: %{name: "Doors v2"}) |> render_change()

      expect(ScriptRunner, :reload_scripts, fn -> :ok end)

      html =
        view
        |> form("#script-form", script: %{name: "Doors v2", code: "print(1)"})
        |> render_submit()

      assert html =~ "Script saved"

      assert {:ok, %Script{name: "Doors v2", code: "print(1)", triggers: triggers}} =
               TrainContext.get_script(script.id)

      assert triggers == ["CurrentDrivableActor.Function.HUD_GetSpeed"]
    end

    test "an invalid save keeps the edits and says what to fix", %{conn: conn, train: train} do
      script = script_fixture(train)
      {:ok, view, _} = live(conn, ~p"/trains/#{train.id}/scripts/#{script.id}")

      html = view |> form("#script-form", script: %{name: ""}) |> render_submit()

      assert html =~ "The script could not be saved"
      assert html =~ "can&#39;t be blank"
      assert {:ok, %Script{name: "Doors"}} = TrainContext.get_script(script.id)
    end

    test "adding a blank or repeated trigger changes nothing", %{conn: conn, train: train} do
      script = script_fixture(train)
      {:ok, view, _} = live(conn, ~p"/trains/#{train.id}/scripts/#{script.id}")

      add_trigger(view, "   ")
      add_trigger(view, "CurrentDrivableActor/Doors.InputValue")

      assert trigger_chips(view) == ["CurrentDrivableActor/Doors.InputValue"]
      assert has_element?(view, "#add-trigger-form input[value='']")
    end

    test "removing the last trigger shows the manual-only hint", %{conn: conn, train: train} do
      script = script_fixture(train)
      {:ok, view, _} = live(conn, ~p"/trains/#{train.id}/scripts/#{script.id}")

      view |> element("button[phx-click='remove_trigger']") |> render_click()
      assert trigger_chips(view) == []
      assert render(view) =~ "Script will only run when triggered manually"
    end

    test "the toggle disables and re-enables the script", %{conn: conn, train: train} do
      script = script_fixture(train)
      {:ok, view, _} = live(conn, ~p"/trains/#{train.id}/scripts/#{script.id}")

      expect(ScriptRunner, :reload_scripts, 2, fn -> :ok end)

      html = view |> element("input[phx-click='toggle_enabled']") |> render_click()
      assert html =~ "Script disabled"
      assert {:ok, %Script{enabled: false}} = TrainContext.get_script(script.id)

      html = view |> element("input[phx-click='toggle_enabled']") |> render_click()
      assert html =~ "Script enabled"
      assert {:ok, %Script{enabled: true}} = TrainContext.get_script(script.id)
    end

    test "the toggle sits outside the script form, so it never sends the form's change event",
         %{conn: conn, train: train} do
      script = script_fixture(train)
      {:ok, view, _} = live(conn, ~p"/trains/#{train.id}/scripts/#{script.id}")

      # An unnamed checkbox inside a phx-change form makes the client push "validate"
      # on every toggle. Outside the form (and not tied to it by a form attribute), it
      # only sends its phx-click.
      assert has_element?(view, "input[phx-click='toggle_enabled']:not([form])")
      refute has_element?(view, "#script-form input[phx-click='toggle_enabled']")

      # The name field and Save button still belong to the script form.
      assert has_element?(view, "input[name='script[name]'][form='script-form']")
      assert has_element?(view, "button[type='submit'][form='script-form']", "Save")
    end

    test "a change event without script params keeps the view and its edits", %{
      conn: conn,
      train: train
    } do
      script = script_fixture(train)
      {:ok, view, _} = live(conn, ~p"/trains/#{train.id}/scripts/#{script.id}")

      view |> form("#script-form", script: %{name: "Doors edited"}) |> render_change()

      # What the client sends for a change from an unnamed input: no form fields.
      render_change(view, "validate", %{"_target" => ["undefined"]})
      render_change(view, "validate", %{})

      assert has_element?(view, "input[name='script[name]'][value='Doors edited']")
      assert has_element?(view, "textarea[name='script[code]']", "function on_change(event) end")
    end

    test "a submit without script params saves nothing and keeps the edits", %{
      conn: conn,
      train: train
    } do
      script = script_fixture(train)
      {:ok, view, _} = live(conn, ~p"/trains/#{train.id}/scripts/#{script.id}")

      view |> form("#script-form", script: %{name: "Doors edited"}) |> render_change()
      reject(ScriptRunner, :reload_scripts, 0)

      html = render_submit(view, "save", %{})

      assert html =~ "The script could not be saved"
      assert has_element?(view, "input[name='script[name]'][value='Doors edited']")
      assert {:ok, %Script{name: "Doors"}} = TrainContext.get_script(script.id)
    end

    test "Run triggers the script and refreshes the console", %{conn: conn, train: train} do
      script = script_fixture(train)
      script_id = script.id
      {:ok, view, _} = live(conn, ~p"/trains/#{train.id}/scripts/#{script.id}")
      assert render(view) =~ "No log output yet"

      expect(ScriptRunner, :run_script, fn ^script_id -> :ok end)
      test_pid = self()

      # The runner keeps the newest line first.
      stub(ScriptRunner, :get_script_log, fn ^script_id ->
        send(test_pid, :log_read)
        ["[error] boom", "hello"]
      end)

      assert view |> element("button[phx-click='run_now']") |> render_click() =~
               "Script triggered"

      # The console refreshes on its own a moment later: wait for that read,
      # then for the page to process it.
      assert_receive :log_read, 2000

      lines =
        view
        |> render()
        |> LazyHTML.from_fragment()
        |> LazyHTML.query("#script-console div")
        |> Enum.map(&(&1 |> LazyHTML.text() |> String.trim()))

      assert lines == ["hello", "[error] boom"]
      assert has_element?(view, "#script-console div.text-error", "[error] boom")
    end

    test "Refresh reloads the console", %{conn: conn, train: train} do
      script = script_fixture(train)
      {:ok, view, _} = live(conn, ~p"/trains/#{train.id}/scripts/#{script.id}")

      stub(ScriptRunner, :get_script_log, fn _ -> ["tick"] end)
      view |> element("button[phx-click='refresh_log']") |> render_click()

      assert has_element?(view, "#script-console div", "tick")
    end

    test "a stopped script runner leaves the console empty", %{conn: conn, train: train} do
      script = script_fixture(train)
      stub(ScriptRunner, :get_script_log, fn _ -> exit(:noproc) end)

      {:ok, view, _} = live(conn, ~p"/trains/#{train.id}/scripts/#{script.id}")
      assert render(view) =~ "No log output yet"
    end

    test "an unknown script sends the user back to the train list", %{conn: conn, train: train} do
      assert {:error, {:redirect, %{to: "/trains", flash: flash}}} =
               live(conn, ~p"/trains/#{train.id}/scripts/999999")

      assert flash["error"] =~ "That script no longer exists"
    end

    test "a script of another train is not opened under this one", %{conn: conn, train: train} do
      {:ok, other} =
        TrainContext.create_train(%{
          name: "Class 43",
          identifiers: [%{identifier: "BR_Class_43"}]
        })

      script = script_fixture(other)

      assert {:error, {:redirect, %{to: "/trains", flash: flash}}} =
               live(conn, ~p"/trains/#{train.id}/scripts/#{script.id}")

      assert flash["error"] =~ "That script no longer exists"
    end
  end

  describe "hardware outputs reference" do
    test "lists every output with its id, collapsed until opened", %{conn: conn, train: train} do
      {:ok, device} = Hardware.create_device(%{name: "Desk panel"})
      {:ok, lamp} = Hardware.create_output(device.id, %{pin: 7, name: "Brake lamp"})
      {:ok, _unnamed} = Hardware.create_output(device.id, %{pin: 9})

      {:ok, view, _} = live(conn, ~p"/trains/#{train.id}/scripts/new")
      refute has_element?(view, "table")

      view |> element("button[phx-click='toggle_outputs']") |> render_click()

      assert has_element?(view, "tr td.font-mono", "#{lamp.id}")
      assert has_element?(view, "tr td", "Brake lamp")
      assert has_element?(view, "tr td", "Desk panel")
      # An output without a name shows a dash.
      assert has_element?(view, "tr td", "-")

      view |> element("button[phx-click='toggle_outputs']") |> render_click()
      refute has_element?(view, "table")
    end

    test "says when there are no outputs", %{conn: conn, train: train} do
      {:ok, view, _} = live(conn, ~p"/trains/#{train.id}/scripts/new")
      view |> element("button[phx-click='toggle_outputs']") |> render_click()

      assert render(view) =~ "No hardware outputs configured."
    end
  end
end
