defmodule Trenino.Firmware.UploadManager do
  @moduledoc """
  Coordinates firmware upload operations.

  Tracks in-flight uploads, manages avrdude tasks,
  broadcasts progress events, and handles timeouts.

  Several devices can be flashed at once, one upload per port. Boards that
  enter their bootloader with a 1200bps touch (Leonardo, Micro, Pro Micro)
  are the exception: their bootloader comes up on a port the uploader has to
  find by watching which port appears, so two of them at once could be
  confused for each other. Those uploads run one at a time; a touch upload
  requested while another runs is queued and starts when it ends.
  """

  use GenServer

  require Logger

  alias Trenino.Firmware
  alias Trenino.Firmware.{DeviceRegistry, FilePath, FirmwareFile, Uploader}
  alias Trenino.Serial.Connection

  @pubsub_topic "firmware:uploads"
  # Covers the fast baud pass (a few seconds per rate), the full fallback
  # sequence of sync attempts at each rate, and the flash itself.
  @upload_timeout_ms 180_000
  # Pause between two touch uploads, so the board flashed first has dropped
  # its bootloader port and re-enumerated before the next touch.
  @touch_gap_ms 2_000
  # After a touch upload that did not finish cleanly (bootloader not found,
  # cancelled, timed out, failed), its board may still be in, or about to
  # show up in, its bootloader: the Caterina bootloader stays up to 8 seconds
  # after the touch, and Windows can list its port late. Its port appearing
  # while the next board waits for its own bootloader would get the next
  # board's image, so wait until it has surely gone.
  @touch_gap_after_failure_ms 10_000

  defmodule State do
    @moduledoc false

    @type upload_info :: %{
            upload_id: String.t(),
            port: String.t(),
            environment: String.t(),
            firmware_file_id: integer() | nil,
            firmware_path: String.t() | nil,
            touch?: boolean(),
            status: :queued | :running,
            task_ref: reference() | nil,
            task_pid: pid() | nil,
            release_token: String.t() | nil,
            started_at: integer() | nil
          }

    @typedoc """
    `uploads` holds running and queued uploads by id; `queue` lists queued
    upload ids in start order. `touch_gap?` is true during the pause after a
    touch upload ends, while the next one may not start yet.
    """
    @type t :: %__MODULE__{
            uploads: %{String.t() => upload_info()},
            queue: [String.t()],
            touch_gap?: boolean()
          }

    defstruct uploads: %{}, queue: [], touch_gap?: false
  end

  # Client API

  def start_link(_opts) do
    GenServer.start_link(__MODULE__, %State{}, name: __MODULE__)
  end

  @doc """
  Start a firmware upload.

  ## Parameters

    * `port` - Serial port (e.g., "/dev/cu.usbmodem14201")
    * `environment` - PlatformIO environment name (e.g., "leonardo", "sparkfun_promicro16")
    * `firmware_file_id` - Database ID of the firmware file to upload

  ## Returns

    * `{:ok, upload_id}` - Upload started, or queued behind another touch upload
      (an `:upload_queued` event is sent instead of `:upload_started`)
    * `{:error, :upload_in_progress}` - This port already has an upload
    * `{:error, :firmware_not_downloaded}` - Firmware file not cached locally
    * `{:error, reason}` - Other error
  """
  @spec start_upload(String.t(), String.t(), integer()) ::
          {:ok, String.t()} | {:error, term()}
  def start_upload(port, environment, firmware_file_id) do
    # No timeout: the manager's own call to the serial connection is bounded
    # by its timeout, and timing out here while the manager goes on to start
    # the upload would report a failed start for a running upload.
    GenServer.call(
      __MODULE__,
      {:start_upload, port, environment, firmware_file_id},
      :infinity
    )
  catch
    # The manager is not running or crashed. Report it as a failed start
    # instead of crashing the caller.
    :exit, {reason, {GenServer, :call, _args}} -> {:error, reason}
  end

  @doc """
  Start a firmware upload of an image file that is not a release's, such as
  a master build in dev mode (`Trenino.Firmware.MasterBuild`). Runs, queues
  and reports like `start_upload/3`; its history entry has no firmware file.
  """
  @spec start_upload_from_path(String.t(), String.t(), String.t()) ::
          {:ok, String.t()} | {:error, term()}
  def start_upload_from_path(port, environment, path) do
    GenServer.call(__MODULE__, {:start_upload_path, port, environment, path}, :infinity)
  catch
    :exit, {reason, {GenServer, :call, _args}} -> {:error, reason}
  end

  @doc """
  Cancel an upload, running or queued.
  """
  @spec cancel_upload(String.t()) :: :ok | {:error, :not_found}
  def cancel_upload(upload_id) do
    GenServer.call(__MODULE__, {:cancel_upload, upload_id})
  end

  @doc """
  Running and queued uploads, oldest first.
  """
  @spec current_uploads() :: [State.upload_info()]
  def current_uploads do
    GenServer.call(__MODULE__, :current_uploads)
  end

  @doc """
  Subscribe to upload events.

  Events:
    * `{:upload_queued, upload_id, port, environment}`
    * `{:upload_started, upload_id, port, environment}`
    * `{:upload_progress, upload_id, percent, message}`
    * `{:upload_completed, upload_id, duration_ms}`
    * `{:upload_failed, upload_id, reason, message}`
  """
  @spec subscribe_uploads() :: :ok | {:error, term()}
  def subscribe_uploads do
    Phoenix.PubSub.subscribe(Trenino.PubSub, @pubsub_topic)
  end

  # Server callbacks

  @impl true
  def init(%State{} = state) do
    {:ok, state}
  end

  @impl true
  def handle_call({:start_upload, port, environment, firmware_file_id}, _from, %State{} = state) do
    request_upload(state, port, new_upload(port, environment, {:file, firmware_file_id}))
  end

  def handle_call({:start_upload_path, port, environment, path}, _from, %State{} = state) do
    request_upload(state, port, new_upload(port, environment, {:path, path}))
  end

  @impl true
  def handle_call({:cancel_upload, upload_id}, _from, %State{} = state) do
    case Map.get(state.uploads, upload_id) do
      %{status: :running} = upload ->
        do_cancel_upload(upload)
        {:reply, :ok, finish(state, upload, false)}

      %{status: :queued} = upload ->
        broadcast({:upload_failed, upload_id, :cancelled, "Upload cancelled by user"})
        Logger.info("Cancelled queued firmware upload #{upload_id}")
        {:reply, :ok, drop_queued(state, upload)}

      nil ->
        {:reply, {:error, :not_found}, state}
    end
  end

  @impl true
  def handle_call(:current_uploads, _from, %State{} = state) do
    uploads =
      Enum.map(state.queue, &Map.fetch!(state.uploads, &1))
      |> then(&(running_uploads(state) ++ &1))

    {:reply, uploads, state}
  end

  @impl true
  def handle_info({ref, result}, %State{} = state) when is_reference(ref) do
    # Task completed
    case find_by_ref(state, ref) do
      %{} = upload ->
        Process.demonitor(ref, [:flush])
        handle_upload_result(upload, result)
        {:noreply, finish(state, upload, match?({:ok, _}, result))}

      nil ->
        {:noreply, state}
    end
  end

  @impl true
  def handle_info({:DOWN, ref, :process, _pid, reason}, %State{} = state) do
    # Task crashed
    case find_by_ref(state, ref) do
      %{} = upload ->
        handle_upload_crash(upload, reason)
        {:noreply, finish(state, upload, false)}

      nil ->
        {:noreply, state}
    end
  end

  @impl true
  def handle_info({:upload_timeout, upload_id}, %State{} = state) do
    case Map.get(state.uploads, upload_id) do
      %{status: :running} = upload ->
        Logger.warning("Upload timed out: #{upload_id}")
        report_upload_failure("firmware_upload_failed", upload, :timeout, %{})
        do_cancel_upload(upload, :timeout, Uploader.error_message(:timeout))
        {:noreply, finish(state, upload, false)}

      _ ->
        {:noreply, state}
    end
  end

  @impl true
  def handle_info(:touch_gap_over, %State{} = state) do
    {:noreply, start_next_queued(%State{state | touch_gap?: false})}
  end

  # Private functions

  defp request_upload(%State{} = state, port, upload) do
    with :ok <- check_port_free(state, port),
         {:ok, path} <- resolve_path(upload),
         {:ok, upload, state} <- queue_or_launch(state, upload, path) do
      {:reply, {:ok, upload.upload_id}, state}
    else
      {:error, reason} -> {:reply, {:error, reason}, state}
    end
  end

  # The image to flash: a release's downloaded file, or a file given by path.
  defp resolve_path(%{firmware_path: path}) when is_binary(path) do
    if File.regular?(path), do: {:ok, path}, else: {:error, :firmware_not_downloaded}
  end

  defp resolve_path(%{firmware_file_id: firmware_file_id}) do
    with {:ok, file} <- Firmware.get_firmware_file(firmware_file_id, preload: [:firmware_release]),
         :ok <- verify_firmware_downloaded(file) do
      {:ok, FilePath.firmware_path(file)}
    end
  end

  defp queue_or_launch(%State{} = state, upload, path) do
    if upload.touch? and touch_busy?(state) do
      broadcast({:upload_queued, upload.upload_id, upload.port, upload.environment})
      Logger.info("Queued firmware upload #{upload.upload_id} to #{upload.port} behind another")

      {:ok, upload,
       %State{
         state
         | uploads: Map.put(state.uploads, upload.upload_id, upload),
           queue: state.queue ++ [upload.upload_id]
       }}
    else
      with {:ok, running} <- launch(upload, path) do
        {:ok, running, put_upload(state, running)}
      end
    end
  end

  defp check_port_free(%State{uploads: uploads}, port) do
    if Enum.any?(Map.values(uploads), &(&1.port == port)),
      do: {:error, :upload_in_progress},
      else: :ok
  end

  defp new_upload(port, environment, source) do
    {firmware_file_id, firmware_path} =
      case source do
        {:file, id} -> {id, nil}
        {:path, path} -> {nil, path}
      end

    %{
      upload_id: generate_upload_id(),
      port: port,
      environment: environment,
      firmware_file_id: firmware_file_id,
      firmware_path: firmware_path,
      touch?: touch_board?(environment),
      status: :queued,
      task_ref: nil,
      task_pid: nil,
      release_token: nil,
      started_at: nil
    }
  end

  defp touch_board?(environment) do
    case DeviceRegistry.get_device_config(environment) do
      {:ok, config} -> config.use_1200bps_touch == true
      {:error, :unknown_device} -> false
    end
  end

  # A touch upload is running, waiting in the queue, or the pause after one
  # has not passed yet.
  defp touch_busy?(%State{} = state) do
    state.touch_gap? or state.queue != [] or
      Enum.any?(running_uploads(state), & &1.touch?)
  end

  defp running_uploads(%State{uploads: uploads}) do
    uploads
    |> Map.values()
    |> Enum.filter(&(&1.status == :running))
    |> Enum.sort_by(& &1.started_at)
  end

  defp find_by_ref(%State{uploads: uploads}, ref) do
    Enum.find_value(uploads, fn
      {_id, %{task_ref: ^ref} = upload} -> upload
      _ -> nil
    end)
  end

  defp put_upload(%State{} = state, upload) do
    %State{state | uploads: Map.put(state.uploads, upload.upload_id, upload)}
  end

  defp drop_queued(%State{} = state, upload) do
    %State{
      state
      | uploads: Map.delete(state.uploads, upload.upload_id),
        queue: List.delete(state.queue, upload.upload_id)
    }
  end

  # A running upload ended. After a touch upload no other touch upload starts
  # until the pause has passed (one requested meanwhile is queued); then the
  # next queued one starts.
  defp finish(%State{} = state, upload, clean?) do
    state = %State{state | uploads: Map.delete(state.uploads, upload.upload_id)}

    if upload.touch? do
      Process.send_after(self(), :touch_gap_over, touch_gap_ms(clean?))
      %State{state | touch_gap?: true}
    else
      state
    end
  end

  defp touch_gap_ms(true), do: Application.get_env(:trenino, :upload_touch_gap_ms, @touch_gap_ms)

  defp touch_gap_ms(false) do
    Application.get_env(:trenino, :upload_touch_gap_after_failure_ms, @touch_gap_after_failure_ms)
  end

  defp start_next_queued(%State{queue: []} = state), do: state

  defp start_next_queued(%State{queue: [upload_id | rest]} = state) do
    upload = Map.fetch!(state.uploads, upload_id)
    state = %State{state | queue: rest}

    with {:ok, path} <- resolve_path(upload),
         {:ok, running} <- launch(upload, path) do
      put_upload(state, running)
    else
      {:error, reason} ->
        Logger.warning("Queued firmware upload #{upload_id} could not start: #{inspect(reason)}")
        broadcast({:upload_failed, upload_id, reason, Uploader.error_message(reason)})
        start_next_queued(%State{state | uploads: Map.delete(state.uploads, upload_id)})
    end
  end

  defp launch(upload, path) when is_binary(path) do
    %{upload_id: upload_id, port: port, environment: environment} = upload

    with {:ok, release_token} <- Connection.request_upload_access(port) do
      # Create history entry
      {:ok, _history} =
        Firmware.create_upload_history(%{
          upload_id: upload_id,
          port: port,
          board_type: environment,
          firmware_file_id: upload.firmware_file_id
        })

      # Start the upload task without a link so killing it on cancel
      # doesn't propagate an exit signal to this GenServer.
      task =
        Task.Supervisor.async_nolink(Trenino.TaskSupervisor, fn ->
          run_upload(upload_id, port, environment, path)
        end)

      # Schedule timeout
      Process.send_after(self(), {:upload_timeout, upload_id}, @upload_timeout_ms)

      broadcast({:upload_started, upload_id, port, environment})
      Logger.info("Started firmware upload #{upload_id} to #{port} (environment: #{environment})")

      {:ok,
       %{
         upload
         | status: :running,
           task_ref: task.ref,
           task_pid: task.pid,
           release_token: release_token,
           started_at: System.monotonic_time(:millisecond)
       }}
    end
  end

  # The serial connection can be restarting; the manager must outlive that,
  # or every other running upload would lose its bookkeeping. A restarted
  # connection holds no reservation, so there is nothing left to release.
  defp release_port(upload) do
    Connection.release_upload_access(upload.port, upload.release_token)
  catch
    :exit, reason ->
      Logger.warning("Could not release #{upload.port} after its upload: #{inspect(reason)}")
      :ok
  end

  defp run_upload(upload_id, port, environment, path) do
    progress_callback = fn percent, message ->
      broadcast({:upload_progress, upload_id, percent, message})
    end

    Uploader.upload(port, environment, path, progress_callback)
  end

  defp verify_firmware_downloaded(%FirmwareFile{} = file) do
    if FilePath.downloaded?(file), do: :ok, else: {:error, :firmware_not_downloaded}
  end

  defp do_cancel_upload(upload, reason \\ :cancelled, message \\ "Upload cancelled by user") do
    # Kill the task process (and the avrdude Port linked to it) before
    # demonitoring so the :DOWN message is flushed cleanly from the mailbox.
    if upload.task_pid, do: Process.exit(upload.task_pid, :kill)
    if upload.task_ref, do: Process.demonitor(upload.task_ref, [:flush])

    # Release the port
    release_port(upload)

    # Update history
    case Firmware.get_upload_history(upload.upload_id) do
      {:ok, history} -> Firmware.cancel_upload_history(history)
      _ -> :ok
    end

    broadcast({:upload_failed, upload.upload_id, reason, message})
    Logger.info("Stopped firmware upload #{upload.upload_id} (#{reason})")
  end

  defp handle_upload_result(upload, {:ok, %{duration_ms: duration_ms, output: output}}) do
    # Release the port
    release_port(upload)

    # Update history
    case Firmware.get_upload_history(upload.upload_id) do
      {:ok, history} -> Firmware.complete_upload(history, %{avrdude_output: output})
      _ -> :ok
    end

    broadcast({:upload_completed, upload.upload_id, duration_ms})
    Logger.info("Completed firmware upload #{upload.upload_id} in #{duration_ms}ms")
  end

  defp handle_upload_result(upload, {:error, reason, output}) do
    release_port(upload)

    error_message = Uploader.error_message(reason)

    case Firmware.get_upload_history(upload.upload_id) do
      {:ok, history} -> Firmware.fail_upload(history, to_string(reason), output)
      _ -> :ok
    end

    report_upload_failure("firmware_upload_failed", upload, reason, %{
      avrdude_output_tail: Uploader.diagnostic_output(output)
    })

    broadcast({:upload_failed, upload.upload_id, reason, error_message})
    # Bugs are reported to Sentry above and environment failures are not
    # actionable; a Logger.error here would send an event for either.
    Logger.warning("Failed firmware upload #{upload.upload_id}: #{inspect(reason)}")
  end

  defp handle_upload_result(upload, {:error, reason}) do
    # Handle 2-element error tuples (e.g., from early with clause failures)
    handle_upload_result(upload, {:error, reason, nil})
  end

  defp handle_upload_crash(upload, reason) do
    release_port(upload)

    case Firmware.get_upload_history(upload.upload_id) do
      {:ok, history} -> Firmware.fail_upload(history, "Task crashed: #{inspect(reason)}", nil)
      _ -> :ok
    end

    report_upload_failure("firmware_upload_crashed", upload, :crash, %{
      crash_reason: inspect(reason)
    })

    broadcast({:upload_failed, upload.upload_id, :crash, "Upload task crashed unexpectedly"})
    Logger.warning("Upload task crashed: #{inspect(reason)}")
  end

  # Only failures that point at a bug in Trenino reach Sentry. Wrong board,
  # absent or silent device, timeouts and cancellations stay in the upload
  # history, the UI message and a warning log.
  defp report_upload_failure(message, upload, reason, extra) do
    if Uploader.environment_error?(reason) do
      :ok
    else
      capture_upload_failure(message, upload, reason, extra)
    end
  end

  # One Sentry issue per failure reason, so a new kind of failure is not hidden
  # inside an existing issue. avrdude_output_tail is pre-filtered by
  # Uploader.diagnostic_output/1 so Sentry's server-side scrubbing keeps it.
  defp capture_upload_failure(message, upload, reason, extra) do
    reason_tag = if is_atom(reason), do: Atom.to_string(reason), else: inspect(reason)

    Sentry.capture_message(message,
      level: :error,
      fingerprint: [message, reason_tag],
      tags: %{error_reason: reason_tag, board: upload.environment},
      extra:
        Map.merge(
          %{
            upload_id: upload.upload_id,
            port: upload.port,
            environment: upload.environment,
            error_reason: reason
          },
          extra
        )
    )
  end

  defp broadcast(event) do
    Phoenix.PubSub.broadcast(Trenino.PubSub, @pubsub_topic, event)
  end

  defp generate_upload_id do
    :crypto.strong_rand_bytes(8) |> Base.encode16(case: :lower)
  end
end
