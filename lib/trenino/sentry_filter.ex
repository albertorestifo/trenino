defmodule Trenino.SentryFilter do
  @moduledoc """
  Recognises Sentry events that report conditions outside Trenino's control,
  so `Trenino.Settings.sentry_before_send/1` can drop them.

  Keep every rule narrow: match on the crashing library and the exact reason,
  never on a broad message pattern that could hide a real Trenino bug.
  """

  alias Sentry.Event
  alias Sentry.Interfaces.Exception, as: ExceptionInterface
  alias Sentry.Interfaces.{Message, Stacktrace}

  # Sentry runs before_send on the full event, so `original_exception` holds the
  # raised struct. Socket errors that mean the client (the desktop webview or a browser tab)
  # went away mid-request. Same list Bandit uses for its `:log_client_closures`.
  @client_closure_errors [:closed, :enotconn, :einval, :econnaborted, :econnreset]

  # A ThousandIsland connection process stops with the raw reason of a
  # `{:tcp_error, socket, reason}` message. Only an abortive close by the peer.
  @connection_abort_reasons [":econnaborted", ":econnreset"]

  # How Windows reports a write to a pipe whose read end was closed
  # (ERROR_NO_DATA), as the atom `:"The pipe is being closed.\r\n"` appears in
  # each event: inspected in a logger_std_h crash reason, in the message of the
  # `ArgumentError` its badarg normalizes to, and in user_drv's `Writer crashed (~p)`.
  @closed_pipe_device_cause ~S|error_info: %{cause: {:device, :"The pipe is being closed.\r\n"}|
  @closed_pipe_badarg_message "errors were found at the given arguments: unknown error: " <>
                                ~S|'The pipe is being closed.\r\n'|
  @closed_pipe_writer_crash ~S|Writer crashed ('The pipe is being closed.\r\n')|

  @doc """
  Returns `true` when the event is known noise.

  Rules:

    * A `Circuits.UART` GenServer stopping with `:port_timed_out`. The library
      exits inside its own `handle_call` when its native port does not answer
      within 4 s (a flaky or unplugged USB device), so OTP always logs a crash
      report for the UART process. `Trenino.Serial.Connection` traps that exit
      and treats it as a failed connection.
    * A ThousandIsland HTTP connection process stopping with `:econnaborted`
      or `:econnreset`. ThousandIsland stops the connection with the socket's
      error reason when the client aborts the TCP connection (common on
      Windows when the webview reloads or closes), so OTP logs a crash report.
    * A `Bandit.TransportError` for a client closure, raised by `Plug.Conn`
      when Bandit cannot write a response because the client already closed
      the socket. Bandit itself stays silent about these; only
      `Sentry.PlugCapture` reports them.
    * OTP's own stdout writers failing on Windows with the closed pipe error
      `:"The pipe is being closed.\\r\\n"` (ERROR_NO_DATA). The Tauri desktop
      wrapper exits shortly after asking the backend to shut down, closing the
      piped stdout while the BEAM is still stopping. One incident yields three
      events, each matched on its OTP module and that exact device error: the
      `:logger_std_h` handler GenServer stopping with `:write_failed` (culprit
      `:logger_std_h.*`), the `ArgumentError` from the badarg in its file
      control process (a `:logger_std_h` stack frame), and `user_drv` logging
      `Writer crashed (...)` (logger metadata file `user_drv.erl`).
  """
  @spec drop?(term()) :: boolean()
  def drop?(%Event{} = event) do
    uart_port_timeout?(event) or connection_aborted?(event) or
      client_closed_transport?(event) or stdout_pipe_closed?(event)
  end

  def drop?(_event), do: false

  defp uart_port_timeout?(%Event{extra: extra} = event) when is_map(extra) do
    crash_reason(extra) == ":port_timed_out" and
      (circuits_uart?(event.culprit) or circuits_uart?(message_text(event.message)))
  end

  defp uart_port_timeout?(_event), do: false

  defp connection_aborted?(%Event{extra: extra} = event) when is_map(extra) do
    crash_reason(extra) in @connection_abort_reasons and
      thousand_island_connection?(message_text(event.message))
  end

  defp connection_aborted?(_event), do: false

  defp client_closed_transport?(%Event{original_exception: %Bandit.TransportError{error: error}}),
    do: error in @client_closure_errors

  defp client_closed_transport?(_event), do: false

  defp stdout_pipe_closed?(event) do
    logger_std_h_write_failed?(event) or logger_std_h_badarg?(event) or
      user_drv_writer_crashed?(event)
  end

  defp logger_std_h_write_failed?(%Event{culprit: ":logger_std_h." <> _, extra: extra})
       when is_map(extra) do
    case crash_reason(extra) do
      "{:error, {:write_failed, " <> _ = reason ->
        String.contains?(reason, @closed_pipe_device_cause)

      _other ->
        false
    end
  end

  defp logger_std_h_write_failed?(_event), do: false

  defp logger_std_h_badarg?(%Event{
         original_exception: %ArgumentError{message: @closed_pipe_badarg_message},
         exception: exceptions
       })
       when is_list(exceptions) do
    Enum.any?(exceptions, &logger_std_h_frame?/1)
  end

  defp logger_std_h_badarg?(_event), do: false

  defp logger_std_h_frame?(%ExceptionInterface{stacktrace: %Stacktrace{frames: frames}})
       when is_list(frames),
       do: Enum.any?(frames, &(&1.module == :logger_std_h))

  defp logger_std_h_frame?(_exception), do: false

  defp user_drv_writer_crashed?(%Event{extra: extra} = event) when is_map(extra) do
    message_text(event.message) == @closed_pipe_writer_crash and
      logger_metadata_file(extra) == "user_drv.erl"
  end

  defp user_drv_writer_crashed?(_event), do: false

  defp logger_metadata_file(extra) do
    with %{} = metadata <- Map.get(extra, :logger_metadata) || Map.get(extra, "logger_metadata"),
         file when is_binary(file) <- Map.get(metadata, :file) || Map.get(metadata, "file") do
      Path.basename(file)
    else
      _other -> nil
    end
  end

  defp crash_reason(extra), do: Map.get(extra, :crash_reason) || Map.get(extra, "crash_reason")

  defp message_text(%Message{formatted: formatted}), do: formatted
  defp message_text(message) when is_binary(message), do: message
  defp message_text(_message), do: nil

  defp circuits_uart?(text) when is_binary(text), do: String.contains?(text, "Circuits.UART.")
  defp circuits_uart?(_text), do: false

  defp thousand_island_connection?(text) when is_binary(text),
    do: String.contains?(text, "Process Label: {:thousand_island, :connection,")

  defp thousand_island_connection?(_text), do: false
end
