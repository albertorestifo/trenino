defmodule Trenino.Firmware.ProgressParser do
  @moduledoc """
  Turns avrdude's raw output chunks into progress events.

  Through a pipe avrdude 8.x does not write complete progress lines. It writes
  a header (`Writing | `), then separate chunks of one or a few `#` characters
  (50 in all, 2% each), then ` | 100% 0.00s`. The verify pass is labelled
  `Reading` as well. The parser therefore keeps the current partial line and
  re-reads it after every chunk, counting `#` characters, and remembers
  whether a write already happened to tell a verify pass from a read.

  Complete lines that carry an explicit percentage (older avrdude builds, a
  terminal) are understood too.

  Percentages are overall: the write pass covers 0-70 and the verify pass
  70-100, so the bar moves forward through the whole upload.
  """

  @type event :: {integer(), String.t()}
  @type phase :: :reading | :writing | :verifying

  defmodule State do
    @moduledoc false
    @type t :: %__MODULE__{
            line: String.t(),
            phase: Trenino.Firmware.ProgressParser.phase() | nil,
            wrote?: boolean(),
            in_bar?: boolean(),
            last: term()
          }
    defstruct line: "", phase: nil, wrote?: false, in_bar?: false, last: nil
  end

  @bar ~r/(Reading|Writing|Verifying)\s+\|([^|]*)(?:\|\s*(\d+)%)?/
  @sync_failure ~r/attempt (\d+) of (\d+): not in sync/i
  @signature ~r/^\s*device signature\s*=/i
  @write_share 70

  @spec new() :: State.t()
  def new, do: %State{}

  @doc """
  Feeds one output chunk. Returns the new state and the events it produced,
  in order, as `{overall_percent, message}`.
  """
  @spec feed(State.t(), binary()) :: {State.t(), [event()]}
  def feed(%State{} = state, data) when is_binary(data) do
    data = String.replace_invalid(data)
    pieces = Regex.split(~r/[\r\n]/, state.line <> data)
    {complete, [partial]} = Enum.split(pieces, -1)

    {state, events} =
      Enum.reduce(complete, {state, []}, fn line, {st, evs} ->
        {st, new} = scan_line(st, line, true)
        # The line is finished: the next bar header starts a new bar.
        {%State{st | in_bar?: false}, evs ++ new}
      end)

    {state, partial_events} = scan_line(state, partial, false)
    {%State{state | line: cap_line(partial)}, events ++ partial_events}
  end

  # A progress bar line is under 100 bytes. Anything far longer without a line
  # break is not one, so keep only its tail rather than re-scanning an
  # ever-growing buffer on every chunk.
  @max_line_bytes 1_024
  defp cap_line(line) when byte_size(line) > @max_line_bytes,
    do:
      line
      |> binary_part(byte_size(line) - @max_line_bytes, @max_line_bytes)
      |> String.replace_invalid()

  defp cap_line(line), do: line

  defp scan_line(%State{} = state, line, complete?) do
    case Regex.run(@bar, line) do
      [_, label, hashes | rest] ->
        state |> start_bar(label) |> bar_progress(hashes, rest)

      # Text lines are only read once complete, or a partial line would be
      # reported again after every chunk.
      nil when complete? ->
        {state, text_events(line)}

      nil ->
        {state, []}
    end
  end

  defp start_bar(%State{in_bar?: true} = state, _label), do: state

  defp start_bar(%State{} = state, label) do
    phase =
      case label do
        "Writing" -> :writing
        "Verifying" -> :verifying
        # avrdude 8.x labels the verify pass "Reading".
        "Reading" -> if state.wrote?, do: :verifying, else: :reading
      end

    %State{
      state
      | phase: phase,
        in_bar?: true,
        last: nil,
        wrote?: state.wrote? or phase == :writing
    }
  end

  defp bar_progress(%State{} = state, hashes, rest) do
    percent =
      case rest do
        [pct] when pct != "" -> String.to_integer(pct)
        _ -> hashes |> String.graphemes() |> Enum.count(&(&1 == "#")) |> Kernel.*(2)
      end

    percent = min(percent, 100)
    event = event(state.phase, percent)

    if event == state.last do
      {state, []}
    else
      {%State{state | last: event}, [event]}
    end
  end

  defp event(:reading, _percent), do: {0, "Reading device..."}
  defp event(:writing, 0), do: {0, "Writing firmware..."}

  defp event(:writing, pct),
    do: {div(pct * @write_share, 100), "Writing firmware (#{pct}%)"}

  defp event(:verifying, 0), do: {@write_share, "Verifying firmware..."}

  defp event(:verifying, pct),
    do: {@write_share + div(pct * (100 - @write_share), 100), "Verifying firmware (#{pct}%)"}

  defp text_events(line) do
    cond do
      match = Regex.run(@sync_failure, line) ->
        [_, n, max] = match
        [{0, "No answer from the bootloader (attempt #{n} of #{max})..."}]

      Regex.match?(@signature, line) ->
        [{0, "Board found, preparing to write..."}]

      true ->
        []
    end
  end
end
