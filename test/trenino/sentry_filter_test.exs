defmodule Trenino.SentryFilterTest do
  use ExUnit.Case, async: true

  alias Sentry.Event
  alias Sentry.Interfaces.Message
  alias Trenino.SentryFilter

  # Shape produced by Sentry.LoggerHandler for the Circuits.UART crash report
  # (Sentry issue TRENINO-1).
  @uart_report """
  GenServer #PID<0.1028.0> terminating
  ** (stop) :port_timed_out
      (circuits_uart 1.7.0) lib/circuits_uart.ex:615: Circuits.UART.call_port/4
      (circuits_uart 1.7.0) lib/circuits_uart.ex:412: Circuits.UART.handle_call/3
  Last message (from Trenino.Serial.Connection): {:open, "COM11", []}
  """

  # Shape produced by Sentry.LoggerHandler for a ThousandIsland connection
  # process whose client aborted the TCP connection (Sentry issue TRENINO-E).
  @connection_abort_report """
  GenServer #PID<0.1704.0> terminating
  ** (stop) :econnaborted
  Process Label: {:thousand_island, :connection, {Bandit.DelegatingHandler, {{127, 0, 0, 1}, 57709}}}
  Last message: {:tcp_error, #Port<0.3083>, :econnaborted}
  """

  # The Windows desktop wrapper closes the backend's piped stdout while the BEAM
  # is still stopping, so OTP's own stdout writers fail with this device error
  # (ERROR_NO_DATA). One incident, three Sentry issues: TRENINO-J, -K and -M.
  @closed_pipe :"The pipe is being closed.\r\n"

  # The same error on a Windows set to Spanish. Windows translates its system
  # messages, and the BEAM reports them as atoms of that text (TRENINO-N).
  @closed_pipe_es :"Se está cerrando la canalización.\r\n"

  # Stacktrace of the `badarg` raised in the logger_std_h file control process.
  @closed_pipe_badarg_stacktrace [
    {:io, :put_chars,
     [:standard_error, ~c"Failed to write log message to stdout, trying stderr\n"],
     [
       file: ~c"io.erl",
       line: 205,
       error_info: %{cause: {:device, @closed_pipe}, module: :erl_stdlib_errors}
     ]},
    {:logger_std_h, :write_to_dev, 2, [file: ~c"logger_std_h.erl", line: 684]},
    {:logger_std_h, :file_ctrl_loop, 1, [file: ~c"logger_std_h.erl", line: 605]}
  ]

  # Stacktrace of the logger_std_h handler GenServer when it stops.
  @logger_std_h_stacktrace [
    {:logger_std_h, :handle_info, 3, [file: ~c"logger_std_h.erl", line: 443]},
    {:logger_h_common, :handle_info, 2, [file: ~c"logger_h_common.erl", line: 314]},
    {:gen_server, :try_handle_info, 3, [file: ~c"gen_server.erl", line: 2434]}
  ]

  defp event(attrs) do
    struct!(%Event{event_id: "0", timestamp: "0"}, attrs)
  end

  # Built with `Sentry.Event.create_event/1` and the options
  # `Sentry.LoggerHandler` passes, so the events have the shape before_send sees.

  # TRENINO-J: the logger_std_h handler GenServer stops because its file
  # control process failed writing to stdout and then stderr.
  defp logger_std_h_write_failed_event(device_error \\ @closed_pipe) do
    reason =
      {:error,
       {:write_failed, %{type: :standard_io},
        {:badarg, closed_pipe_badarg_stacktrace(device_error)}}}

    Event.create_event(
      message: "GenServer #PID<0.99.0> terminating\n** (stop) #{Exception.format_exit(reason)}",
      stacktrace: @logger_std_h_stacktrace,
      extra: %{
        crash_reason: inspect(reason),
        logger_metadata: %{file: "gen_server.erl", line: 2785}
      }
    )
  end

  # TRENINO-K: the crash of the logger_std_h file control process itself.
  defp logger_std_h_badarg_event(stacktrace) do
    Event.create_event(
      exception: Exception.normalize(:error, :badarg, stacktrace),
      stacktrace: stacktrace,
      handled: false,
      extra: %{logger_metadata: %{}}
    )
  end

  # TRENINO-M: user_drv logging `Writer crashed (~p)` for its stdout writer.
  defp writer_crashed_event(reason, logger_metadata \\ %{file: "user_drv.erl", line: 609}) do
    Event.create_event(
      message: IO.chardata_to_string(:io_lib.format(~c"Writer crashed (~p)", [reason])),
      extra: %{logger_metadata: logger_metadata}
    )
  end

  defp closed_pipe_badarg_stacktrace(device_error) do
    List.update_at(@closed_pipe_badarg_stacktrace, 0, fn {m, f, a, location} ->
      {m, f, a, put_in(location, [:error_info, :cause], {:device, device_error})}
    end)
  end

  describe "drop?/1" do
    test "drops the Circuits.UART :port_timed_out crash report" do
      assert SentryFilter.drop?(
               event(
                 message: %Message{formatted: @uart_report},
                 extra: %{crash_reason: ":port_timed_out"}
               )
             )
    end

    test "drops it when only the culprit names Circuits.UART" do
      assert SentryFilter.drop?(
               event(
                 culprit: "Circuits.UART.call_port/4",
                 extra: %{crash_reason: ":port_timed_out"}
               )
             )
    end

    test "keeps a :port_timed_out crash that is not from Circuits.UART" do
      refute SentryFilter.drop?(
               event(
                 message: %Message{formatted: "GenServer Trenino.Serial.Connection terminating"},
                 culprit: "Trenino.Serial.Connection.handle_call/3",
                 extra: %{crash_reason: ":port_timed_out"}
               )
             )
    end

    test "keeps other Circuits.UART crashes" do
      refute SentryFilter.drop?(
               event(
                 message: %Message{formatted: @uart_report},
                 extra: %{crash_reason: ":einval"}
               )
             )
    end

    test "drops a ThousandIsland connection aborted by the client" do
      assert SentryFilter.drop?(
               event(
                 message: %Message{formatted: @connection_abort_report},
                 extra: %{crash_reason: ":econnaborted"}
               )
             )
    end

    test "drops a ThousandIsland connection reset by the client" do
      report = String.replace(@connection_abort_report, "econnaborted", "econnreset")

      assert SentryFilter.drop?(
               event(
                 message: %Message{formatted: report},
                 extra: %{"crash_reason" => ":econnreset"}
               )
             )
    end

    test "keeps other ThousandIsland connection crashes" do
      refute SentryFilter.drop?(
               event(
                 message: %Message{formatted: @connection_abort_report},
                 extra: %{crash_reason: "%RuntimeError{message: \"boom\"}"}
               )
             )
    end

    test "keeps a ThousandIsland connection stopping with another socket error" do
      for reason <- ["closed", "etimedout"] do
        report = String.replace(@connection_abort_report, "econnaborted", reason)

        refute SentryFilter.drop?(
                 event(message: %Message{formatted: report}, extra: %{crash_reason: ":#{reason}"})
               )
      end
    end

    test "keeps an :econnaborted crash from a ThousandIsland acceptor" do
      report =
        String.replace(
          @connection_abort_report,
          "{:thousand_island, :connection,",
          "{:thousand_island, :acceptor,"
        )

      refute SentryFilter.drop?(
               event(
                 message: %Message{formatted: report},
                 extra: %{crash_reason: ":econnaborted"}
               )
             )
    end

    test "keeps an :econnaborted crash that is not a ThousandIsland connection" do
      refute SentryFilter.drop?(
               event(
                 message: %Message{
                   formatted: "GenServer Trenino.Simulator.Connection terminating"
                 },
                 extra: %{crash_reason: ":econnaborted"}
               )
             )
    end

    test "drops a Bandit.TransportError for a client that closed the socket" do
      # As first reported by Sentry.PlugCapture (Sentry issue TRENINO-F).
      exception = %Bandit.TransportError{message: "Unrecoverable error: closed", error: :closed}

      assert SentryFilter.drop?(Event.transform_exception(exception, []))
    end

    test "keeps a Bandit.TransportError that is not a client closure" do
      exception = %Bandit.TransportError{message: "Unrecoverable error: emfile", error: :emfile}

      refute SentryFilter.drop?(Event.transform_exception(exception, []))

      refute SentryFilter.drop?(%{
               Event.transform_exception(exception, [])
               | original_exception: nil
             })
    end

    test "keeps other exceptions" do
      refute SentryFilter.drop?(Event.transform_exception(%RuntimeError{message: "closed"}, []))
    end

    test "drops the logger_std_h crash from writing to a closed stdout pipe" do
      event = logger_std_h_write_failed_event()

      # The shape reported as TRENINO-J.
      assert event.culprit == ":logger_std_h.handle_info/3"
      assert event.extra.crash_reason =~ ~S|{:device, :"The pipe is being closed.\r\n"}|

      assert SentryFilter.drop?(event)
    end

    test "drops the logger_std_h crash when Windows reports the error in another language" do
      assert SentryFilter.drop?(logger_std_h_write_failed_event(@closed_pipe_es))
      assert SentryFilter.drop?(logger_std_h_write_failed_event(:"The handle is invalid.\r\n"))
    end

    test "keeps a logger_std_h write failure that is not a Windows device error" do
      refute SentryFilter.drop?(logger_std_h_write_failed_event(:epipe))
      refute SentryFilter.drop?(logger_std_h_write_failed_event(:"The pipe is being closed."))
    end

    test "keeps a logger_std_h crash for another reason" do
      event = logger_std_h_write_failed_event()

      refute SentryFilter.drop?(%{event | extra: %{event.extra | crash_reason: ":badarg"}})
    end

    test "keeps a closed pipe write failure that is not from logger_std_h" do
      event = logger_std_h_write_failed_event()

      refute SentryFilter.drop?(%{event | culprit: "Trenino.Logging.handle_info/2"})
    end

    test "drops the logger_std_h badarg from writing to a closed stdout pipe" do
      event = logger_std_h_badarg_event(@closed_pipe_badarg_stacktrace)

      # The shape reported as TRENINO-K.
      assert [%{type: "ArgumentError", value: value}] = event.exception

      assert value ==
               "errors were found at the given arguments: unknown error: " <>
                 ~S|'The pipe is being closed.\r\n'|

      assert event.culprit == ":io.put_chars/2"

      assert SentryFilter.drop?(event)
    end

    test "drops the logger_std_h badarg when Windows reports the error in another language" do
      event = logger_std_h_badarg_event(closed_pipe_badarg_stacktrace(@closed_pipe_es))

      assert [%{value: value}] = event.exception

      assert value ==
               "errors were found at the given arguments: unknown error: " <>
                 ~S|'Se está cerrando la canalización.\r\n'|

      assert SentryFilter.drop?(event)
    end

    test "keeps a logger_std_h badarg that is not a Windows device error" do
      refute SentryFilter.drop?(logger_std_h_badarg_event(closed_pipe_badarg_stacktrace(:epipe)))

      refute SentryFilter.drop?(
               logger_std_h_badarg_event(closed_pipe_badarg_stacktrace(:"pipe closed"))
             )
    end

    test "keeps a closed pipe badarg raised outside logger_std_h" do
      stacktrace =
        List.replace_at(
          @closed_pipe_badarg_stacktrace,
          1,
          {Trenino.Serial.Connection, :write, 2,
           [file: ~c"lib/trenino/serial/connection.ex", line: 1]}
        )
        |> List.delete_at(2)

      refute SentryFilter.drop?(logger_std_h_badarg_event(stacktrace))
    end

    test "keeps a closed pipe error raised by Trenino" do
      exception = %RuntimeError{message: "The pipe is being closed.\r\n"}

      refute SentryFilter.drop?(Event.transform_exception(exception, []))
    end

    test "drops the user_drv writer crash on a closed stdout pipe" do
      event = writer_crashed_event(@closed_pipe)

      # The shape reported as TRENINO-M.
      assert event.message.formatted == ~S|Writer crashed ('The pipe is being closed.\r\n')|

      assert SentryFilter.drop?(event)
    end

    test "drops the user_drv writer crash when Windows reports the error in another language" do
      event = writer_crashed_event(@closed_pipe_es)

      # The shape reported as TRENINO-N.
      assert event.message.formatted ==
               ~S|Writer crashed ('Se está cerrando la canalización.\r\n')|

      assert SentryFilter.drop?(event)
    end

    test "keeps a user_drv writer crash for another reason" do
      refute SentryFilter.drop?(writer_crashed_event(:badarg))
      refute SentryFilter.drop?(writer_crashed_event({:badarg, @closed_pipe}))
      refute SentryFilter.drop?(writer_crashed_event(:"The pipe is being closed."))
    end

    test "keeps a closed pipe writer crash that is not from user_drv" do
      metadata = %{file: "lib/trenino/serial/writer.ex", line: 12}

      refute SentryFilter.drop?(writer_crashed_event(@closed_pipe, metadata))
      refute SentryFilter.drop?(writer_crashed_event(@closed_pipe, %{}))
      refute SentryFilter.drop?(writer_crashed_event(@closed_pipe_es, metadata))
    end

    # ERROR_NO_DATA as Windows words it in other languages: an apostrophe, which
    # Erlang escapes inside '...', and the ideographic full stop.
    for {language, closed_pipe} <- [
          french: :"Le canal de communication est sur le point d'être fermé.\r\n",
          japanese: :"パイプを閉じています。\r\n",
          chinese: :"管道正在被关闭。\r\n"
        ] do
      @tag closed_pipe: closed_pipe
      test "drops each closed pipe event on a #{language} Windows", %{closed_pipe: closed_pipe} do
        assert SentryFilter.drop?(writer_crashed_event(closed_pipe))
        assert SentryFilter.drop?(logger_std_h_write_failed_event(closed_pipe))

        assert SentryFilter.drop?(
                 logger_std_h_badarg_event(closed_pipe_badarg_stacktrace(closed_pipe))
               )
      end
    end

    test "keeps an OTP stdout writer error that is not a whole Windows system message" do
      # No full stop before the line break.
      no_full_stop = :"The pipe is being closed\r\n"

      refute SentryFilter.drop?(writer_crashed_event(no_full_stop))
      refute SentryFilter.drop?(logger_std_h_write_failed_event(no_full_stop))

      refute SentryFilter.drop?(
               logger_std_h_badarg_event(closed_pipe_badarg_stacktrace(no_full_stop))
             )

      # The message has text around it.
      writer = writer_crashed_event(@closed_pipe)
      text = writer.message.formatted

      for other <- ["#{text} and more", "Before: #{text}"] do
        refute SentryFilter.drop?(%{writer | message: %Message{formatted: other}})
      end

      badarg = logger_std_h_badarg_event(@closed_pipe_badarg_stacktrace)
      message = badarg.original_exception.message

      for other <- ["#{message} and more", "Before: #{message}"] do
        refute SentryFilter.drop?(%{badarg | original_exception: %ArgumentError{message: other}})
      end

      # The device error is not the cause in the crash reason.
      write_failed = logger_std_h_write_failed_event()

      reason =
        String.replace(
          write_failed.extra.crash_reason,
          "error_info: %{cause:",
          "error_info: %{other:"
        )

      refute SentryFilter.drop?(%{
               write_failed
               | extra: %{write_failed.extra | crash_reason: reason}
             })
    end

    test "keeps an event whose text is not valid UTF-8 without raising" do
      invalid = <<"Unexpected frame: ", 0xFF, 0x01, 0x80>>

      refute SentryFilter.drop?(
               event(message: %Message{formatted: invalid}, extra: %{logger_metadata: %{}})
             )

      refute SentryFilter.drop?(
               event(
                 message: %Message{formatted: <<"Writer crashed (", 0xFF, ")">>},
                 extra: %{logger_metadata: %{file: "user_drv.erl"}}
               )
             )

      stacktrace = closed_pipe_badarg_stacktrace(@closed_pipe)

      event = %{
        logger_std_h_badarg_event(stacktrace)
        | original_exception: %ArgumentError{message: invalid}
      }

      refute SentryFilter.drop?(event)
    end

    test "keeps events that are not Sentry events" do
      refute SentryFilter.drop?(%{message: "boom"})
    end
  end
end
