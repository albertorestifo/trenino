defmodule Trenino.Serial.Discovery do
  @moduledoc """
  Handles device discovery protocol over serial UART connections.

  Sends an identity request to a device and waits up to one second for an
  identity response. Configured firmware starts streaming input values and
  heartbeats as soon as it boots, so any other frame received while waiting
  is skipped without using up an attempt. Only a full second with no
  identity response counts as a failed attempt. Discovery gives up after
  5 such attempts.

  Returns `{:ok, IdentityResponse.t()}` if a device responds with valid
  identity, or `{:error, reason}` if discovery fails.
  """

  alias Circuits.UART
  alias Trenino.Firmware.BoardDetection
  alias Trenino.Serial.Protocol

  require Logger

  # Delay to let the device settle after the port opens. Opening toggles DTR,
  # which resets boards with a USB-serial chip into their bootloader: the
  # Mega's stk500v2 bootloader can take up to 3 seconds, Optiboot on the Uno
  # about one. The ATmega32U4 boards (Leonardo, Micro, Pro Micro) do their
  # USB in the sketch and never reset on open, so they only get a moment.
  # Unknown USB ids get the longest wait.
  @default_settle_delay_ms 3_000
  @settle_delay_by_board %{
    "sparkfun_promicro16" => 250,
    "leonardo" => 250,
    "micro" => 250,
    "uno" => 1_500
  }

  @max_attempts 5
  @attempt_timeout_ms 1_000
  # The first attempts send the flags byte (board, serial, input state). All
  # firmware since May 2026 ignores the extra byte; the later attempts send
  # the plain request in case an older image rejects it.
  @board_attempts 3

  @doc """
  Runs discovery on an open port. Options: `:usb_ids`, the port's USB vendor
  and product id, which picks how long to let the board settle first.
  """
  @spec discover(pid(), keyword()) :: {:ok, Protocol.IdentityResponse.t()} | {:error, term()}
  def discover(uart_pid, opts \\ []) do
    Process.sleep(settle_delay_ms(Keyword.get(opts, :usb_ids)))

    # Flush any garbage data in the receive buffer
    UART.flush(uart_pid, :receive)

    send_and_wait_for_response(uart_pid, 0)
  end

  @doc "How long discovery waits after the port opens, by the port's USB id."
  @spec settle_delay_ms({non_neg_integer(), non_neg_integer()} | nil) :: non_neg_integer()
  def settle_delay_ms(usb_ids) do
    case Application.fetch_env(:trenino, :serial_discovery_settle_ms) do
      {:ok, ms} -> ms
      :error -> board_settle_delay_ms(usb_ids)
    end
  end

  @doc "The settle delay for the board a USB id names, ignoring any configured override."
  @spec board_settle_delay_ms({non_neg_integer(), non_neg_integer()} | nil) :: pos_integer()
  def board_settle_delay_ms(usb_ids) do
    Map.get(
      @settle_delay_by_board,
      BoardDetection.from_usb_ids(usb_ids),
      @default_settle_delay_ms
    )
  end

  defp send_and_wait_for_response(_uart_pid, @max_attempts), do: {:error, :no_valid_response}

  defp send_and_wait_for_response(uart_pid, attempt) do
    # The request id is random: firmware 3.7.0 seeds the device serial with
    # it. The flags ask for the board, the serial and the inputs' current
    # state; firmware ignores the bits it does not know.
    flags = attempt < @board_attempts

    identity_request = %Protocol.IdentityRequest{
      request_id: :rand.uniform(0xFFFFFFFF),
      report_board: flags,
      report_serial: flags,
      resend_state: flags
    }

    Logger.debug("[Discovery] Attempt #{attempt + 1}: Sending identity request")

    deadline = System.monotonic_time(:millisecond) + @attempt_timeout_ms

    with {:ok, encoded_request} <- Protocol.IdentityRequest.encode(identity_request),
         :ok <- UART.write(uart_pid, encoded_request),
         :ok <- UART.drain(uart_pid) do
      case await_identity(uart_pid, attempt, deadline) do
        {:ok, response} ->
          {:ok, response}

        :timeout ->
          Logger.debug("[Discovery] Attempt #{attempt + 1}: no identity response, will retry")
          send_and_wait_for_response(uart_pid, attempt + 1)

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  # Reads frames until an identity response arrives or the attempt's deadline
  # passes. Other frames (input values, heartbeats, bootloader noise) are skipped.
  @spec await_identity(pid(), non_neg_integer(), integer()) ::
          {:ok, Protocol.IdentityResponse.t()} | :timeout | {:error, term()}
  defp await_identity(uart_pid, attempt, deadline) do
    remaining = deadline - System.monotonic_time(:millisecond)

    if remaining <= 0 do
      :timeout
    else
      uart_pid
      |> UART.read(remaining)
      |> handle_read(uart_pid, attempt, deadline)
    end
  end

  defp handle_read({:ok, <<>>}, _uart_pid, _attempt, _deadline), do: :timeout

  defp handle_read({:ok, data}, uart_pid, attempt, deadline) do
    case Protocol.Message.decode(data) do
      {:ok, %Protocol.IdentityResponse{} = response} ->
        Logger.debug("[Discovery] Success: #{inspect(response)}")
        {:ok, response}

      {:ok, other} ->
        Logger.debug(
          "[Discovery] Attempt #{attempt + 1}: skipping #{inspect(other.__struct__)} while waiting for identity"
        )

        await_identity(uart_pid, attempt, deadline)

      {:error, reason} ->
        Logger.debug(
          "[Discovery] Attempt #{attempt + 1}: skipping undecodable frame #{inspect(data, limit: 50)} (#{inspect(reason)})"
        )

        await_identity(uart_pid, attempt, deadline)
    end
  end

  defp handle_read({:error, reason}, _uart_pid, attempt, _deadline) do
    Logger.debug("[Discovery] Attempt #{attempt + 1}: read error: #{inspect(reason)}")
    {:error, reason}
  end
end
