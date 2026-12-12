defmodule Trenino.Serial.Framing do
  @moduledoc """
  Framing for the serial port, using COBS (Consistent Overhead Byte Stuffing)
  """

  @behaviour Circuits.UART.Framing

  # The longest frame either side sends is a few dozen bytes. A stream with no
  # 0x00 delimiter (another device, a wrong baud rate) would otherwise grow
  # the buffer without limit.
  @default_max_frame_bytes 256

  @doc "Longest partial frame kept before it is dropped."
  @spec max_frame_bytes() :: pos_integer()
  def max_frame_bytes, do: @default_max_frame_bytes

  defmodule State do
    @moduledoc false
    # discarding: an overlong partial frame was dropped, so bytes up to the
    # next delimiter are its tail and are dropped too.
    defstruct buffer: <<>>, max_length: nil, discarding: false
  end

  @impl true
  def init(args) do
    max_length = Keyword.get(args, :max_length, @default_max_frame_bytes)
    {:ok, %State{max_length: max_length}}
  end

  @impl true
  def add_framing(data, state) do
    # Append a zero byte to the data before encoding to ensure proper COBS framing
    encoded = encode(data <> <<0>>)
    {:ok, encoded <> <<0>>, state}
  end

  @impl true
  def remove_framing(new_data, %State{discarding: true} = state) do
    case :binary.split(new_data, <<0>>) do
      [_tail] -> {:ok, [], state}
      [_tail, rest] -> remove_framing(rest, %State{state | discarding: false})
    end
  end

  def remove_framing(new_data, %State{buffer: buffer} = state) do
    combined = buffer <> new_data

    {frames, new_buffer} = process_buffer(combined, [])

    # A partial frame longer than any real one is garbage: drop it and the
    # rest of it up to the next delimiter.
    if byte_size(new_buffer) > state.max_length do
      {:ok, frames, %State{state | buffer: <<>>, discarding: true}}
    else
      status = if byte_size(new_buffer) > 0, do: :in_frame, else: :ok
      {status, frames, %State{state | buffer: new_buffer}}
    end
  end

  @impl true
  def flush(_direction, %State{} = state) do
    %State{state | buffer: <<>>, discarding: false}
  end

  @impl true
  def frame_timeout(state) do
    {:ok, [], state}
  end

  defp process_buffer(data, acc) do
    case :binary.split(data, <<0>>) do
      [rest] ->
        {Enum.reverse(acc), rest}

      [frame, rest] ->
        decoded =
          if frame == <<>> do
            nil
          else
            try do
              decoded_frame = decode(frame)
              # Remove the trailing zero that was added during encoding
              if byte_size(decoded_frame) > 0 do
                binary_part(decoded_frame, 0, byte_size(decoded_frame) - 1)
              else
                <<>>
              end
            rescue
              # Drop frames with invalid COBS structure
              ArgumentError -> nil
            end
          end

        new_acc = if decoded, do: [decoded | acc], else: acc
        process_buffer(rest, new_acc)
    end
  end

  # COBS Encoding
  # Uses list accumulators (O(n)) instead of binary concatenation (O(n²)).
  defp encode(data) do
    encode_chunk(data, [])
  end

  defp encode_chunk(<<>>, acc) do
    acc |> :lists.reverse() |> :erlang.iolist_to_binary()
  end

  defp encode_chunk(data, acc) do
    {block, rest, code} = find_zero_or_max(data, 0, 254, [])
    encode_chunk(rest, [[code | block] | acc])
  end

  # Finds the next zero or consumes up to 254 bytes
  # Returns {block_as_list, remaining_data, code}
  defp find_zero_or_max(rest, count, max, acc) when count == max do
    {:lists.reverse(acc), rest, max + 1}
  end

  defp find_zero_or_max(<<0, rest::binary>>, count, _max, acc) do
    {:lists.reverse(acc), rest, count + 1}
  end

  defp find_zero_or_max(<<byte, rest::binary>>, count, max, acc) do
    find_zero_or_max(rest, count + 1, max, [byte | acc])
  end

  defp find_zero_or_max(<<>>, count, _max, acc) do
    {:lists.reverse(acc), <<>>, count + 1}
  end

  # COBS Decoding
  defp decode(data) do
    decode_chunk(data, <<>>)
  end

  defp decode_chunk(<<>>, acc), do: acc

  defp decode_chunk(<<code, rest::binary>>, acc) do
    if code == 0, do: raise(ArgumentError, "Invalid COBS code 0")

    len = code - 1

    if byte_size(rest) < len do
      raise ArgumentError, "Incomplete COBS frame"
    end

    <<block::binary-size(^len), remaining::binary>> = rest

    new_acc = acc <> block

    # If code < 0xFF, it implies a zero, UNLESS it's the end of the packet
    # We simplified this to always append zero if code < 0xFF
    # because we rely on stripping the final zero at the top level.
    if code < 0xFF do
      decode_chunk(remaining, new_acc <> <<0>>)
    else
      decode_chunk(remaining, new_acc)
    end
  end
end
