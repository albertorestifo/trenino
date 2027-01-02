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

  # How Windows reports an OTP stdout write that failed at the OS level, such as
  # a write to a pipe whose read end was closed (ERROR_NO_DATA). The BEAM turns
  # the Windows error into an atom holding its system message text, which
  # Windows translates into the user's language (`:"The pipe is being closed.\r\n"`,
  # `:"Se está cerrando la canalización.\r\n"`), so the rules match the shape of
  # a Windows system message (a sentence ending in a full stop and `\r\n`) rather
  # than its text. The text appears inspected in a logger_std_h crash reason
  # (Elixir `inspect`, `:"..."`), in the message of the `ArgumentError` its badarg
  # normalizes to (`~tp`, `'...'`), and in user_drv's `Writer crashed (~p)`
  # (`'...'`, with non-Latin-1 characters escaped as `\x{...}`). Inside the quotes
  # a backslash escapes the next character (`d\'être` in French). The full stop
  # is ASCII or the ideographic `。` (Japanese, Chinese), literal or escaped.
  #
  # No `u` flag: the patterns work on UTF-8 bytes, and a unicode regex raises on
  # an event text that is not valid UTF-8, which would drop that event.
  @windows_full_stop ~S"(?:\.|。|\\x\{3002\})\\r\\n"
  @windows_device_cause Regex.compile!(
                          ~S<error_info: %\{cause: \{:device, :"(?:[^"\\]|\\.)+> <>
                            @windows_full_stop <> ~S<"\}>
                        )
  @windows_device_badarg_message Regex.compile!(
                                   ~S<\Aerrors were found at the given arguments: > <>
                                     ~S<unknown error: '(?:[^'\\]|\\.)+> <>
                                     @windows_full_stop <> ~S<'\z>
                                 )
  @windows_device_writer_crash Regex.compile!(
                                 ~S<\AWriter crashed \('(?:[^'\\]|\\.)+> <>
                                   @windows_full_stop <> ~S<'\)\z>
                               )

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
      the socket. Bandit itself stays silent about these by default, so this
      covers code that catches and reports one itself.
    * OTP's own stdout writers failing on Windows with an OS device error,
      such as the closed pipe error `:"The pipe is being closed.\\r\\n"`
      (ERROR_NO_DATA), in any language Windows reports it in. The Tauri
      desktop wrapper exits shortly after asking the backend to shut down, closing the
      piped stdout while the BEAM is still stopping. One incident yields three
      events, each matched on its OTP module and a Windows device error: the
      `:logger_std_h` handler GenServer stopping with `:write_failed` (culprit
      `:logger_std_h.*`), the `ArgumentError` from the badarg in its file
      control process (a `:logger_std_h` stack frame), and `user_drv` logging
      `Writer crashed (...)` (logger metadata file `user_drv.erl`). Trenino never
      writes to these devices itself, so a Windows device error there is
      always the OS handle failing.
  """
  @spec drop?(term()) :: boolean()
  def drop?(%Event{} = event) do
    uart_port_timeout?(event) or connection_aborted?(event) or
      client_closed_transport?(event) or stdout_device_failed?(event)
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

  defp stdout_device_failed?(event) do
    logger_std_h_write_failed?(event) or logger_std_h_badarg?(event) or
      user_drv_writer_crashed?(event)
  end

  defp logger_std_h_write_failed?(%Event{culprit: ":logger_std_h." <> _, extra: extra})
       when is_map(extra) do
    case crash_reason(extra) do
      "{:error, {:write_failed, " <> _ = reason ->
        Regex.match?(@windows_device_cause, reason)

      _other ->
        false
    end
  end

  defp logger_std_h_write_failed?(_event), do: false

  defp logger_std_h_badarg?(%Event{
         original_exception: %ArgumentError{message: message},
         exception: exceptions
       })
       when is_binary(message) and is_list(exceptions) do
    Enum.any?(exceptions, &logger_std_h_frame?/1) and
      Regex.match?(@windows_device_badarg_message, message)
  end

  defp logger_std_h_badarg?(_event), do: false

  defp logger_std_h_frame?(%ExceptionInterface{stacktrace: %Stacktrace{frames: frames}})
       when is_list(frames),
       do: Enum.any?(frames, &(&1.module == :logger_std_h))

  defp logger_std_h_frame?(_exception), do: false

  defp user_drv_writer_crashed?(%Event{extra: extra} = event) when is_map(extra) do
    logger_metadata_file(extra) == "user_drv.erl" and
      windows_device_writer_crash?(message_text(event.message))
  end

  defp user_drv_writer_crashed?(_event), do: false

  defp windows_device_writer_crash?(text) when is_binary(text),
    do: Regex.match?(@windows_device_writer_crash, text)

  defp windows_device_writer_crash?(_text), do: false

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
