defmodule TreninoWeb.FirmwareLiveMasterTest do
  @moduledoc """
  The dev-mode section of the Firmware page that flashes the master build.
  """

  use TreninoWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias Trenino.Firmware.{MasterBuild, UploadManager}
  alias Trenino.Serial.Connection
  alias Trenino.Serial.Connection.DeviceConnection

  setup :set_mimic_global

  @commit String.duplicate("ab12cd34", 5)

  setup do
    stub(Circuits.UART, :enumerate, fn -> %{} end)
    stub(Connection, :enumerate_ports, fn -> [] end)
    start_supervised!(Connection)
    :ok
  end

  defp enable_dev_mode do
    previous = Application.get_env(:trenino, :dev_mode)
    Application.put_env(:trenino, :dev_mode, true)
    on_exit(fn -> Application.put_env(:trenino, :dev_mode, previous) end)
  end

  defp build do
    image = fn env, name ->
      %MasterBuild.Image{
        environment: env,
        display_name: name,
        filename: "trenino-#{env}.firmware.hex",
        download_url: "https://example.com/#{env}.hex",
        sha256: String.duplicate("0", 64)
      }
    end

    %MasterBuild{
      version: "3.6.0",
      commit: @commit,
      commit_title: "Resend input state on connect",
      build_date: ~U[2026-12-12 10:05:00Z],
      images: %{
        "uno" => image.("uno", "Arduino Uno"),
        "leonardo" => image.("leonardo", "Leonardo")
      }
    }
  end

  defp device(port, attrs) do
    struct!(%DeviceConnection{port: port, status: :connected, device_version: "3.6.0"}, attrs)
  end

  defp show_devices(view, devices) do
    send(view.pid, {:devices_updated, devices})
    render(view)
  end

  describe "outside dev mode" do
    test "shows no master section, fetches nothing and ignores flash events", %{conn: conn} do
      reject(&MasterBuild.fetch/0)
      reject(&UploadManager.start_upload_from_path/3)

      {:ok, view, html} = live(conn, ~p"/firmware")
      refute html =~ "Master build"
      refute has_element?(view, "#master-firmware")

      show_devices(view, [device("COM3", board: "uno")])
      render_hook(view, "fetch_master", %{})
      render_hook(view, "flash_master", %{"port" => "COM3", "environment" => "uno"})
      refute render(view) =~ "Master build"
    end
  end

  describe "in dev mode" do
    setup do
      enable_dev_mode()
      :ok
    end

    test "shows the fetched build and flashes a device whose board is known", %{conn: conn} do
      test_pid = self()
      stub(MasterBuild, :fetch, fn -> {:ok, build()} end)

      stub(MasterBuild, :download, fn %MasterBuild{commit: @commit}, "uno" ->
        {:ok, "/cache/master-ab12cd3_uno.hex"}
      end)

      stub(UploadManager, :start_upload_from_path, fn port, env, path ->
        send(test_pid, {:flash, port, env, path})
        {:ok, "upload-1"}
      end)

      {:ok, view, _html} = live(conn, ~p"/firmware")
      html = render_async(view)
      assert html =~ "Master build"
      assert html =~ "ab12cd3"
      assert html =~ "Resend input state on connect"

      html = show_devices(view, [device("COM3", board: "uno")])
      assert html =~ "Flash master ab12cd3"

      view |> element("#master-device-COM3 button", "Flash master") |> render_click()
      render_async(view)
      assert_received {:flash, "COM3", "uno", "/cache/master-ab12cd3_uno.hex"}
    end

    test "asks for the board of a device whose board is not known", %{conn: conn} do
      test_pid = self()
      stub(MasterBuild, :fetch, fn -> {:ok, build()} end)
      stub(MasterBuild, :download, fn _build, env -> {:ok, "/cache/#{env}.hex"} end)

      stub(UploadManager, :start_upload_from_path, fn port, env, _path ->
        send(test_pid, {:flash, port, env})
        {:ok, "upload-1"}
      end)

      {:ok, view, _html} = live(conn, ~p"/firmware")
      render_async(view)
      show_devices(view, [device("COM4", board: nil)])

      assert has_element?(view, "#master-board-COM4 select[name=environment]")

      view
      |> form("#master-board-COM4", %{"environment" => "leonardo"})
      |> render_submit()

      render_async(view)
      assert_received {:flash, "COM4", "leonardo"}
    end

    test "says so when the build has no image for the device's board", %{conn: conn} do
      stub(MasterBuild, :fetch, fn -> {:ok, build()} end)
      reject(&UploadManager.start_upload_from_path/3)

      {:ok, view, _html} = live(conn, ~p"/firmware")
      render_async(view)
      html = show_devices(view, [device("COM5", board: "megaatmega2560")])
      assert html =~ "No master image for this board"

      render_hook(view, "flash_master", %{"port" => "COM5"})
      assert render(view) =~ "The master build has no image for this board."
    end

    test "shows a download that fails its checksum on the device's row", %{conn: conn} do
      stub(MasterBuild, :fetch, fn -> {:ok, build()} end)
      stub(MasterBuild, :download, fn _build, _env -> {:error, :checksum_mismatch} end)
      reject(&UploadManager.start_upload_from_path/3)

      {:ok, view, _html} = live(conn, ~p"/firmware")
      render_async(view)
      show_devices(view, [device("COM3", board: "uno")])

      view |> element("#master-device-COM3 button", "Flash master") |> render_click()
      assert render_async(view) =~ "being replaced by a newer one"
    end

    test "shows why the build could not be fetched and fetches again on request", %{conn: conn} do
      stub(MasterBuild, :fetch, fn -> {:error, :not_published} end)

      {:ok, view, _html} = live(conn, ~p"/firmware")
      assert render_async(view) =~ "No master build has been published yet"

      stub(MasterBuild, :fetch, fn -> {:ok, build()} end)
      view |> element("#fetch-master") |> render_click()
      html = render_async(view)
      assert html =~ "ab12cd3"
      refute html =~ "No master build has been published yet"
    end
  end
end
