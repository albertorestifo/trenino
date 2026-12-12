defmodule TreninoWeb.FirmwareLive do
  @moduledoc """
  LiveView for firmware management.

  Allows users to:
  - Check for firmware updates from GitHub
  - See connected devices and update them, one at a time or all at once,
    without choosing the board when the device's board is known
  - Upload a release to a port, choosing the board when it is not known
  - View upload history
  - In dev mode only, flash firmware built from the latest master
    (`Trenino.Firmware.MasterBuild`) to connected devices
  """

  use TreninoWeb, :live_view

  require Logger

  alias Trenino.DevMode
  alias Trenino.Firmware
  alias Trenino.Firmware.{Compatibility, DeviceRegistry, DeviceUpdate, FirmwareFile, MasterBuild}
  alias Trenino.Serial.Connection

  @impl true
  def mount(_params, _session, socket) do
    releases = Firmware.list_releases(preload: [:firmware_files])
    upload_history = Firmware.list_upload_history(limit: 10, preload: [:firmware_file])
    # Subscribe before reading the uploads, so none ends unseen in between.
    if connected?(socket), do: Firmware.subscribe_uploads()
    uploads = Map.new(Firmware.current_uploads(), &{&1.upload_id, upload_entry(&1)})

    {:ok,
     socket
     |> assign(:page_title, "Firmware")
     |> assign(:releases, releases)
     |> assign(:upload_history, upload_history)
     |> assign(:active_uploads, uploads)
     |> assign(:device_errors, %{})
     |> assign(:checking_updates, false)
     |> assign(:selected_release, nil)
     |> assign(:selected_port, nil)
     |> assign(:selected_environment, nil)
     |> assign(:changing_board, false)
     |> assign(:auto_environment, nil)
     |> assign(:show_upload_modal, false)
     |> assign(:upload_error, nil)
     |> assign(:show_older_releases, false)
     |> assign(:serial_ports, [])
     |> assign(:listing_ports, false)
     |> assign(:relist_ports, false)
     |> assign(:dev_mode, DevMode.enabled?())
     |> assign(:master_build, nil)
     |> assign(:master_error, nil)
     |> assign(:fetching_master, false)
     |> assign(:refetch_master, false)
     |> then(fn socket ->
       if connected?(socket) do
         socket |> refresh_serial_ports() |> fetch_master_build()
       else
         socket
       end
     end)}
  end

  # Dev mode only: the master build's manifest, fetched on mount and on demand.
  defp fetch_master_build(socket, opts \\ [])
  defp fetch_master_build(%{assigns: %{dev_mode: false}} = socket, _opts), do: socket
  # A forced fetch asked for while another runs follows it, so a refresh is
  # never lost behind a fetch that may return the cached build.
  defp fetch_master_build(%{assigns: %{fetching_master: true}} = socket, opts) do
    if Keyword.get(opts, :force, false), do: assign(socket, :refetch_master, true), else: socket
  end

  defp fetch_master_build(socket, opts) do
    socket
    |> assign(fetching_master: true, refetch_master: false, master_error: nil)
    |> start_async(:fetch_master, fn -> MasterBuild.fetch(opts) end)
  end

  # Listing ports runs the circuits_uart helper, which can block for up to 5s
  # when it fails, so it runs in a task and never in render/1. The nav hook
  # already subscribes this LiveView to device updates, which re-list ports.
  # Only one listing runs at a time; a refresh requested meanwhile re-lists
  # once when it finishes.
  defp refresh_serial_ports(%{assigns: %{listing_ports: true}} = socket) do
    assign(socket, :relist_ports, true)
  end

  defp refresh_serial_ports(socket) do
    socket
    |> assign(listing_ports: true, relist_ports: false)
    |> start_async(:serial_ports, &Connection.enumerate_ports/0)
  end

  @impl true
  def handle_async(:serial_ports, {:ok, ports}, socket) do
    {:noreply, socket |> assign(:serial_ports, ports) |> serial_ports_listed()}
  end

  def handle_async(:serial_ports, {:exit, reason}, socket) do
    Logger.warning("Listing serial ports failed: #{inspect(reason)}")
    {:noreply, serial_ports_listed(socket)}
  end

  def handle_async(:fetch_master, result, socket) do
    socket = assign(socket, :fetching_master, false)

    socket =
      case result do
        {:ok, {:ok, %MasterBuild{} = build}} ->
          assign(socket, master_build: build, master_error: nil)

        {:ok, {:error, reason}} ->
          master_fetch_failed(socket, reason)

        {:exit, reason} ->
          master_fetch_failed(socket, reason)
      end

    if socket.assigns.refetch_master,
      do: {:noreply, fetch_master_build(socket, force: true)},
      else: {:noreply, socket}
  end

  def handle_async({:start_upload, port, origin}, result, socket) do
    {placeholder, uploads} = Map.pop(socket.assigns.active_uploads, starting_id(port))
    socket = assign(socket, :active_uploads, uploads)

    case result do
      {:ok, {:ok, upload_id}} ->
        if placeholder && placeholder.cancel?, do: Firmware.cancel_upload(upload_id)
        {:noreply, socket}

      {:ok, {:error, {:master_download, :checksum_mismatch} = reason}} ->
        {:noreply,
         socket
         |> upload_start_failed(port, origin, reason)
         |> fetch_master_build(force: true)}

      {:ok, {:error, reason}} ->
        {:noreply, upload_start_failed(socket, port, origin, reason)}

      {:exit, reason} ->
        {:noreply, upload_start_failed(socket, port, origin, {:exit, reason})}
    end
  end

  defp master_fetch_failed(socket, reason) do
    Logger.warning("Fetching the master firmware build failed: #{inspect(reason)}")
    assign(socket, :master_error, MasterBuild.error_message(reason))
  end

  defp serial_ports_listed(socket) do
    socket = assign(socket, :listing_ports, false)
    if socket.assigns.relist_ports, do: refresh_serial_ports(socket), else: socket
  end

  @impl true
  def handle_params(params, _uri, socket) do
    port = params["port"]

    # Auto-open upload modal if a port is specified and we have releases
    if port && !socket.assigns.show_upload_modal && !Enum.empty?(socket.assigns.releases) do
      latest_release =
        latest_compatible_release(socket.assigns.releases) || hd(socket.assigns.releases)

      {:noreply,
       socket
       |> assign(:selected_release, latest_release)
       |> assign(:selected_port, port)
       |> assign(:selected_environment, nil)
       |> assign(:auto_environment, nil)
       |> assign(:changing_board, false)
       |> assign(:show_upload_modal, true)
       |> detect_environment()}
    else
      {:noreply, socket}
    end
  end

  @impl true
  def handle_info({:devices_updated, devices}, socket) do
    {:noreply,
     socket
     |> assign(:nav_devices, devices)
     |> update(:device_errors, &drop_errors_of_other_devices(&1, devices))
     |> detect_environment()
     |> refresh_serial_ports()}
  end

  @impl true
  def handle_info(:scan_complete, socket) do
    {:noreply, refresh_serial_ports(socket)}
  end

  @impl true
  def handle_info({:simulator_status_changed, status}, socket) do
    {:noreply, assign(socket, :nav_simulator_status, status)}
  end

  # Upload events
  @impl true
  def handle_info({event, upload_id, port, environment}, socket)
      when event in [:upload_queued, :upload_started] do
    status = if event == :upload_queued, do: :queued, else: :running
    {placeholder, uploads} = Map.pop(socket.assigns.active_uploads, starting_id(port))
    socket = assign(socket, :active_uploads, uploads)
    if placeholder && placeholder.cancel?, do: Firmware.cancel_upload(upload_id)

    entry = %{
      port: port,
      environment: environment,
      # Which device this is, taken while it is still connected: by the time
      # an upload fails its port has already dropped off the device list.
      # The port is already :uploading when the start event arrives.
      device:
        get_in(socket.assigns.active_uploads, [upload_id, :device]) ||
          (placeholder && placeholder.device) ||
          captured_device(socket.assigns.nav_devices, port),
      status: status,
      percent: 0,
      message:
        if(status == :queued, do: "Waiting for another update to finish", else: "Starting...")
    }

    {:noreply,
     socket
     |> update(:active_uploads, &Map.put(&1, upload_id, entry))
     |> update(:device_errors, &Map.delete(&1, port))}
  end

  @impl true
  def handle_info({:upload_progress, upload_id, percent, message}, socket) do
    {:noreply,
     update(socket, :active_uploads, fn uploads ->
       case uploads do
         %{^upload_id => entry} ->
           Map.put(uploads, upload_id, %{entry | percent: percent, message: message})

         _ ->
           uploads
       end
     end)}
  end

  @impl true
  def handle_info({:upload_completed, upload_id, _duration_ms}, socket) do
    {entry, uploads} = Map.pop(socket.assigns.active_uploads, upload_id)

    socket =
      socket
      |> assign(:active_uploads, uploads)
      |> refresh_history()
      |> put_flash(:info, completed_message(entry))

    {:noreply, maybe_close_modal_for(socket, entry)}
  end

  @impl true
  def handle_info({:upload_failed, upload_id, reason, message}, socket) do
    {entry, uploads} = Map.pop(socket.assigns.active_uploads, upload_id)
    socket = socket |> assign(:active_uploads, uploads) |> refresh_history()

    socket =
      cond do
        is_nil(entry) or reason == :cancelled ->
          socket

        socket.assigns.show_upload_modal and socket.assigns.selected_port == entry.port ->
          socket
          |> assign(:upload_error, message)
          |> put_device_error(entry.port, message, entry.device)

        true ->
          put_device_error(socket, entry.port, message, entry.device)
      end

    {:noreply, socket}
  end

  @impl true
  def handle_info(:firmware_update_dismissed, socket) do
    # Update notification was dismissed, no action needed
    {:noreply, socket}
  end

  @impl true
  def handle_info(_msg, socket), do: {:noreply, socket}

  # Nav events
  @impl true
  def handle_event("nav_toggle_dropdown", _, socket) do
    {:noreply, assign(socket, :nav_dropdown_open, !socket.assigns.nav_dropdown_open)}
  end

  @impl true
  def handle_event("nav_close_dropdown", _, socket) do
    {:noreply, assign(socket, :nav_dropdown_open, false)}
  end

  @impl true
  def handle_event("nav_scan_devices", _, socket) do
    Connection.scan()
    {:noreply, assign(socket, :nav_scanning, true)}
  end

  @impl true
  def handle_event("nav_disconnect_device", %{"port" => port}, socket) do
    Connection.disconnect(port)
    {:noreply, socket}
  end

  @impl true
  def handle_event("nav_retry_simulator", _, socket) do
    Trenino.Simulator.retry_connection()
    {:noreply, socket}
  end

  # Firmware events
  @impl true
  def handle_event("check_updates", _, socket) do
    socket = assign(socket, :checking_updates, true)

    case Firmware.check_for_updates() do
      {:ok, _new_releases} ->
        releases = Firmware.list_releases(preload: [:firmware_files])

        {:noreply,
         socket
         |> assign(:releases, releases)
         |> assign(:checking_updates, false)
         |> put_flash(:info, "Firmware releases updated")}

      {:error, reason} ->
        Logger.warning("Firmware update check failed: #{inspect(reason)}")

        {:noreply,
         socket
         |> assign(:checking_updates, false)
         |> put_flash(
           :error,
           "Could not check for firmware updates. Check your internet connection and try again."
         )}
    end
  end

  @impl true
  def handle_event("show_upload_modal", %{"release-id" => release_id_str}, socket) do
    release_id = String.to_integer(release_id_str)
    release = Enum.find(socket.assigns.releases, &(&1.id == release_id))

    {:noreply,
     socket
     |> assign(:selected_release, release)
     |> assign(:selected_port, nil)
     |> assign(:selected_environment, nil)
     |> assign(:auto_environment, nil)
     |> assign(:changing_board, false)
     |> assign(:show_upload_modal, true)
     |> assign(:upload_error, nil)
     |> refresh_serial_ports()}
  end

  @impl true
  def handle_event("close_upload_modal", _, socket) do
    {:noreply,
     socket
     |> assign(:show_upload_modal, false)
     |> assign(:upload_error, nil)}
  end

  @impl true
  def handle_event("select_port", %{"port" => port}, socket) do
    if port != "" do
      {:noreply,
       socket
       |> assign(:selected_port, port)
       |> assign(:selected_environment, nil)
       |> assign(:auto_environment, nil)
       |> assign(:changing_board, false)
       |> detect_environment()}
    else
      {:noreply, socket}
    end
  end

  @impl true
  def handle_event("select_environment", %{"environment" => environment}, socket) do
    if environment != "" do
      {:noreply, assign(socket, :selected_environment, environment)}
    else
      {:noreply, socket}
    end
  end

  @impl true
  def handle_event("change_board", _, socket) do
    {:noreply, assign(socket, :changing_board, true)}
  end

  @impl true
  def handle_event("start_upload", _, socket) do
    port = socket.assigns.selected_port
    environment = socket.assigns.selected_environment
    release = socket.assigns.selected_release

    {:noreply,
     socket
     |> assign(:upload_error, nil)
     |> start_device_upload(release, port, environment, :modal)}
  end

  # One device from the device list. A known board updates right away; an
  # unknown one opens the upload modal on that port to choose it.
  @impl true
  def handle_event("update_device", %{"port" => port}, socket) do
    release = latest_compatible_release(socket.assigns.releases)

    case Enum.find(device_updates(socket.assigns), &(&1.port == port)) do
      %DeviceUpdate{file: %FirmwareFile{}} = plan when release != nil ->
        {:noreply, start_device_update(socket, release, plan)}

      %DeviceUpdate{no_firmware?: false} when release != nil ->
        {:noreply,
         socket
         |> assign(:selected_release, release)
         |> assign(:selected_port, port)
         |> assign(:selected_environment, nil)
         |> assign(:auto_environment, nil)
         |> assign(:changing_board, false)
         |> assign(:show_upload_modal, true)
         |> assign(:upload_error, nil)
         |> refresh_serial_ports()}

      _ ->
        {:noreply, socket}
    end
  end

  # Every outdated device whose board is known. The upload manager runs them
  # in parallel where that is safe and queues the rest.
  @impl true
  def handle_event("update_all", _, socket) do
    case latest_compatible_release(socket.assigns.releases) do
      nil ->
        {:noreply, socket}

      release ->
        socket =
          socket.assigns
          |> device_updates()
          |> Enum.filter(&updatable?(&1, socket.assigns.active_uploads))
          |> Enum.reduce(socket, &start_device_update(&2, release, &1))

        {:noreply, socket}
    end
  end

  @impl true
  def handle_event("cancel_upload", %{"upload-id" => upload_id}, socket) do
    {:noreply, cancel_upload(socket, upload_id)}
  end

  @impl true
  def handle_event("cancel_upload", _, socket) do
    case upload_for_port(socket.assigns.active_uploads, socket.assigns.selected_port) do
      {upload_id, _entry} -> {:noreply, cancel_upload(socket, upload_id)}
      nil -> {:noreply, socket}
    end
  end

  @impl true
  def handle_event("fetch_master", _, socket) do
    {:noreply, fetch_master_build(socket, force: true)}
  end

  # The board comes from the device when it is known (whatever the event
  # says), or from the form when the user chose it.
  @impl true
  def handle_event("flash_master", %{"port" => port} = params, socket) do
    environment =
      case {master_board(socket.assigns.nav_devices, port), params} do
        {board, _} when is_binary(board) -> board
        {nil, %{"environment" => env}} when is_binary(env) and env != "" -> env
        _ -> nil
      end

    {:noreply, start_master_upload(socket, port, environment)}
  end

  @impl true
  def handle_event("toggle_older_releases", _, socket) do
    {:noreply, assign(socket, :show_older_releases, !socket.assigns.show_older_releases)}
  end

  # A serial port that stops answering is a device problem, not an app error,
  # and so is a master build that is missing, being replaced or unreachable.
  @device_unavailable_reasons [
    :port_timed_out,
    :timeout,
    :noproc,
    :not_published,
    :no_image_for_board,
    :no_board_config,
    :no_board
  ]

  # Failures of a master build download are GitHub's or the network's.
  defp log_upload_start_failure({:master_download, reason}) do
    Logger.warning("Master firmware download failed: #{inspect(reason)}")
  end

  defp log_upload_start_failure(reason) when reason in @device_unavailable_reasons do
    Logger.warning("Firmware upload could not start: #{inspect(reason)}")
  end

  defp log_upload_start_failure(reason) do
    Logger.error("Firmware upload could not start: #{inspect(reason)}")
  end

  defp start_device_update(socket, release, %DeviceUpdate{} = plan) do
    start_device_upload(socket, release, plan.port, plan.board, :device)
  end

  # Downloading the firmware and handing the port to the upload manager can
  # each take seconds, so they run in a task while the port shows a starting
  # placeholder. `origin` says where a failure to start is shown: in the
  # upload modal or on the device's row.
  defp start_device_upload(socket, release, port, environment, origin) do
    with :ok <- check_compatible(release),
         :ok <- check_not_uploading(socket.assigns.active_uploads, port),
         {:ok, file} <- find_firmware_file(release, environment) do
      placeholder = %{
        port: port,
        environment: environment,
        device: captured_device(socket.assigns.nav_devices, port),
        status: :running,
        percent: 0,
        message:
          if(FirmwareFile.downloaded?(file),
            do: "Preparing update...",
            else: "Downloading firmware..."
          ),
        starting: true,
        cancel?: false
      }

      socket
      |> update(:active_uploads, &Map.put(&1, starting_id(port), placeholder))
      |> start_async({:start_upload, port, origin}, fn ->
        download_and_start(file, port, environment)
      end)
    else
      {:error, reason} -> upload_start_failed(socket, port, origin, reason)
    end
  end

  # Dev mode only. Flashes the master build, downloaded on demand, through the
  # same placeholder, queue and progress reporting as a release update.
  defp start_master_upload(%{assigns: %{dev_mode: false}} = socket, _port, _environment),
    do: socket

  defp start_master_upload(socket, port, environment) do
    build = socket.assigns.master_build

    with :ok <- check_not_uploading(socket.assigns.active_uploads, port),
         :ok <- check_master_image(build, environment) do
      placeholder = %{
        port: port,
        environment: environment,
        device: captured_device(socket.assigns.nav_devices, port),
        status: :running,
        percent: 0,
        message: "Preparing master build #{MasterBuild.short_commit(build)}...",
        starting: true,
        cancel?: false
      }

      socket
      |> update(:active_uploads, &Map.put(&1, starting_id(port), placeholder))
      |> update(:device_errors, &Map.delete(&1, port))
      |> start_async({:start_upload, port, :device}, fn ->
        download_master_and_start(build, port, environment)
      end)
    else
      {:error, reason} -> upload_start_failed(socket, port, :device, reason)
    end
  end

  defp check_master_image(nil, _environment), do: {:error, :not_published}
  defp check_master_image(_build, nil), do: {:error, :no_board}

  defp check_master_image(%MasterBuild{} = build, environment) do
    cond do
      not Map.has_key?(build.images, environment) -> {:error, :no_image_for_board}
      not board_config_known?(environment) -> {:error, :no_board_config}
      true -> :ok
    end
  end

  # How to flash a board (protocol, speed, 1200bps touch) comes from the
  # release manifests the app has fetched, not from the master build.
  defp board_config_known?(environment),
    do: match?({:ok, _}, DeviceRegistry.get_device_config(environment))

  defp download_master_and_start(build, port, environment) do
    case MasterBuild.download(build, environment) do
      {:ok, path} -> Firmware.start_upload_from_path(port, environment, path)
      {:error, reason} -> {:error, {:master_download, reason}}
    end
  end

  defp download_and_start(file, port, environment) do
    with {:ok, file} <- ensure_file_downloaded(file) do
      Firmware.start_upload(port, environment, file.id)
    end
  end

  defp upload_start_failed(socket, port, origin, reason) do
    log_upload_start_failure(reason)
    message = start_error_message(reason)

    case origin do
      :modal -> assign(socket, :upload_error, message)
      :device -> put_device_error(socket, port, message)
    end
  end

  # A placeholder has no upload in the manager yet: remember the request and
  # cancel the upload as soon as it starts.
  defp cancel_upload(socket, upload_id) do
    case Map.get(socket.assigns.active_uploads, upload_id) do
      nil ->
        socket

      %{starting: true} = entry ->
        update(
          socket,
          :active_uploads,
          &Map.put(&1, upload_id, %{entry | cancel?: true, message: "Cancelling..."})
        )

      _entry ->
        Firmware.cancel_upload(upload_id)
        socket
    end
  end

  defp starting_id(port), do: "starting:" <> port

  defp check_not_uploading(uploads, port) do
    if upload_for_port(uploads, port), do: {:error, :upload_in_progress}, else: :ok
  end

  defp start_error_message(:incompatible),
    do: "This firmware is not compatible with this version of the app."

  defp start_error_message(:no_firmware_for_environment),
    do: "No firmware available for this device."

  defp start_error_message(:upload_in_progress),
    do: "This device is already being updated."

  defp start_error_message(:no_board), do: "Choose the board first."

  defp start_error_message(:no_board_config),
    do:
      "The app doesn't know how to flash this board yet. Click Check for Updates, then try again."

  defp start_error_message({:master_download, reason}), do: MasterBuild.error_message(reason)

  defp start_error_message(reason) when reason in [:not_published, :no_image_for_board],
    do: MasterBuild.error_message(reason)

  defp start_error_message(_reason),
    do: "The upload could not start. Check that the device is still connected, then try again."

  # An error is shown on its port until an update starts there or a different
  # device connects on it. A flashed port drops off the device list and only
  # comes back once every running upload has ended, so a port missing from
  # the list does not clear its error. An error recorded without knowing the
  # device belongs to the first device that connects on the port.
  defp put_device_error(socket, port, message, device \\ :current) do
    device = if device == :current, do: device_key(socket.assigns.nav_devices, port), else: device
    update(socket, :device_errors, &Map.put(&1, port, %{message: message, device: device}))
  end

  defp drop_errors_of_other_devices(errors, devices) do
    errors
    |> Enum.flat_map(fn {port, %{device: key} = error} ->
      case device_key(devices, port) do
        nil -> [{port, error}]
        current when key == nil -> [{port, %{error | device: current}}]
        ^key -> [{port, error}]
        _other_device -> []
      end
    end)
    |> Map.new()
  end

  # A port reserved before the device identified itself says nothing about
  # which device it is; the error then goes to the first device that connects.
  defp captured_device(devices, port) do
    case device_key(devices, port, [:connected, :uploading]) do
      {:port, _} -> nil
      key -> key
    end
  end

  # Identifies a device by its configuration; the board only when it has
  # none, since a board guessed from the USB id can change once the device
  # reports its own.
  defp device_key(devices, port, statuses \\ [:connected]) do
    case Enum.find(devices, &(&1.port == port and &1.status in statuses)) do
      %{device_config_id: config_id} when is_integer(config_id) and config_id != 0 ->
        {:config, config_id}

      %{board: board} when is_binary(board) ->
        {:board, board}

      %{} ->
        {:port, port}

      nil ->
        nil
    end
  end

  defp upload_entry(upload) do
    %{
      port: upload.port,
      environment: upload.environment,
      device: nil,
      status: upload.status,
      percent: 0,
      message:
        if(upload.status == :queued,
          do: "Waiting for another update to finish",
          else: "Uploading..."
        )
    }
  end

  defp upload_for_port(_uploads, nil), do: nil

  defp upload_for_port(uploads, port) do
    Enum.find(uploads, fn {_id, entry} -> entry.port == port end)
  end

  defp refresh_history(socket) do
    assign(
      socket,
      :upload_history,
      Firmware.list_upload_history(limit: 10, preload: [:firmware_file])
    )
  end

  defp completed_message(nil), do: "Firmware uploaded"
  defp completed_message(%{port: port}), do: "Firmware uploaded to #{port}"

  defp maybe_close_modal_for(socket, %{port: port}) do
    if socket.assigns.show_upload_modal and socket.assigns.selected_port == port do
      assign(socket, show_upload_modal: false, upload_error: nil)
    else
      socket
    end
  end

  defp maybe_close_modal_for(socket, nil), do: socket

  # Fills in the board of the port chosen in the upload modal when the device
  # is known, unless the user chose to pick it themselves. A board filled in
  # this way follows the device: when another board appears on the port, or
  # the device reports a board other than its USB id suggested, it changes
  # (or clears) with it. A board the user picked is never replaced.
  defp detect_environment(%{assigns: %{show_upload_modal: true, changing_board: false}} = socket) do
    %{selected_release: release, selected_port: port} = socket.assigns

    # While the port is being flashed it drops off the device list; keep the
    # board the upload uses.
    if upload_for_port(socket.assigns.active_uploads, port),
      do: socket,
      else: fill_detected_environment(socket, release, port)
  end

  defp detect_environment(socket), do: socket

  defp fill_detected_environment(socket, release, port) do
    %{selected_environment: selected, auto_environment: auto} = socket.assigns

    detected =
      case modal_plan(socket.assigns, release, port) do
        %DeviceUpdate{board: board} -> board
        nil -> nil
      end

    if selected == nil or selected == auto do
      assign(socket, selected_environment: detected, auto_environment: detected)
    else
      socket
    end
  end

  defp modal_plan(_assigns, nil, _port), do: nil
  defp modal_plan(_assigns, _release, nil), do: nil

  defp modal_plan(assigns, release, port) do
    case Enum.find(assigns.nav_devices, &(&1.port == port)) do
      nil -> nil
      device -> DeviceUpdate.plan(device, release)
    end
  end

  defp latest_compatible_release(releases), do: Enum.find(releases, &Compatibility.compatible?/1)

  # Devices that run Trenino firmware (or are being flashed), with their plan
  # against the newest release this app supports.
  defp device_updates(assigns) do
    release = latest_compatible_release(assigns.releases)

    assigns.nav_devices
    |> Enum.filter(&(&1.status in [:connected, :uploading]))
    |> Enum.sort_by(& &1.port)
    |> Enum.map(&DeviceUpdate.plan(&1, release))
  end

  # The board a master build is flashed for without asking: the device's own
  # (reported, or recognized from its USB id).
  defp master_board(devices, port) do
    case Enum.find(devices, &(&1.port == port and &1.status in [:connected, :uploading])) do
      %{board: board} when is_binary(board) -> board
      _ -> nil
    end
  end

  defp updatable?(%DeviceUpdate{} = plan, uploads) do
    plan.outdated? and DeviceUpdate.board_known?(plan) and
      upload_for_port(uploads, plan.port) == nil
  end

  defp check_compatible(release) do
    if Compatibility.compatible?(release), do: :ok, else: {:error, :incompatible}
  end

  defp find_firmware_file(release, environment) do
    case Enum.find(release.firmware_files, &(&1.environment == environment)) do
      nil -> {:error, :no_firmware_for_environment}
      file -> {:ok, %{file | firmware_release: release}}
    end
  end

  defp ensure_file_downloaded(file) do
    if FirmwareFile.downloaded?(file) do
      Logger.debug("Firmware already downloaded")
      {:ok, file}
    else
      download_firmware_file(file)
    end
  end

  defp download_firmware_file(file) do
    Logger.info("Downloading firmware file #{file.id}...")

    case Firmware.download_firmware(file.id) do
      {:ok, downloaded_file} ->
        Logger.info("Firmware downloaded successfully")
        {:ok, downloaded_file}

      {:error, reason} = error ->
        Logger.error("Failed to download firmware: #{inspect(reason)}")
        error
    end
  end

  @impl true
  def render(assigns) do
    # Merge the listed serial ports with tracked device info
    available_ports =
      Enum.map(assigns.serial_ports, fn port ->
        device = Enum.find(assigns.nav_devices, &(&1.port == port))
        {port, device}
      end)

    # Split releases into latest and older
    {latest_release, older_releases} =
      case assigns.releases do
        [latest | older] -> {latest, older}
        [] -> {nil, []}
      end

    device_updates = device_updates(assigns)

    assigns =
      assigns
      |> assign(:available_ports, available_ports)
      |> assign(:latest_release, latest_release)
      |> assign(:older_releases, older_releases)
      |> assign(:device_updates, device_updates)
      |> assign(:target_release, latest_compatible_release(assigns.releases))
      |> assign(
        :updatable_count,
        Enum.count(device_updates, &updatable?(&1, assigns.active_uploads))
      )

    ~H"""
    <main class="flex-1 p-4 sm:p-8">
      <div class="max-w-4xl mx-auto">
        <header class="mb-8 flex items-center justify-between">
          <div>
            <h1 class="text-2xl font-semibold">Firmware</h1>
            <p class="text-sm text-muted mt-1">
              Download and upload firmware to your devices
            </p>
          </div>
          <button
            phx-click="check_updates"
            disabled={@checking_updates}
            class="btn btn-primary"
          >
            <.icon
              name="hero-arrow-path"
              class={if @checking_updates, do: "w-4 h-4 motion-safe:animate-spin", else: "w-4 h-4"}
            />
            {if @checking_updates, do: "Checking...", else: "Check for Updates"}
          </button>
        </header>

        <.master_section
          :if={@dev_mode}
          build={@master_build}
          error={@master_error}
          fetching={@fetching_master}
          devices={master_devices(@nav_devices)}
          device_names={@nav_device_names}
          uploads={@active_uploads}
          device_errors={@device_errors}
        />

        <.empty_releases :if={Enum.empty?(@releases)} checking={@checking_updates} />

        <div :if={not Enum.empty?(@releases)} class="space-y-8">
          <.devices_section
            :if={@target_release && @device_updates != []}
            device_updates={@device_updates}
            device_names={@nav_device_names}
            nav_devices={@nav_devices}
            target_release={@target_release}
            uploads={@active_uploads}
            device_errors={@device_errors}
            updatable_count={@updatable_count}
          />

          <section>
            <h2 class="text-xl font-semibold mb-4">Available Releases</h2>
            <div class="space-y-4">
              <%!-- Latest release with emphasis --%>
              <.release_card :if={@latest_release} release={@latest_release} is_latest={true} />

              <%!-- Older releases in collapsible section --%>
              <div :if={not Enum.empty?(@older_releases)}>
                <button
                  phx-click="toggle_older_releases"
                  class="btn btn-ghost btn-sm w-full justify-start text-muted hover:text-base-content"
                >
                  <.icon
                    name="hero-chevron-down"
                    class={
                        "w-4 h-4 transition-transform duration-150 #{if @show_older_releases, do: "rotate-180", else: ""}"
                      }
                  />
                  {if @show_older_releases,
                    do: "Hide older releases",
                    else:
                      "Show #{length(@older_releases)} older release#{if length(@older_releases) > 1, do: "s", else: ""}"}
                </button>

                <div class={[
                  "overflow-hidden transition-all duration-150 ease-in-out",
                  if(@show_older_releases,
                    do: "max-h-[2000px] opacity-100 mt-4",
                    else: "max-h-0 opacity-0"
                  )
                ]}>
                  <div class="space-y-4">
                    <.release_card
                      :for={release <- @older_releases}
                      release={release}
                      is_latest={false}
                    />
                  </div>
                </div>
              </div>
            </div>
          </section>

          <section :if={not Enum.empty?(@upload_history)}>
            <h2 class="text-xl font-semibold mb-4">Upload History</h2>
            <.history_table history={@upload_history} />
          </section>
        </div>
      </div>
    </main>

    <.upload_modal
      :if={@show_upload_modal}
      release={@selected_release}
      available_ports={@available_ports}
      selected_port={@selected_port}
      environment={@selected_environment}
      changing_board={@changing_board}
      detected={modal_plan(assigns, @selected_release, @selected_port)}
      upload={upload_for_port(@active_uploads, @selected_port)}
      error={@upload_error}
    />
    """
  end

  attr :device_updates, :list, required: true
  attr :device_names, :map, required: true
  attr :nav_devices, :list, required: true
  attr :target_release, :map, required: true
  attr :uploads, :map, required: true
  attr :device_errors, :map, required: true
  attr :updatable_count, :integer, required: true

  # Connected devices against the newest release this app supports. A device
  # whose board is known updates with one click; "Update all" updates every
  # outdated device whose board is known.
  defp devices_section(assigns) do
    unknown_count =
      Enum.count(assigns.device_updates, fn plan ->
        plan.outdated? and not DeviceUpdate.board_known?(plan) and
          upload_for_port(assigns.uploads, plan.port) == nil
      end)

    assigns = assign(assigns, :unknown_count, unknown_count)

    ~H"""
    <section id="device-updates">
      <div class="flex items-center justify-between gap-4 mb-4">
        <h2 class="text-xl font-semibold">Your Devices</h2>
        <button
          :if={@updatable_count >= 2}
          id="update-all-devices"
          phx-click="update_all"
          class="btn btn-primary btn-sm"
        >
          <.icon name="hero-arrow-up-tray" class="w-4 h-4" />
          Update all ({@updatable_count}) to v{@target_release.version}
        </button>
      </div>
      <p :if={@updatable_count >= 2 and @unknown_count > 0} class="text-xs text-muted mb-3">
        {if @unknown_count == 1,
          do: "One device needs its board chosen first, so Update all skips it.",
          else: "#{@unknown_count} devices need their board chosen first, so Update all skips them."}
      </p>
      <div class="border border-base-300 rounded-xl bg-base-200 divide-y divide-base-300">
        <.device_update_row
          :for={plan <- @device_updates}
          plan={plan}
          name={device_name(@nav_devices, @device_names, plan.port)}
          target_version={@target_release.version}
          upload={upload_for_port(@uploads, plan.port)}
          error={get_in(@device_errors, [plan.port, :message])}
        />
      </div>
    </section>
    """
  end

  attr :plan, DeviceUpdate, required: true
  attr :name, :string, default: nil
  attr :target_version, :string, required: true
  attr :upload, :any, required: true
  attr :error, :string, default: nil

  defp device_update_row(assigns) do
    ~H"""
    <div id={"device-update-#{@plan.port}"} class="p-4">
      <div class="flex items-start justify-between gap-4">
        <div class="min-w-0">
          <p class="font-medium truncate">{@name || @plan.port}</p>
          <p class="text-xs text-muted mt-1 flex flex-wrap gap-x-2">
            <span :if={@name} class="font-mono">{@plan.port}</span>
            <span :if={@plan.version} class="font-mono">v{@plan.version}</span>
            <span :if={@plan.board_name}>{@plan.board_name}</span>
            <span :if={!@plan.board_name}>Board not known yet</span>
          </p>
        </div>
        <div class="shrink-0 flex items-center gap-2">
          <%= cond do %>
            <% @upload -> %>
              <button
                phx-click="cancel_upload"
                phx-value-upload-id={elem(@upload, 0)}
                class="btn btn-ghost btn-xs"
                aria-label={"Cancel the update of #{@name || @plan.port}"}
              >
                Cancel
              </button>
            <% @plan.no_firmware? -> %>
              <.status_chip kind={:warn} label="No firmware for this board" />
            <% @plan.outdated? -> %>
              <button
                phx-click="update_device"
                phx-value-port={@plan.port}
                class="btn btn-outline btn-sm"
              >
                {if DeviceUpdate.board_known?(@plan),
                  do: "Update to v#{@target_version}",
                  else: "Choose board and update"}
              </button>
            <% @plan.version == nil -> %>
              <.status_chip kind={:muted} label="Version unknown" />
            <% true -> %>
              <.status_chip kind={:ok} label="Up to date" />
          <% end %>
        </div>
      </div>
      <div :if={@upload} class="mt-3">
        <p class="text-xs flex items-center gap-1.5" role="status" aria-live="polite">
          <.icon
            :if={elem(@upload, 1).status == :running}
            name="hero-arrow-path-mini"
            class="w-4 h-4 shrink-0 motion-safe:animate-spin"
          />
          {elem(@upload, 1).message}
        </p>
        <progress
          :if={elem(@upload, 1).status == :running and elem(@upload, 1).percent > 0}
          class="progress progress-primary w-full mt-1"
          value={elem(@upload, 1).percent}
          max="100"
        ></progress>
      </div>
      <p :if={@error && !@upload} class="text-xs text-error mt-2">{@error}</p>
    </div>
    """
  end

  defp master_devices(devices) do
    devices
    |> Enum.filter(&(&1.status in [:connected, :uploading]))
    |> Enum.sort_by(& &1.port)
  end

  attr :build, :any, required: true, doc: "MasterBuild, or nil before it is fetched"
  attr :error, :string, default: nil
  attr :fetching, :boolean, required: true
  attr :devices, :list, required: true
  attr :device_names, :map, required: true
  attr :uploads, :map, required: true
  attr :device_errors, :map, required: true

  # Dev mode only: flash firmware built from the latest master instead of a
  # release, to test upcoming firmware changes on hardware.
  defp master_section(assigns) do
    board_options =
      if assigns.build do
        assigns.build.images
        |> Map.values()
        |> Enum.filter(&board_config_known?(&1.environment))
        |> Enum.map(&{&1.display_name, &1.environment})
        |> Enum.sort()
      else
        []
      end

    assigns =
      assigns
      |> assign(:board_options, board_options)
      |> assign(
        :compatible,
        assigns.build == nil or Compatibility.compatible?(assigns.build.version)
      )

    ~H"""
    <section
      id="master-firmware"
      class="mb-8 border border-dashed border-warning/60 rounded-xl p-5 bg-base-200"
    >
      <div class="flex items-start justify-between gap-4">
        <div>
          <div class="flex items-center gap-2">
            <h2 class="text-xl font-semibold">Master build</h2>
            <span class="badge badge-warning badge-soft badge-sm">Dev mode</span>
          </div>
          <p class="text-sm text-muted mt-1">
            Firmware built from the latest trenino_firmware master, for testing upcoming changes.
          </p>
        </div>
        <button
          id="fetch-master"
          phx-click="fetch_master"
          disabled={@fetching}
          class="btn btn-outline btn-sm shrink-0"
        >
          <.icon
            name="hero-arrow-path"
            class={if @fetching, do: "w-4 h-4 motion-safe:animate-spin", else: "w-4 h-4"}
          />
          {if @fetching, do: "Fetching...", else: "Fetch latest"}
        </button>
      </div>

      <p :if={@error} id="master-error" class="text-sm text-error mt-3">{@error}</p>

      <div :if={@build} class="mt-3">
        <p id="master-build-info" class="text-xs text-muted flex flex-wrap gap-x-2">
          <span class="font-mono">v{@build.version}</span>
          <a
            href={MasterBuild.commit_url(@build)}
            target="_blank"
            rel="noopener noreferrer"
            class="link font-mono"
          >
            {MasterBuild.short_commit(@build)}
          </a>
          <span :if={@build.commit_title} class="truncate max-w-md">{@build.commit_title}</span>
          <span :if={@build.build_date}>
            built {Calendar.strftime(@build.build_date, "%B %d, %H:%M UTC")}
          </span>
        </p>
        <p :if={not @compatible} id="master-incompatible" class="text-xs text-warning mt-2">
          v{@build.version} is outside the firmware range this app supports, so the device
          may not work with it.
        </p>

        <p :if={@devices == []} class="text-sm text-muted mt-4">
          Connect a device to flash it.
        </p>

        <div
          :if={@devices != []}
          class="mt-4 border border-base-300 rounded-xl bg-base-100 divide-y divide-base-300"
        >
          <.master_device_row
            :for={device <- @devices}
            device={device}
            name={device_name(@devices, @device_names, device.port)}
            build={@build}
            board_options={@board_options}
            upload={upload_for_port(@uploads, device.port)}
            error={get_in(@device_errors, [device.port, :message])}
          />
        </div>
      </div>
    </section>
    """
  end

  attr :device, :map, required: true
  attr :name, :string, default: nil
  attr :build, MasterBuild, required: true
  attr :board_options, :list, required: true
  attr :upload, :any, required: true
  attr :error, :string, default: nil

  defp master_device_row(assigns) do
    board = assigns.device.board

    assigns =
      assigns
      |> assign(:board_name, board && DeviceUpdate.board_name(board))
      |> assign(:has_image, is_binary(board) and Map.has_key?(assigns.build.images, board))
      |> assign(:board_config, is_binary(board) and board_config_known?(board))

    ~H"""
    <div id={"master-device-#{@device.port}"} class="p-4">
      <div class="flex items-start justify-between gap-4">
        <div class="min-w-0">
          <p class="font-medium truncate">{@name || @device.port}</p>
          <p class="text-xs text-muted mt-1 flex flex-wrap gap-x-2">
            <span :if={@name} class="font-mono">{@device.port}</span>
            <span :if={@device.device_version} class="font-mono">v{@device.device_version}</span>
            <span :if={@board_name}>{@board_name}</span>
            <span :if={!@board_name}>Board not known</span>
          </p>
        </div>
        <div class="shrink-0 flex items-center gap-2">
          <%= cond do %>
            <% @upload -> %>
              <button
                phx-click="cancel_upload"
                phx-value-upload-id={elem(@upload, 0)}
                class="btn btn-ghost btn-xs"
                aria-label={"Cancel flashing #{@name || @device.port}"}
              >
                Cancel
              </button>
            <% @has_image and @board_config -> %>
              <button
                phx-click="flash_master"
                phx-value-port={@device.port}
                class="btn btn-warning btn-outline btn-sm"
              >
                Flash master {MasterBuild.short_commit(@build)}
              </button>
            <% @has_image -> %>
              <.status_chip kind={:warn} label="Check for Updates first" />
            <% @board_name -> %>
              <.status_chip kind={:warn} label="No master image for this board" />
            <% true -> %>
              <form
                id={"master-board-#{@device.port}"}
                phx-submit="flash_master"
                class="flex items-center gap-2"
              >
                <input type="hidden" name="port" value={@device.port} />
                <select
                  name="environment"
                  class="select select-bordered select-sm"
                  aria-label={"Board of #{@name || @device.port}"}
                  required
                >
                  <option value="" disabled selected>Choose board</option>
                  <option :for={{label, value} <- @board_options} value={value}>{label}</option>
                </select>
                <button type="submit" class="btn btn-warning btn-outline btn-sm">
                  Flash master
                </button>
              </form>
          <% end %>
        </div>
      </div>
      <div :if={@upload} class="mt-3">
        <p class="text-xs flex items-center gap-1.5" role="status" aria-live="polite">
          <.icon
            :if={elem(@upload, 1).status == :running}
            name="hero-arrow-path-mini"
            class="w-4 h-4 shrink-0 motion-safe:animate-spin"
          />
          {elem(@upload, 1).message}
        </p>
        <progress
          :if={elem(@upload, 1).status == :running and elem(@upload, 1).percent > 0}
          class="progress progress-primary w-full mt-1"
          value={elem(@upload, 1).percent}
          max="100"
        ></progress>
      </div>
      <p :if={@error && !@upload} class="text-xs text-error mt-2">{@error}</p>
    </div>
    """
  end

  defp device_name(devices, names, port) do
    case Enum.find(devices, &(&1.port == port)) do
      %{device_config_id: id} when not is_nil(id) -> Map.get(names, id)
      _ -> nil
    end
  end

  attr :checking, :boolean, required: true

  defp empty_releases(assigns) do
    ~H"""
    <div class="flex flex-col items-center justify-center py-20 text-center">
      <.icon name="hero-cpu-chip" class="w-16 h-16 text-base-content/20" />
      <h2 class="mt-6 text-xl font-semibold">No Firmware Releases</h2>
      <p class="mt-2 text-muted max-w-sm">
        {if @checking,
          do: "Checking for updates...",
          else: "Click 'Check for Updates' to fetch available firmware versions from GitHub."}
      </p>
    </div>
    """
  end

  attr :release, :map, required: true
  attr :is_latest, :boolean, default: false

  defp release_card(assigns) do
    # Get device names for display
    device_names =
      assigns.release.firmware_files
      |> Enum.map(fn file ->
        case DeviceRegistry.get_device_config(file.environment) do
          {:ok, config} -> config.display_name
          {:error, :unknown_device} -> file.environment
        end
      end)
      |> Enum.sort()

    compatible? = Compatibility.compatible?(assigns.release)

    requirement_string =
      Application.get_env(:trenino, :firmware_version_requirement) || ""

    assigns =
      assigns
      |> assign(:board_names, device_names)
      |> assign(:compatible, compatible?)
      |> assign(:requirement_string, requirement_string)

    ~H"""
    <div class={[
      "border border-base-300 rounded-xl overflow-hidden bg-base-200",
      if(@is_latest, do: "p-6", else: "p-5")
    ]}>
      <div class="flex items-start justify-between gap-4">
        <div>
          <div class="flex items-center gap-2 flex-wrap">
            <h3 class="font-semibold font-mono">v{@release.version}</h3>
            <span class="badge badge-ghost badge-sm font-mono">{@release.tag_name}</span>
            <span :if={@is_latest} class="badge badge-ghost badge-sm">Latest</span>
            <.status_chip :if={not @compatible} kind={:warn} label="Incompatible" />
          </div>
          <p :if={@release.published_at} class="text-xs text-muted mt-1">
            Released {Calendar.strftime(@release.published_at, "%B %d, %Y")}
          </p>
          <p class="text-xs text-muted mt-2">
            Supported boards: {Enum.join(@board_names, ", ")}
          </p>
          <p :if={not @compatible} class="text-xs text-warning mt-2">
            Requires app update — this firmware is outside the supported range <span :if={
              @requirement_string != ""
            }>({@requirement_string})</span>.
          </p>
        </div>
        <div class="flex gap-2 items-center shrink-0">
          <button
            phx-click="show_upload_modal"
            phx-value-release-id={@release.id}
            disabled={not @compatible}
            class={[
              "btn btn-sm",
              if(@is_latest, do: "btn-primary", else: "btn-outline"),
              if(not @compatible, do: "btn-disabled", else: "")
            ]}
          >
            <.icon name="hero-arrow-up-tray" class="w-4 h-4" /> Upload to Device
          </button>
          <a
            :if={@release.release_url}
            href={@release.release_url}
            target="_blank"
            rel="noopener noreferrer"
            class="btn btn-ghost btn-sm"
            aria-label={"View v#{@release.version} release notes"}
          >
            <.icon name="hero-arrow-top-right-on-square" class="w-3 h-3" />
          </a>
        </div>
      </div>
    </div>
    """
  end

  attr :history, :list, required: true

  defp history_table(assigns) do
    ~H"""
    <div class="overflow-x-auto">
      <table class="table table-sm">
        <thead>
          <tr>
            <th>Port</th>
            <th>Board</th>
            <th>Status</th>
            <th>Duration</th>
            <th>Time</th>
          </tr>
        </thead>
        <tbody>
          <tr :for={entry <- @history}>
            <td class="font-mono text-xs">{entry.port}</td>
            <td>{entry.board_type}</td>
            <td>
              <.status_badge status={entry.status} />
            </td>
            <td class="font-mono text-xs">
              {if entry.duration_ms, do: "#{entry.duration_ms}ms", else: "-"}
            </td>
            <td class="font-mono text-xs text-muted">
              {if entry.started_at, do: Calendar.strftime(entry.started_at, "%H:%M:%S"), else: "-"}
            </td>
          </tr>
        </tbody>
      </table>
    </div>
    """
  end

  attr :status, :atom, required: true

  defp status_badge(assigns) do
    {kind, label} =
      case assigns.status do
        :completed -> {:ok, "Completed"}
        :failed -> {:error, "Failed"}
        :cancelled -> {:muted, "Cancelled"}
        :started -> {:busy, "In progress"}
      end

    assigns = assign(assigns, kind: kind, label: label)

    ~H"""
    <.status_chip kind={@kind} label={@label} />
    """
  end

  attr :release, :map, required: true
  attr :available_ports, :list, required: true
  attr :selected_port, :string, required: true
  attr :environment, :string, required: true
  attr :changing_board, :boolean, required: true
  attr :detected, :any, required: true, doc: "DeviceUpdate of the selected port, or nil"
  attr :upload, :any, required: true, doc: "{upload_id, entry} of the selected port, or nil"
  attr :error, :string, required: true

  defp upload_modal(assigns) do
    device_options = DeviceRegistry.select_options()
    uploading = assigns.upload != nil
    progress = if assigns.upload, do: elem(assigns.upload, 1)

    # The board is shown instead of asked when the device's board is known and
    # it is still the one selected.
    board_shown? =
      not assigns.changing_board and
        match?(%DeviceUpdate{board: b} when is_binary(b), assigns.detected) and
        assigns.detected.board == assigns.environment

    no_ports = Enum.empty?(assigns.available_ports)
    compatible? = Compatibility.compatible?(assigns.release)

    assigns =
      assigns
      |> assign(:compatible, compatible?)
      |> assign(:device_options, device_options)
      |> assign(:uploading, uploading)
      |> assign(:progress, progress)
      |> assign(:board_shown, board_shown?)
      |> assign(:no_firmware, match?(%DeviceUpdate{no_firmware?: true}, assigns.detected))
      |> assign(:no_ports, no_ports)

    ~H"""
    <div class="modal modal-open">
      <div class="modal-box bg-base-200">
        <button
          :if={!@uploading}
          phx-click="close_upload_modal"
          class="btn btn-sm btn-circle btn-ghost absolute right-2 top-2"
          aria-label="Close"
        >
          <.icon name="hero-x-mark" class="w-4 h-4" />
        </button>

        <h3 class="font-semibold text-xl">Upload Firmware</h3>
        <p class="text-sm text-muted mt-1">
          Version: <span class="font-semibold font-mono">v{@release.version}</span>
        </p>

        <%!-- No devices available state --%>
        <div :if={@no_ports && !@uploading} class="mt-6 text-center py-8">
          <.icon name="hero-exclamation-circle" class="w-12 h-12 text-warning mx-auto" />
          <h4 class="font-medium mt-4">No Devices Available</h4>
          <p class="text-sm text-muted mt-2">
            Connect a device via USB and scan for ports.
          </p>
          <button phx-click="nav_scan_devices" class="btn btn-sm btn-primary mt-4">
            <.icon name="hero-arrow-path" class="w-4 h-4" /> Scan for Devices
          </button>
        </div>

        <div :if={!@no_ports && !@uploading} class="mt-4 space-y-4">
          <%!-- Port selection --%>
          <form id="port-selection-form" phx-change="select_port" class="form-control">
            <label class="label">
              <span class="label-text font-medium">Serial Port</span>
            </label>
            <select name="port" class="select select-bordered w-full">
              <option value="" disabled selected={@selected_port == nil}>
                Select your device
              </option>
              <option
                :for={{port, device} <- @available_ports}
                value={port}
                selected={@selected_port == port}
              >
                {port}
                {if device && device.device_version, do: " - v#{device.device_version}", else: ""}
              </option>
            </select>
            <label class="label">
              <span class="label-text-alt text-muted">
                Select the port your device is connected to
              </span>
            </label>
          </form>

          <div
            :if={@no_firmware && !@changing_board}
            id="no-firmware-for-board"
            class="alert alert-soft alert-warning"
          >
            <.icon name="hero-exclamation-triangle" class="w-5 h-5" />
            <div class="text-sm">
              <p class="font-medium">This device is an {@detected.board_name}</p>
              <p class="text-base-content">
                This release has no firmware for it. Choose another release, or
                <button type="button" phx-click="change_board" class="link">choose the board</button>
                if the device is something else.
              </p>
            </div>
          </div>

          <%!-- Board: shown when known, asked otherwise --%>
          <div :if={@board_shown} id="detected-board" class="form-control">
            <label class="label">
              <span class="label-text font-medium">Device Type</span>
            </label>
            <div class="flex items-center justify-between gap-2 px-1">
              <div>
                <p class="font-medium">{@detected.board_name}</p>
                <p class="text-xs text-muted">
                  {if @detected.board_source == :device,
                    do: "Reported by the device",
                    else: "Recognized from the device's USB id"}
                </p>
              </div>
              <button type="button" phx-click="change_board" class="btn btn-ghost btn-xs">
                Change
              </button>
            </div>
          </div>

          <form
            :if={!@board_shown and !(@no_firmware and !@changing_board)}
            id="environment-selection-form"
            phx-change="select_environment"
            class="form-control"
          >
            <label class="label">
              <span class="label-text font-medium">Device Type</span>
            </label>
            <select name="environment" class="select select-bordered w-full">
              <option value="" disabled selected={@environment == nil}>
                Select your device type
              </option>
              <option
                :for={{name, value} <- @device_options}
                value={value}
                selected={@environment == value}
              >
                {name}
              </option>
            </select>
            <label class="label">
              <span class="label-text-alt text-muted">
                Make sure this matches your physical board
              </span>
            </label>
          </form>

          <div :if={@error} class="alert alert-soft alert-error">
            <.icon name="hero-exclamation-triangle" class="w-5 h-5" />
            <span class="text-sm whitespace-pre-wrap">{@error}</span>
          </div>

          <div class="alert alert-soft alert-warning">
            <.icon name="hero-exclamation-triangle" class="w-5 h-5" />
            <div class="text-sm">
              <p class="font-medium">Do not disconnect the device during upload</p>
              <p class="text-base-content">
                Interrupting the upload may corrupt the firmware.
              </p>
            </div>
          </div>
        </div>

        <div :if={@uploading} class="mt-4 space-y-4">
          <div class="text-center py-4">
            <.icon name="hero-cpu-chip" class="w-12 h-12 mx-auto" />
            <p
              class="mt-2 text-sm flex items-center justify-center gap-2"
              role="status"
              aria-live="polite"
            >
              <.icon
                name="hero-arrow-path-mini"
                class="w-4 h-4 shrink-0 motion-safe:animate-spin"
              />
              {(@progress && @progress.message) || "Uploading..."}
            </p>
          </div>

          <progress
            :if={@progress && @progress.percent > 0}
            class="progress progress-primary w-full"
            value={@progress.percent}
            max="100"
          ></progress>

          <p class="text-center text-xs text-muted">
            Uploading to <span class="font-mono">{@selected_port}</span> - Do not disconnect
          </p>
        </div>

        <div class="modal-action">
          <button
            :if={!@uploading}
            phx-click="close_upload_modal"
            class="btn btn-ghost"
          >
            Cancel
          </button>
          <button
            :if={!@uploading && !@no_ports}
            phx-click="start_upload"
            disabled={
              @selected_port == nil or @environment == nil or not @compatible or
                (@no_firmware and not @changing_board)
            }
            class="btn btn-primary"
          >
            <.icon name="hero-arrow-up-tray" class="w-4 h-4" /> Start Upload
          </button>
          <button
            :if={@uploading}
            phx-click="cancel_upload"
            class="btn btn-outline"
          >
            Cancel Upload
          </button>
        </div>
      </div>
      <div class="modal-backdrop bg-black/50" phx-click="close_upload_modal"></div>
    </div>
    """
  end
end
