defmodule TreninoWeb.FirmwareLiveTest do
  use TreninoWeb.ConnCase, async: false

  import ExUnit.CaptureLog
  import Phoenix.LiveViewTest

  alias Trenino.Firmware
  alias Trenino.Firmware.FilePath
  alias Trenino.Firmware.UploadManager
  alias Trenino.Serial.Connection
  alias Trenino.Serial.Connection.DeviceConnection

  setup :set_mimic_global

  setup do
    stub(Circuits.UART, :enumerate, fn -> %{} end)
    start_supervised!(Connection)

    {:ok, release} =
      Firmware.create_release(%{
        version: "99.0.0",
        tag_name: "v99.0.0",
        published_at: DateTime.utc_now()
      })

    {:ok, _file} =
      Firmware.create_firmware_file(release.id, %{
        board_type: "uno",
        environment: "uno",
        download_url: "https://example.com/firmware.hex",
        file_size: 100
      })

    hex_path = FilePath.firmware_path("99.0.0", "uno")
    File.mkdir_p!(Path.dirname(hex_path))
    File.write!(hex_path, ":00000001FF\n")
    on_exit(fn -> File.rm(hex_path) end)

    :ok
  end

  test "an unresponsive serial port shows an upload error without logging an app error", %{
    conn: conn
  } do
    stub(Connection, :request_upload_access, fn "COM3" -> {:error, :port_timed_out} end)
    stub(Connection, :enumerate_ports, fn -> ["COM3"] end)

    {:ok, view, _html} = live(conn, ~p"/firmware?port=COM3")
    render_hook(view, "select_environment", %{"environment" => "uno"})

    log =
      capture_log([level: :error], fn ->
        render_hook(view, "start_upload", %{})
        assert render_async(view) =~ "The upload could not start"
      end)

    refute log =~ "could not start"
    assert Process.alive?(view.pid)
  end

  test "the page stays responsive while the upload starts, and a cancel then applies", %{
    conn: conn
  } do
    test_pid = self()
    stub(Connection, :enumerate_ports, fn -> ["COM3"] end)

    # Hold the port handoff until the test lets it go.
    stub(UploadManager, :start_upload, fn "COM3", "uno", _file_id ->
      send(test_pid, {:starting, self()})
      receive do: (:go -> {:ok, "upload-1"})
    end)

    stub(UploadManager, :cancel_upload, fn id -> send(test_pid, {:cancelled, id}) end)

    {:ok, view, _html} = live(conn, ~p"/firmware?port=COM3")
    render_hook(view, "select_environment", %{"environment" => "uno"})
    render_hook(view, "start_upload", %{})
    assert_receive {:starting, starter}

    # The LiveView answers while the start is in progress.
    assert render(view) =~ "Preparing update..."
    render_hook(view, "cancel_upload", %{})
    assert render(view) =~ "Cancelling..."
    refute_received {:cancelled, _}

    send(starter, :go)
    render_async(view)
    assert_received {:cancelled, "upload-1"}
  end

  describe "devices with a known board" do
    setup do
      Trenino.DataCase.load_test_devices()
      stub(Trenino.Firmware.Avrdude, :executable_path, fn -> {:ok, "/fake/avrdude"} end)
      stub(Trenino.Firmware.Avrdude, :conf_path, fn -> {:error, :not_found} end)

      test_pid = self()

      stub(Trenino.Firmware.AvrdudeRunner, :run, fn _path, args, _cb ->
        port = Enum.at(args, Enum.find_index(args, &(&1 == "-P")) + 1)
        send(test_pid, {:avrdude_running, port, self()})

        receive do
          :finish -> {:ok, Trenino.AvrdudeFixtures.successful_upload()}
        end
      end)

      Firmware.subscribe_uploads()
      :ok
    end

    defp device(port, attrs) do
      struct!(
        %DeviceConnection{port: port, status: :connected, device_version: "3.5.0"},
        attrs
      )
    end

    defp show_devices(view, devices) do
      send(view.pid, {:devices_updated, devices})
      render(view)
    end

    test "lists outdated devices with their board and updates one without asking", %{
      conn: conn
    } do
      {:ok, view, _html} = live(conn, ~p"/firmware")

      html =
        show_devices(view, [
          device("COM3", board: "uno", board_source: :device),
          device("COM4", board: nil)
        ])

      assert html =~ "Your Devices"
      assert html =~ "Arduino Uno"
      assert html =~ "Update to v99.0.0"
      assert html =~ "Board not known yet"
      assert html =~ "Choose board and update"
      # Only one device can be updated without a question.
      refute has_element?(view, "#update-all-devices")

      view |> element(~s{button[phx-value-port="COM3"]}) |> render_click()

      assert_receive {:avrdude_running, "COM3", runner}, 2_000
      refute has_element?(view, "#environment-selection-form")
      send(runner, :finish)
      assert_receive {:upload_completed, _, _}, 2_000
    end

    test "shows a spinner with the status, and a bar only once a percentage is known", %{
      conn: conn
    } do
      {:ok, view, _html} = live(conn, ~p"/firmware")
      show_devices(view, [device("COM3", board: "uno", board_source: :device)])

      send(view.pid, {:upload_started, "up-1", "COM3", "uno"})

      send(
        view.pid,
        {:upload_progress, "up-1", 0, "Connecting to bootloader (115200 baud)..."}
      )

      html = render(view)
      assert html =~ "Connecting to bootloader (115200 baud)..."
      assert html =~ "animate-spin"
      refute html =~ "<progress"

      send(view.pid, {:upload_progress, "up-1", 35, "Writing firmware (50%)"})
      html = render(view)
      assert html =~ "Writing firmware (50%)"
      assert html =~ ~s(<progress)
      assert html =~ ~s(value="35")
    end

    test "a device with an unknown board opens the upload modal on its port", %{conn: conn} do
      stub(Connection, :enumerate_ports, fn -> ["COM4"] end)
      {:ok, view, _html} = live(conn, ~p"/firmware")
      show_devices(view, [device("COM4", board: nil)])

      view |> element(~s{button[phx-value-port="COM4"]}) |> render_click()

      assert has_element?(view, "#environment-selection-form")
      refute_receive {:avrdude_running, _, _}, 100
    end

    test "update all starts every outdated device whose board is known", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/firmware")

      show_devices(view, [
        device("COM3", board: "uno", board_source: :device),
        device("COM5", board: "uno", board_source: :usb),
        device("COM6", board: "uno", device_version: "99.0.0"),
        device("COM7", board: nil)
      ])

      assert view |> element("#update-all-devices") |> render() =~ "Update all (2)"
      assert render(view) =~ "One device needs its board chosen first"

      view |> element("#update-all-devices") |> render_click()

      assert_receive {:avrdude_running, "COM3", runner_a}, 2_000
      assert_receive {:avrdude_running, "COM5", runner_b}, 2_000
      refute_receive {:avrdude_running, _, _}, 100

      send(runner_a, :finish)
      send(runner_b, :finish)
      assert_receive {:upload_completed, _, _}, 2_000
      assert_receive {:upload_completed, _, _}, 2_000
    end

    test "the upload modal shows the detected board instead of asking", %{conn: conn} do
      stub(Connection, :enumerate_ports, fn -> ["COM3"] end)
      {:ok, view, _html} = live(conn, ~p"/firmware?port=COM3")
      show_devices(view, [device("COM3", board: "uno", board_source: :usb)])

      assert has_element?(view, "#detected-board", "Arduino Uno")
      assert has_element?(view, "#detected-board", "USB id")
      refute has_element?(view, "#environment-selection-form")

      view |> element("#detected-board button", "Change") |> render_click()
      assert has_element?(view, "#environment-selection-form")
    end

    test "a known board without firmware in the release offers no update", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/firmware")
      html = show_devices(view, [device("COM3", board: "leonardo", board_source: :device)])

      assert html =~ "No firmware for this board"
      assert html =~ "Arduino Leonardo"
      refute has_element?(view, ~s{button[phx-value-port="COM3"]})
    end

    test "the modal's board follows the device on the port", %{conn: conn} do
      stub(Connection, :enumerate_ports, fn -> ["COM3"] end)
      {:ok, view, _html} = live(conn, ~p"/firmware?port=COM3")
      show_devices(view, [device("COM3", board: "uno", board_source: :usb)])
      assert has_element?(view, "#detected-board", "Arduino Uno")

      # Another board shows up on the same port, one the app cannot tell.
      show_devices(view, [device("COM3", board: nil)])
      refute has_element?(view, "#detected-board")
      refute has_element?(view, ~s{#environment-selection-form option[selected][value="uno"]})
    end

    test "a board the user picked is not replaced", %{conn: conn} do
      stub(Connection, :enumerate_ports, fn -> ["COM3"] end)
      {:ok, view, _html} = live(conn, ~p"/firmware?port=COM3")
      show_devices(view, [device("COM3", board: nil)])
      render_hook(view, "select_environment", %{"environment" => "uno"})

      show_devices(view, [device("COM3", board: nil, device_version: "3.5.1")])
      assert has_element?(view, ~s{#environment-selection-form option[selected][value="uno"]})
    end

    test "a failed update's error stays while its port is away and goes with the device", %{
      conn: conn
    } do
      {:ok, view, _html} = live(conn, ~p"/firmware")
      show_devices(view, [device("COM3", board: "uno"), device("COM4", board: "uno")])
      send(view.pid, {:upload_started, "u1", "COM3", "uno"})
      send(view.pid, {:upload_started, "u2", "COM4", "uno"})
      send(view.pid, {:upload_failed, "u1", :wrong_board_type, "Wrong board"})
      assert render(view) =~ "Wrong board"

      # Update all: COM3 is off the list until every upload ends.
      show_devices(view, [device("COM4", board: "uno", status: :uploading)])
      send(view.pid, {:upload_completed, "u2", 10})
      show_devices(view, [])
      assert show_devices(view, [device("COM3", board: "uno")]) =~ "Wrong board"

      # A different device on the same port does not inherit the error.
      refute show_devices(view, [device("COM3", board: "leonardo")]) =~ "Wrong board"
    end

    test "an error recorded after the port dropped off still leaves with the device", %{
      conn: conn
    } do
      {:ok, view, _html} = live(conn, ~p"/firmware")
      show_devices(view, [device("COM3", board: "uno")])
      # Real order: the port is reserved before the start event, and
      # released before the failure arrives.
      show_devices(view, [device("COM3", board: "uno", status: :uploading)])
      send(view.pid, {:upload_started, "u1", "COM3", "uno"})
      show_devices(view, [])
      send(view.pid, {:upload_failed, "u1", :wrong_board_type, "Wrong board"})

      assert show_devices(view, [device("COM3", board: "uno")]) =~ "Wrong board"
      refute show_devices(view, [device("COM3", board: "leonardo")]) =~ "Wrong board"
    end

    test "an update of a device that had not identified yet keeps its error", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/firmware")
      show_devices(view, [device("COM3", status: :uploading, board: nil)])
      send(view.pid, {:upload_started, "u1", "COM3", "uno"})
      show_devices(view, [])
      send(view.pid, {:upload_failed, "u1", :wrong_board_type, "Wrong board"})

      assert show_devices(view, [device("COM3", board: nil, device_config_id: 7)]) =~
               "Wrong board"
    end

    test "a queued update keeps the device it was queued for", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/firmware")
      show_devices(view, [device("COM3", board: "uno")])
      send(view.pid, {:upload_queued, "u1", "COM3", "uno"})
      show_devices(view, [device("COM3", board: "uno", status: :uploading)])
      send(view.pid, {:upload_started, "u1", "COM3", "uno"})
      show_devices(view, [])
      send(view.pid, {:upload_failed, "u1", :wrong_board_type, "Wrong board"})

      refute show_devices(view, [device("COM3", board: "leonardo")]) =~ "Wrong board"
    end

    test "the modal does not offer another board's image for a known board", %{conn: conn} do
      stub(Connection, :enumerate_ports, fn -> ["COM3"] end)
      {:ok, view, _html} = live(conn, ~p"/firmware?port=COM3")
      show_devices(view, [device("COM3", board: "leonardo", board_source: :device)])

      assert has_element?(view, "#no-firmware-for-board", "Arduino Leonardo")
      assert has_element?(view, ~s{button[phx-click="start_upload"][disabled]})
      refute has_element?(view, "#environment-selection-form")
    end
  end
end
