defmodule Trenino.Firmware.ProgressParserTest do
  use Trenino.DataCase, async: true

  alias Trenino.AvrdudeFixtures
  alias Trenino.Firmware.ProgressParser

  defp feed_all(chunks) do
    {_state, events} =
      Enum.reduce(chunks, {ProgressParser.new(), []}, fn chunk, {st, acc} ->
        {st, evs} = ProgressParser.feed(st, chunk)
        {st, acc ++ evs}
      end)

    events
  end

  test "follows a piped avrdude 8.1 run across single-character chunks" do
    events = feed_all(AvrdudeFixtures.avrdude8_piped_chunks())
    percents = Enum.map(events, &elem(&1, 0))

    assert {0, "Board found, preparing to write..."} = hd(events)
    assert {0, "Writing firmware..."} in events
    assert {35, "Writing firmware (50%)"} in events
    assert {70, "Writing firmware (100%)"} in events
    # The second pass is labelled "Reading" but is the verify pass.
    assert {70, "Verifying firmware..."} in events
    assert {85, "Verifying firmware (50%)"} in events
    assert {100, "Verifying firmware (100%)"} in events
    refute Enum.any?(events, fn {_, m} -> m =~ "Reading" end)
    assert percents == Enum.sort(percents)
  end

  test "is the same whatever the chunk boundaries are" do
    text = Enum.join(AvrdudeFixtures.avrdude8_piped_chunks())
    expected = feed_all(AvrdudeFixtures.avrdude8_piped_chunks())

    assert feed_all(text |> String.graphemes()) == expected

    # Larger chunks skip some intermediate steps but end in the same place.
    for size <- [3, 7, 64] do
      chunks = text |> String.graphemes() |> Enum.chunk_every(size) |> Enum.map(&Enum.join/1)
      events = feed_all(chunks)
      percents = Enum.map(events, &elem(&1, 0))
      assert List.last(events) == List.last(expected)
      assert percents == Enum.sort(percents)
    end

    assert feed_all([text]) |> List.last() == {100, "Verifying firmware (100%)"}
  end

  test "reading before any write is the device read, not the verify" do
    assert [{0, "Reading device..."}] = feed_all(["Reading | ", "#####"])
  end

  test "still understands complete lines with percentages" do
    events =
      feed_all([
        "Writing | ##########                                         | 20% 0.10s\n",
        "Writing | ################################################## | 100% 0.50s\n",
        "Verifying | ########                                           | 16% 0.10s\n"
      ])

    assert events == [
             {14, "Writing firmware (20%)"},
             {70, "Writing firmware (100%)"},
             {74, "Verifying firmware (16%)"}
           ]
  end

  test "reports sync failures from the verbose log once per line" do
    events =
      feed_all([
        "Warning: attempt 1 of 2: not in s",
        "ync: resp=0x00\n",
        "Warning: attempt 2 of 2: not in sync: resp=0x00\n"
      ])

    assert events == [
             {0, "No answer from the bootloader (attempt 1 of 2)..."},
             {0, "No answer from the bootloader (attempt 2 of 2)..."}
           ]
  end

  test "ignores unrelated output and invalid bytes" do
    assert feed_all(["Writing 8192 bytes to flash\n", <<0x80, ?\n>>]) == []
  end

  test "keeps only the tail of a very long line without breaks" do
    state =
      Enum.reduce(1..100, ProgressParser.new(), fn _, st ->
        {st, []} = ProgressParser.feed(st, String.duplicate("x", 500))
        st
      end)

    assert byte_size(state.line) <= 1_024
    # A bar that follows the noise is still read.
    {_state, events} = ProgressParser.feed(state, "\nWriting | #####")
    assert {_percent, _msg} = List.last(events)
  end
end
