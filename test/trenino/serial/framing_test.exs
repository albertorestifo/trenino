defmodule Trenino.Serial.FramingTest do
  use ExUnit.Case, async: true

  alias Trenino.Serial.Framing

  test "COBS encoding examples from Wikipedia" do
    examples = [
      {<<0x00>>, <<0x01, 0x01, 0x00>>},
      {<<0x00, 0x00>>, <<0x01, 0x01, 0x01, 0x00>>},
      {<<0x00, 0x11, 0x00>>, <<0x01, 0x02, 0x11, 0x01, 0x00>>},
      {<<0x11, 0x22, 0x00, 0x33>>, <<0x03, 0x11, 0x22, 0x02, 0x33, 0x00>>},
      {<<0x11, 0x22, 0x33, 0x44>>, <<0x05, 0x11, 0x22, 0x33, 0x44, 0x00>>},
      {<<0x11, 0x00, 0x00, 0x00>>, <<0x02, 0x11, 0x01, 0x01, 0x01, 0x00>>}
    ]

    state = %Framing.State{}

    for {input, expected} <- examples do
      {:ok, encoded, _} = Framing.add_framing(input, state)
      assert encoded == expected, "Failed encoding #{inspect(input)}"

      {:ok, [decoded], _} = Framing.remove_framing(encoded, state)
      assert decoded == input, "Failed decoding #{inspect(encoded)}"
    end
  end

  test "COBS 254 non-zero bytes" do
    input = :binary.copy(<<0xAA>>, 254)
    {:ok, encoded, state} = Framing.add_framing(input, %Framing.State{})

    # With "append zero" strategy:
    # Input: D...D254 00
    # Block 1: D...D254 (254 bytes). Code FF.
    # Block 2: 00 (0 non-zero bytes). Code 01.
    # Delimiter: 00
    # Total: 1 (FF) + 254 + 1 (01) + 1 (00) = 257
    assert byte_size(encoded) == 1 + 254 + 1 + 1
    assert encoded == <<0xFF>> <> input <> <<0x01, 0x00>>

    {:ok, [decoded], _} = Framing.remove_framing(encoded, state)
    assert decoded == input
  end

  test "COBS 255 non-zero bytes" do
    input = :binary.copy(<<0xAA>>, 255)
    {:ok, encoded, state} = Framing.add_framing(input, %Framing.State{})

    # With "append zero" strategy:
    # Input: D...D255 00
    # Block 1: D...D254 (254 bytes). Code FF.
    # Block 2: D (1 byte) 00. Code 02.
    # Delimiter: 00
    # Total: 1 (FF) + 254 + 1 (02) + 1 (D) + 1 (00) = 258
    assert byte_size(encoded) == 1 + 254 + 1 + 1 + 1

    {:ok, [decoded], _} = Framing.remove_framing(encoded, state)
    assert decoded == input
  end

  test "Partial frames" do
    state = %Framing.State{}
    input = <<0x11, 0x22, 0x00, 0x33>>
    {:ok, encoded, _} = Framing.add_framing(input, state)

    <<part1::binary-size(3), part2::binary>> = encoded

    # Part 1 is incomplete, so we expect :in_frame
    {:in_frame, [], state1} = Framing.remove_framing(part1, state)

    # Part 2 completes it, buffer clears, so we expect :ok
    {:ok, [decoded], _state2} = Framing.remove_framing(part2, state1)

    assert decoded == input
  end

  test "returns :in_frame when partial data is buffered" do
    state = %Framing.State{}
    input = <<1, 2, 3>>
    {:ok, framed, _} = Framing.add_framing(input, state)

    # Send all but the last byte (the 0 delimiter)
    partial_len = byte_size(framed) - 1
    <<partial::binary-size(^partial_len), _::binary>> = framed

    assert {:in_frame, [], %Framing.State{buffer: ^partial}} =
             Framing.remove_framing(partial, state)
  end

  test "returns :ok when frame is complete" do
    state = %Framing.State{}
    input = <<1, 2, 3>>
    {:ok, framed, _} = Framing.add_framing(input, state)

    assert {:ok, [^input], %Framing.State{buffer: <<>>}} = Framing.remove_framing(framed, state)
  end

  test "encodes large payloads correctly (roundtrip)" do
    # 500 bytes exercises multiple 254-byte COBS blocks, catching any O(n²)
    # accumulator bugs that would silently truncate or corrupt later blocks.
    input = :crypto.strong_rand_bytes(500)
    state = %Framing.State{}

    {:ok, framed, _} = Framing.add_framing(input, state)
    {:ok, [decoded], _} = Framing.remove_framing(framed, state)

    assert decoded == input
  end

  test "drops frames with invalid COBS structure without raising" do
    # Build a frame where the code byte claims more data than exists.
    # Code 0xFF means 254 non-zero bytes follow, but we only supply 2.
    corrupt_frame = <<0xFF, 0xAA, 0xBB, 0x00>>
    state = %Framing.State{}

    # Must not raise — invalid frames are silently dropped
    assert {:ok, [], _} = Framing.remove_framing(corrupt_frame, state)
  end

  test "does not drop a valid frame that follows a corrupt one" do
    state = %Framing.State{}
    valid_input = <<0x11, 0x22, 0x33>>
    {:ok, valid_framed, _} = Framing.add_framing(valid_input, state)

    # Corrupt frame: code 0xFF but only 2 data bytes, then the valid frame
    corrupt_frame = <<0xFF, 0xAA, 0xBB, 0x00>>
    combined = corrupt_frame <> valid_framed

    {:ok, frames, _} = Framing.remove_framing(combined, state)

    assert frames == [valid_input]
  end

  describe "overlong partial frames" do
    test "drops a partial frame past max_length and its tail up to the next delimiter" do
      {:ok, state} = Framing.init(max_length: 8)

      {:ok, [], state} = Framing.remove_framing(:binary.copy(<<0x41>>, 9), state)
      assert state.buffer == <<>>

      # The rest of the garbage frame is dropped, the next frame is kept.
      {:ok, framed, _} = Framing.add_framing(<<0x06>>, state)

      assert {:ok, [<<0x06>>], _state} =
               Framing.remove_framing(<<0x41, 0x41, 0x00>> <> framed, state)
    end

    test "defaults to max_frame_bytes" do
      {:ok, state} = Framing.init([])
      assert state.max_length == Framing.max_frame_bytes()

      big = :binary.copy(<<0x41>>, Framing.max_frame_bytes())
      assert {:in_frame, [], %{buffer: ^big}} = Framing.remove_framing(big, state)
      assert {:ok, [], %{buffer: <<>>}} = Framing.remove_framing(big <> <<0x41>>, state)
    end

    test "flush ends discarding" do
      {:ok, state} = Framing.init(max_length: 4)
      {:ok, [], state} = Framing.remove_framing(<<1, 1, 1, 1, 1>>, state)
      state = Framing.flush(:receive, state)
      {:ok, framed, _} = Framing.add_framing(<<0x06>>, state)
      assert {:ok, [<<0x06>>], _} = Framing.remove_framing(framed, state)
    end
  end
end
