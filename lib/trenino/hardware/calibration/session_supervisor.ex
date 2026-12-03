defmodule Trenino.Hardware.Calibration.SessionSupervisor do
  @moduledoc """
  DynamicSupervisor for calibration sessions.

  Calibration sessions are temporary processes that live for the duration
  of a calibration workflow. This supervisor manages their lifecycle.
  """

  use DynamicSupervisor

  alias Trenino.Hardware.Calibration.Session

  def start_link(init_arg) do
    DynamicSupervisor.start_link(__MODULE__, init_arg, name: __MODULE__)
  end

  @impl true
  def init(_init_arg) do
    DynamicSupervisor.init(strategy: :one_for_one)
  end

  @doc """
  Start a calibration session under supervision.

  ## Options

    * `:input_id` - Required. The input ID being calibrated.
    * `:port` - Required. The serial port of the device.
    * `:pin` - Required. The pin number of the input.
    * `:max_hardware_value` - Optional. Hardware max value (default: 1023).

  A session already running for the same input is stopped first.

  Returns `{:ok, pid}` on success.
  """
  @spec start_session(keyword()) :: {:ok, pid()} | {:error, term()}
  def start_session(opts) do
    stop_session(Keyword.fetch!(opts, :input_id))
    spec = {Session, opts}
    DynamicSupervisor.start_child(__MODULE__, spec)
  end

  @doc """
  Stops the running session of an input, if any, and returns once it is gone, so its
  "raw stream off" is sent before a new session turns the stream on.
  """
  @spec stop_session(integer()) :: :ok
  def stop_session(input_id) do
    case Session.whereis(input_id) do
      nil -> :ok
      pid -> stop_pid(pid)
    end
  end

  defp stop_pid(pid) do
    case DynamicSupervisor.terminate_child(__MODULE__, pid) do
      :ok ->
        :ok

      # Started outside the supervisor (tests) or already stopping.
      {:error, :not_found} ->
        try do
          GenServer.stop(pid, :shutdown)
        catch
          :exit, _ -> :ok
        end
    end
  end
end
