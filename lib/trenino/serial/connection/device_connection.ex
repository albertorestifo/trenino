defmodule Trenino.Serial.Connection.DeviceConnection do
  @moduledoc """
  Represents a serial port in any lifecycle state.

  ## Lifecycle States

      :connecting → :discovering → :connected → :uploading
           ↓             ↓              ↓            ↓
           └─────→ :disconnecting ←─────┴────────────┘
                         ↓
                      :failed

  - `:connecting` - UART process started, attempting to open port
  - `:discovering` - Port open, sending identity request
  - `:connected` - Device identified and ready for use
  - `:uploading` - Device disconnected for firmware upload via avrdude
  - `:disconnecting` - Cleanup in progress (async)
  - `:failed` - Cleanup complete, port will be retried after backoff

  A failed port can be parked: it is then not retried until it is unplugged
  or the user scans or connects it again. `parked` says why:

  - `:user` - the user disconnected it.
  - `:not_trenino` - it opened but never answered the handshake, several
    times in a row. Every retry would reset (DTR) and write to whatever
    device it is, such as a 3D printer.
  """

  alias Trenino.Firmware.BoardDetection
  alias Trenino.Serial.Protocol.IdentityResponse

  @type status :: :connecting | :discovering | :connected | :uploading | :disconnecting | :failed

  @type t :: %__MODULE__{
          port: String.t(),
          status: status(),
          pid: pid() | nil,
          attempt: reference() | nil,
          failed_at: integer() | nil,
          device_config_id: integer() | nil,
          device_version: String.t() | nil,
          usb_ids: {non_neg_integer(), non_neg_integer()} | nil,
          board: String.t() | nil,
          board_source: BoardDetection.source() | nil,
          upload_token: String.t() | nil,
          error_reason: String.t() | nil,
          error_type: atom() | nil,
          failed_from: atom() | nil,
          failures: non_neg_integer(),
          parked: parked() | nil,
          device_serial: non_neg_integer() | nil,
          handshake_failures: non_neg_integer()
        }

  @type parked :: :user | :not_trenino

  @enforce_keys [:port, :status]
  defstruct [
    :port,
    :status,
    :pid,
    :attempt,
    :device_config_id,
    :device_version,
    :usb_ids,
    :board,
    :board_source,
    :failed_at,
    :upload_token,
    :error_reason,
    :error_type,
    :failed_from,
    :parked,
    :device_serial,
    failures: 0,
    handshake_failures: 0
  ]

  # Consecutive handshake failures after which a port is parked as not a
  # Trenino device.
  @not_trenino_after 3

  # Retry backoff depends on why the port failed. Opening a port toggles DTR,
  # which resets most Arduino boards, so how fast we may retry depends on
  # whether the open could have hurt anything:
  #
  #   * Transient errors: the port could not be opened (:ebusy/:enoent/:eio,
  #     typically unplugged or still settling), or a connected board was lost.
  #     A short backoff (1s, 2s, 5s, 10s, then every 30s) gets a replugged
  #     board connected quickly.
  #   * Failures after the port opened but before the handshake finished
  #     (`:no_valid_response`, or any error while `:discovering`): the open
  #     already reset the board, and every retry would reset it again, so a
  #     blank board or a third-party serial device would be reset over and
  #     over. These keep the long backoff (5s, 10s, 20s, 40s, then every 60s).
  @transient_backoff_ms [1_000, 2_000, 5_000, 10_000]
  @max_transient_backoff_ms 30_000
  @base_no_response_backoff_ms 5_000
  @max_no_response_backoff_ms 60_000

  @doc "Create a new connection in :connecting state"
  @spec new(String.t(), pid() | nil) :: t()
  def new(port, pid) do
    %__MODULE__{port: port, status: :connecting, pid: pid, attempt: make_ref()}
  end

  @doc """
  Create a new connection in :connecting state for a retry, keeping the
  consecutive failure count of the previous attempt so backoff keeps growing.
  """
  @spec new(String.t(), pid() | nil, t() | nil) :: t()
  def new(port, pid, nil), do: new(port, pid)

  def new(port, pid, %__MODULE__{failures: failures, handshake_failures: handshake_failures}) do
    %__MODULE__{new(port, pid) | failures: failures, handshake_failures: handshake_failures}
  end

  @doc """
  Record the port's USB vendor and product id (nil when not listed) and the
  board they name, until the device reports its own board.
  """
  @spec put_usb_ids(t(), {non_neg_integer(), non_neg_integer()} | nil) :: t()
  def put_usb_ids(%__MODULE__{} = conn, usb_ids) do
    put_board(%__MODULE__{conn | usb_ids: usb_ids}, BoardDetection.detect(nil, usb_ids))
  end

  defp put_board(%__MODULE__{} = conn, {board, source}),
    do: %__MODULE__{conn | board: board, board_source: source}

  defp put_board(%__MODULE__{} = conn, nil), do: %__MODULE__{conn | board: nil, board_source: nil}

  @doc "Transition to :discovering state after port opened successfully"
  @spec mark_discovering(t()) :: t()
  def mark_discovering(%__MODULE__{status: :connecting} = conn) do
    %__MODULE__{conn | status: :discovering}
  end

  @doc "Transition to :connected state with discovered device"
  @spec mark_connected(t(), IdentityResponse.t()) :: t()
  def mark_connected(
        %__MODULE__{status: :discovering} = conn,
        %IdentityResponse{
          config_id: config_id,
          version: version,
          board: board
        } = identity
      ) do
    put_board(
      %__MODULE__{
        conn
        | status: :connected,
          device_config_id: config_id,
          device_version: version,
          device_serial: identity.serial,
          failures: 0,
          handshake_failures: 0
      },
      BoardDetection.detect(board, conn.usb_ids)
    )
  end

  @doc """
  Transition to :disconnecting state (cleanup starting).

  Idempotent: no-op if already :disconnecting or :failed.
  """
  @spec mark_disconnecting(t()) :: t()
  def mark_disconnecting(%__MODULE__{status: status} = conn)
      when status in [:disconnecting, :failed] do
    conn
  end

  def mark_disconnecting(%__MODULE__{status: status} = conn) do
    %__MODULE__{conn | status: :disconnecting, failed_from: status}
  end

  @doc """
  Transition to :failed state (cleanup complete).

  Idempotent: no-op if already :failed (preserves original failed_at timestamp).
  """
  @spec mark_failed(t()) :: t()
  def mark_failed(%__MODULE__{status: :failed} = conn) do
    # Already failed, don't reset the timestamp
    conn
  end

  def mark_failed(%__MODULE__{status: :disconnecting, failures: failures} = conn) do
    failed = %__MODULE__{
      conn
      | status: :failed,
        pid: nil,
        failed_at: System.monotonic_time(:millisecond),
        failures: failures + 1
    }

    # Only handshake failures in a row count: a port that was busy or not
    # ready to open says nothing about the device behind it.
    if handshake_failure?(failed) do
      failed = %__MODULE__{failed | handshake_failures: conn.handshake_failures + 1}

      if failed.handshake_failures >= @not_trenino_after,
        do: park(failed, :not_trenino),
        else: failed
    else
      %__MODULE__{failed | handshake_failures: 0}
    end
  end

  @doc """
  Park a failed port: it is not retried until unplugged, scanned or
  connected again. See the module doc.
  """
  @spec park(t(), parked()) :: t()
  def park(%__MODULE__{status: :failed} = conn, reason) when reason in [:user, :not_trenino] do
    %__MODULE__{conn | parked: reason}
  end

  defp handshake_failure?(%__MODULE__{error_type: type, failed_from: from}),
    do: type == :no_valid_response or from == :discovering

  @doc "Mark as failed with an error reason"
  @spec mark_failed_with_reason(t(), String.t()) :: t()
  def mark_failed_with_reason(%__MODULE__{} = conn, reason) when is_binary(reason) do
    conn
    |> mark_disconnecting()
    |> mark_failed()
    |> Map.put(:error_reason, reason)
  end

  @doc "Set error reason on an existing connection"
  @spec set_error_reason(t(), term()) :: t()
  def set_error_reason(%__MODULE__{} = conn, reason) do
    error_type = if is_atom(reason), do: reason, else: nil
    %__MODULE__{conn | error_reason: format_error_reason(reason), error_type: error_type}
  end

  @doc "Clear error reason (e.g., when retrying)"
  @spec clear_error(t()) :: t()
  def clear_error(%__MODULE__{} = conn) do
    %__MODULE__{conn | error_reason: nil, error_type: nil}
  end

  # Format various error types into human-readable strings
  defp format_error_reason(reason) when is_binary(reason), do: reason

  defp format_error_reason(:eacces), do: "Permission denied"
  defp format_error_reason(:enoent), do: "Port not found"
  defp format_error_reason(:ebusy), do: "Port is busy (in use by another program)"
  defp format_error_reason(:eagain), do: "Resource temporarily unavailable"
  defp format_error_reason(:eio), do: "I/O error"
  defp format_error_reason(:einval), do: "Invalid port configuration"
  defp format_error_reason(:enxio), do: "Device not configured"
  defp format_error_reason(:eperm), do: "Operation not permitted"

  defp format_error_reason(:no_valid_response),
    do: "No Trenino firmware detected"

  defp format_error_reason(:timeout), do: "Connection timed out"
  defp format_error_reason(:no_heartbeat), do: "Device stopped responding"
  defp format_error_reason(:port_timed_out), do: "Device not responding"

  defp format_error_reason(reason) when is_atom(reason) do
    reason |> Atom.to_string() |> String.replace("_", " ") |> String.capitalize()
  end

  defp format_error_reason(reason), do: inspect(reason)

  @doc "Check if port should be retried (failed long enough ago)"
  @spec should_retry?(t(), integer()) :: boolean()
  def should_retry?(%__MODULE__{parked: parked}, _backoff_ms) when not is_nil(parked), do: false

  def should_retry?(%__MODULE__{status: :failed, failed_at: failed_at}, backoff_ms)
      when is_integer(failed_at) do
    System.monotonic_time(:millisecond) - failed_at >= backoff_ms
  end

  def should_retry?(%__MODULE__{}, _backoff_ms), do: false

  @doc """
  Check if a failed port is due for a retry, using a backoff that grows with
  consecutive failures. See `retry_backoff_ms/1` for the schedules.
  """
  @spec should_retry?(t()) :: boolean()
  def should_retry?(%__MODULE__{} = conn), do: should_retry?(conn, retry_backoff_ms(conn))

  @doc """
  Delay before retrying a failed port, based on its consecutive failures and
  why it failed.

  A port that opened but failed the handshake (`error_type: :no_valid_response`,
  or any failure while `:discovering`) waits 5s, 10s, 20s, 40s, then 60s, so a
  board is not reset every few seconds. Any other failure is treated as
  transient and waits 1s, 2s, 5s, 10s, then 30s.
  """
  @spec retry_backoff_ms(t()) :: pos_integer()
  def retry_backoff_ms(%__MODULE__{error_type: type, failed_from: from, failures: failures})
      when type == :no_valid_response or from == :discovering do
    # Capped so a port that keeps failing never computes a huge power.
    exponent = failures |> Kernel.-(1) |> max(0) |> min(8)
    min(@base_no_response_backoff_ms * Integer.pow(2, exponent), @max_no_response_backoff_ms)
  end

  def retry_backoff_ms(%__MODULE__{failures: failures}) do
    Enum.at(@transient_backoff_ms, max(failures - 1, 0), @max_transient_backoff_ms)
  end

  @doc "Check if this connection is actively using the port"
  @spec active?(t()) :: boolean()
  def active?(%__MODULE__{status: status}) do
    status in [:connecting, :discovering, :connected, :disconnecting]
  end

  @doc """
  Transition to :uploading state for firmware upload.

  Generates a unique token that must be provided to release the port.
  Any existing UART process should be closed before calling this.
  Works for any device status - avrdude handles the actual connection.
  """
  @spec mark_uploading(t()) :: {t(), String.t()}
  def mark_uploading(%__MODULE__{} = conn) do
    token = generate_upload_token()
    updated = %__MODULE__{conn | status: :uploading, pid: nil, upload_token: token}
    {updated, token}
  end

  @doc """
  Release upload access and transition back to :failed state.

  The port will be rediscovered on the next scan cycle.
  Returns :ok if the token matches, :error otherwise.
  """
  @spec release_upload(t(), String.t()) :: {:ok, t()} | {:error, :invalid_token}
  def release_upload(%__MODULE__{status: :uploading, upload_token: token} = conn, provided_token) do
    if token == provided_token do
      updated = %__MODULE__{
        conn
        | status: :failed,
          upload_token: nil,
          failed_at: System.monotonic_time(:millisecond)
      }

      {:ok, updated}
    else
      {:error, :invalid_token}
    end
  end

  def release_upload(%__MODULE__{}, _token), do: {:error, :invalid_token}

  defp generate_upload_token do
    :crypto.strong_rand_bytes(16) |> Base.encode64()
  end
end
