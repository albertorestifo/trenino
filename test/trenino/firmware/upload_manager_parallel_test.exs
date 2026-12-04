defmodule Trenino.Firmware.UploadManagerParallelTest do
  @moduledoc """
  Several uploads at once: boards without a 1200bps touch run in parallel,
  touch boards (Leonardo, Micro, Pro Micro) run one at a time.
  """

  use Trenino.DataCase, async: false

  alias Trenino.AvrdudeFixtures
  alias Trenino.Firmware
  alias Trenino.Firmware.{AvrdudeRunner, FilePath, UploadManager}
  alias Trenino.Serial.Connection

  setup :set_mimic_global

  setup do
    stub(Circuits.UART, :enumerate, fn -> %{} end)
    # The 1200bps touch cannot open the fake port, so the uploader goes on
    # with the original port.
    stub(Circuits.UART, :start_link, fn -> {:error, :test} end)
    start_supervised!(Connection)
    # A fresh manager: a pause or queue left by another test would hold
    # touch uploads back.
    :ok = Supervisor.terminate_child(Trenino.Supervisor, UploadManager)
    {:ok, _} = Supervisor.restart_child(Trenino.Supervisor, UploadManager)
    stub(Trenino.Firmware.Avrdude, :executable_path, fn -> {:ok, "/fake/avrdude"} end)
    stub(Trenino.Firmware.Avrdude, :conf_path, fn -> {:error, :not_found} end)
    load_test_devices()

    for key <- [:upload_touch_gap_ms, :upload_touch_gap_after_failure_ms] do
      previous = Application.get_env(:trenino, key)
      Application.put_env(:trenino, key, 0)

      on_exit(fn ->
        if previous,
          do: Application.put_env(:trenino, key, previous),
          else: Application.delete_env(:trenino, key)
      end)
    end

    {:ok, release} =
      Firmware.create_release(%{
        version: "98.0.0",
        tag_name: "v98.0.0",
        published_at: DateTime.utc_now()
      })

    files =
      Map.new(["uno", "leonardo"], fn env ->
        {:ok, file} =
          Firmware.create_firmware_file(release.id, %{
            board_type: env,
            environment: env,
            download_url: "https://example.com/#{env}.hex",
            file_size: 100
          })

        hex_path = FilePath.firmware_path("98.0.0", env)
        File.mkdir_p!(Path.dirname(hex_path))
        File.write!(hex_path, ":00000001FF\n")
        on_exit(fn -> File.rm(hex_path) end)
        {env, file}
      end)

    on_exit(fn ->
      if pid = Process.whereis(UploadManager) do
        for %{upload_id: id} <- GenServer.call(pid, :current_uploads),
            do: GenServer.call(pid, {:cancel_upload, id})
      end
    end)

    UploadManager.subscribe_uploads()
    {:ok, files: files}
  end

  # avrdude reports its port and blocks until the test releases it.
  defp stub_blocking_avrdude do
    test_pid = self()

    stub(AvrdudeRunner, :run, fn _path, args, _cb ->
      port = Enum.at(args, Enum.find_index(args, &(&1 == "-P")) + 1)
      send(test_pid, {:avrdude_running, port, self()})

      receive do
        :finish -> {:ok, AvrdudeFixtures.successful_upload()}
      end
    end)
  end

  test "flashes boards without a 1200bps touch in parallel", %{files: files} do
    stub_blocking_avrdude()

    assert {:ok, id_a} = UploadManager.start_upload("/dev/tty.par-a", "uno", files["uno"].id)
    assert {:ok, id_b} = UploadManager.start_upload("/dev/tty.par-b", "uno", files["uno"].id)

    assert_receive {:upload_started, ^id_a, _, _}
    assert_receive {:upload_started, ^id_b, _, _}
    assert_receive {:avrdude_running, "/dev/tty.par-a", runner_a}, 2_000
    assert_receive {:avrdude_running, "/dev/tty.par-b", runner_b}, 2_000

    send(runner_a, :finish)
    send(runner_b, :finish)
    assert_receive {:upload_completed, ^id_a, _}, 2_000
    assert_receive {:upload_completed, ^id_b, _}, 2_000
    assert UploadManager.current_uploads() == []
  end

  test "refuses a second upload to the same port", %{files: files} do
    stub_blocking_avrdude()

    assert {:ok, id} = UploadManager.start_upload("/dev/tty.par-same", "uno", files["uno"].id)

    assert {:error, :upload_in_progress} =
             UploadManager.start_upload("/dev/tty.par-same", "uno", files["uno"].id)

    assert_receive {:avrdude_running, _, runner}, 2_000
    send(runner, :finish)
    assert_receive {:upload_completed, ^id, _}, 2_000
  end

  test "queues touch boards and starts the next when one ends", %{files: files} do
    stub_blocking_avrdude()
    leonardo = files["leonardo"].id

    assert {:ok, id_a} = UploadManager.start_upload("/dev/tty.touch-a", "leonardo", leonardo)
    assert {:ok, id_b} = UploadManager.start_upload("/dev/tty.touch-b", "leonardo", leonardo)
    # A board without the touch still runs right away.
    assert {:ok, id_c} = UploadManager.start_upload("/dev/tty.touch-c", "uno", files["uno"].id)

    assert_receive {:upload_started, ^id_a, "/dev/tty.touch-a", "leonardo"}
    assert_receive {:upload_queued, ^id_b, "/dev/tty.touch-b", "leonardo"}
    assert_receive {:upload_started, ^id_c, "/dev/tty.touch-c", "uno"}

    assert_receive {:avrdude_running, "/dev/tty.touch-a", runner_a}, 2_000
    assert_receive {:avrdude_running, "/dev/tty.touch-c", runner_c}, 2_000
    refute_receive {:avrdude_running, "/dev/tty.touch-b", _}, 200

    assert [%{status: :running}, %{status: :running}, %{upload_id: ^id_b, status: :queued}] =
             UploadManager.current_uploads()

    send(runner_a, :finish)
    assert_receive {:upload_completed, ^id_a, _}, 2_000
    assert_receive {:upload_started, ^id_b, "/dev/tty.touch-b", "leonardo"}, 2_000
    assert_receive {:avrdude_running, "/dev/tty.touch-b", runner_b}, 2_000

    send(runner_b, :finish)
    send(runner_c, :finish)
    assert_receive {:upload_completed, ^id_b, _}, 2_000
    assert_receive {:upload_completed, ^id_c, _}, 2_000
  end

  test "a cancelled queued upload never runs", %{files: files} do
    stub_blocking_avrdude()
    leonardo = files["leonardo"].id

    assert {:ok, id_a} = UploadManager.start_upload("/dev/tty.cq-a", "leonardo", leonardo)
    assert {:ok, id_b} = UploadManager.start_upload("/dev/tty.cq-b", "leonardo", leonardo)
    assert_receive {:upload_queued, ^id_b, _, _}

    assert :ok = UploadManager.cancel_upload(id_b)
    assert_receive {:upload_failed, ^id_b, :cancelled, _}

    assert_receive {:avrdude_running, "/dev/tty.cq-a", runner_a}, 2_000
    send(runner_a, :finish)
    assert_receive {:upload_completed, ^id_a, _}, 2_000
    refute_receive {:avrdude_running, "/dev/tty.cq-b", _}, 200
    assert UploadManager.current_uploads() == []
  end

  test "a queued upload whose port cannot be reserved fails and the queue moves on", %{
    files: files
  } do
    stub_blocking_avrdude()
    leonardo = files["leonardo"].id

    stub(Connection, :request_upload_access, fn
      "/dev/tty.qf-b" -> {:error, :port_timed_out}
      port -> Mimic.call_original(Connection, :request_upload_access, [port])
    end)

    assert {:ok, id_a} = UploadManager.start_upload("/dev/tty.qf-a", "leonardo", leonardo)
    assert {:ok, id_b} = UploadManager.start_upload("/dev/tty.qf-b", "leonardo", leonardo)
    assert {:ok, id_c} = UploadManager.start_upload("/dev/tty.qf-c", "leonardo", leonardo)

    assert_receive {:avrdude_running, "/dev/tty.qf-a", runner_a}, 2_000
    send(runner_a, :finish)

    assert_receive {:upload_failed, ^id_b, :port_timed_out, _}, 2_000
    assert_receive {:upload_started, ^id_c, _, _}, 2_000
    assert_receive {:avrdude_running, "/dev/tty.qf-c", runner_c}, 2_000
    send(runner_c, :finish)
    assert_receive {:upload_completed, ^id_a, _}
    assert_receive {:upload_completed, ^id_c, _}, 2_000
  end

  # A board whose touch upload failed may still bring up its bootloader late;
  # the next touch board must not start until it has surely gone.
  test "waits the longer pause after a failed touch upload", %{files: files} do
    Application.put_env(:trenino, :upload_touch_gap_after_failure_ms, 300)
    test_pid = self()
    leonardo = files["leonardo"].id

    stub(AvrdudeRunner, :run, fn _path, args, _cb ->
      port = Enum.at(args, Enum.find_index(args, &(&1 == "-P")) + 1)
      send(test_pid, {:avrdude_running, port, System.monotonic_time(:millisecond)})

      if port == "/dev/tty.gap-a",
        do: {:error, AvrdudeFixtures.permission_denied()},
        else: {:ok, AvrdudeFixtures.successful_upload()}
    end)

    assert {:ok, id_a} = UploadManager.start_upload("/dev/tty.gap-a", "leonardo", leonardo)
    assert {:ok, id_b} = UploadManager.start_upload("/dev/tty.gap-b", "leonardo", leonardo)

    assert_receive {:upload_failed, ^id_a, _, _}, 2_000
    failed_at = System.monotonic_time(:millisecond)
    assert_receive {:avrdude_running, "/dev/tty.gap-b", started_at}, 2_000
    assert started_at - failed_at >= 250
    assert_receive {:upload_completed, ^id_b, _}, 2_000
  end

  test "a touch upload asked for during the pause waits for it", %{files: files} do
    Application.put_env(:trenino, :upload_touch_gap_ms, 300)
    stub_blocking_avrdude()
    leonardo = files["leonardo"].id

    assert {:ok, id_a} = UploadManager.start_upload("/dev/tty.pause-a", "leonardo", leonardo)
    assert_receive {:avrdude_running, _, runner_a}, 2_000
    send(runner_a, :finish)
    assert_receive {:upload_completed, ^id_a, _}, 2_000

    assert {:ok, id_b} = UploadManager.start_upload("/dev/tty.pause-b", "leonardo", leonardo)
    assert_receive {:upload_queued, ^id_b, _, _}
    assert_receive {:avrdude_running, "/dev/tty.pause-b", runner_b}, 2_000
    send(runner_b, :finish)
    assert_receive {:upload_completed, ^id_b, _}, 2_000
  end
end
